package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"

	"github.com/hashicorp/go-secure-stdlib/parseutil"
	"github.com/openbao/openbao/api/v2"

	"github.com/fil-forge/infra-central/internal/vaultinit"
)

// Defaults for the unseal token.
const (
	// defaultTokenPeriod is how long a node may fail to renew before its token
	// dies and the delivery ceremony has to be repeated. The node renews hourly,
	// so this is a tolerance for outages: three days covers a weekend at the
	// operator's site, and a node that is abandoned still fails closed within
	// days. Revocation is immediate at any period, so a longer one buys the
	// operator convenience without costing containment.
	defaultTokenPeriod = "72h"

	// defaultWrapTTL bounds how long the hand-off may sit unclaimed. Long enough
	// for a delivery across time zones, short enough that an unnoticed leak
	// expires on its own.
	defaultWrapTTL = "24h"
)

// applianceToken issues the credential a regional appliance unseals with.
//
// Terraform never invokes this phase, and it is the one phase that must not be.
// Every other response here is public by construction, documented as safe for
// anyone with state access; this one carries a wrapping token that exchanges for
// a live credential, and an aws_lambda_invocation would write it into Terraform
// state. The caller is an operator running scripts/mint-appliance-credentials.sh.
//
// What is returned is wrapped rather than the token itself, so the credential
// never transits the channel that carries it to a node operator. See
// docs/decisions/2026-08-region-onboarding.md.
func (d *deps) applianceToken(ctx context.Context, req Request) (*Response, error) {
	if err := vaultinit.ValidateApplianceMachine(req.Region, req.Machine); err != nil {
		return nil, err
	}
	if d.cfg.OpenBaoAddr == "" {
		return nil, fmt.Errorf("FORGE_OPENBAO_ADDR is required for the appliance-token phase")
	}

	client, err := d.openBaoClient()
	if err != nil {
		return nil, err
	}
	rootToken, err := openBaoRootToken(ctx, d.keys, d.store)
	if err != nil {
		return nil, fmt.Errorf("read the openbao root token: %w", err)
	}
	client.SetToken(rootToken)

	plan, err := planApplianceToken(ctx, client, d.store, d.cfg.Stage, req)
	if err != nil {
		return nil, err
	}

	if !req.Confirm {
		slog.Info("appliance token plan prepared",
			"region", req.Region, "machine", req.Machine, "action", plan.Action, "legacy_step", plan.LegacyStep)
		return &Response{Phase: "appliance-token", DryRun: true, TokenPlan: plan}, nil
	}
	if plan.Action == tokenActionSkip {
		slog.Info("the machine already has a live unseal token, minting nothing",
			"region", req.Region, "machine", req.Machine, "accessor", plan.Accessor)
		if err := removeLegacyToken(ctx, client, d.store, plan); err != nil {
			return nil, err
		}
		return &Response{Phase: "appliance-token", TokenPlan: plan}, nil
	}

	result, err := mintApplianceToken(ctx, client, d.store, plan)
	if err != nil {
		return nil, err
	}
	// The node unwraps from outside the VPC, so this is the public hostname the
	// ALB serves OpenBao at, the same "ssm." + suffix the openbao module builds
	// in terraform/modules/platform/main.tf. OpenBaoAddr is the in-VPC address
	// only this Lambda can reach.
	result.UnsealAddress = "https://ssm." + d.cfg.HostnameSuffix
	return &Response{Phase: "appliance-token", TokenResult: result}, nil
}

// Token plan actions, which are also what the script prints.
const (
	tokenActionMint    = "mint"
	tokenActionReissue = "reissue"
	tokenActionSkip    = "skip"
	// tokenActionTakeOver mints the machine's own token and then revokes the
	// single token its region held before each machine had its own.
	tokenActionTakeOver = "take-over"
)

// What happens to the region's single token from before each machine had its
// own, reported as TokenPlan.LegacyStep.
const (
	// legacyStepRevoke revokes the live token after the machine's own is
	// recorded, then deletes its role and accessor.
	legacyStepRevoke = "revoke"
	// legacyStepRemove deletes the role and accessor of a token that has
	// already lapsed.
	legacyStepRemove = "remove"
)

// TokenPlan is what the dry run reports.
type TokenPlan struct {
	Region  string `json:"region"`
	Machine string `json:"machine"`
	// Action is mint, reissue, skip or take-over.
	Action string `json:"action"`
	// Accessor of the machine's token already on record, if any. Never the
	// token.
	Accessor string `json:"accessor,omitempty"`
	// TokenLive reports whether that recorded token still exists.
	TokenLive bool `json:"token_live"`
	// LegacyAccessor is the accessor of the single token the region held
	// before each machine had its own, while it is still on record.
	LegacyAccessor  string `json:"legacy_accessor,omitempty"`
	LegacyTokenLive bool   `json:"legacy_token_live"`
	// LegacyStep is revoke, remove or empty.
	LegacyStep string `json:"legacy_step,omitempty"`
	NodeCIDR   string `json:"node_cidr"`
	Period     string `json:"period"`
	WrapTTL    string `json:"wrap_ttl"`
	// KeyLatestVersion and KeyMinDecryptionVersion are read off the region's
	// transit key. The appliance's OpenBao snapshots carry a root key wrapped by
	// whichever version was latest when the appliance was initialised, and a
	// snapshot restores only while the key still decrypts that version. A
	// minimum above 1 can leave every snapshot unrestorable.
	KeyLatestVersion        int `json:"key_latest_version"`
	KeyMinDecryptionVersion int `json:"key_min_decryption_version"`
}

// planApplianceToken reads the state a mint would change and decides what to do.
func planApplianceToken(ctx context.Context, client *api.Client, store applianceTokenStore, stage string, req Request) (*TokenPlan, error) {
	key, err := requireApplianceKey(ctx, client, req.Region)
	if err != nil {
		return nil, err
	}

	latest, minDecryption, err := transitKeyVersions(key.Data)
	if err != nil {
		return nil, fmt.Errorf("transit key %s: %w", vaultinit.ApplianceKeyName(req.Region), err)
	}

	plan := &TokenPlan{
		Region:                  req.Region,
		Machine:                 req.Machine,
		NodeCIDR:                req.NodeCIDR,
		Period:                  valueOr(req.Period, defaultTokenPeriod),
		WrapTTL:                 valueOr(req.WrapTTL, defaultWrapTTL),
		KeyLatestVersion:        latest,
		KeyMinDecryptionVersion: minDecryption,
	}

	if err := validateTokenDurations(plan); err != nil {
		return nil, err
	}

	service := applianceService(req.Region)
	// A lookup that cannot answer stops the phase rather than falling through to
	// a mint. Treating it as "no token" is how one machine ends up with two live
	// credentials and no record of which it is using.
	if plan.Accessor, plan.TokenLive, err = recordedTokenLive(ctx, client, store, service, machineAccessorKey(req.Machine)); err != nil {
		return nil, err
	}
	if plan.LegacyAccessor, plan.LegacyTokenLive, err = recordedTokenLive(ctx, client, store, service, unsealTokenAccessorKey); err != nil {
		return nil, err
	}

	plan.Action, plan.LegacyStep = decideTokenAction(tokenState{
		machineLive:    plan.TokenLive,
		legacyRecorded: plan.LegacyAccessor != "",
		legacyLive:     plan.LegacyTokenLive,
	}, req.Reissue)
	if plan.Action == "" {
		return nil, fmt.Errorf(
			"region %s still holds the single unseal token it was given before each machine had its own (accessor %s), and it is live; "+
				"take it over from the machine running it, normally a: make mint-appliance-credentials STAGE=%s REGION=%s MACHINE=a MINT_ARGS=--reissue-unseal-token",
			req.Region, plan.LegacyAccessor, stage, req.Region)
	}
	return plan, nil
}

// recordedTokenLive reads an accessor from the store and reports whether its
// token still exists. An absent parameter is reported as no accessor.
func recordedTokenLive(ctx context.Context, client *api.Client, store applianceTokenStore, service, name string) (string, bool, error) {
	accessor, found, err := store.LookupPublic(ctx, service, name)
	if err != nil || !found {
		return "", false, err
	}
	live, err := vaultinit.TokenLive(ctx, client, accessor)
	if err != nil {
		return "", false, err
	}
	return accessor, live, nil
}

// transitKeyVersions reads latest_version and min_decryption_version from the
// data of a transit key read. The OpenBao client decodes numbers as
// json.Number, so that is the form accepted.
func transitKeyVersions(data map[string]any) (latest, minDecryption int, err error) {
	if latest, err = intField(data, "latest_version"); err != nil {
		return 0, 0, err
	}
	if minDecryption, err = intField(data, "min_decryption_version"); err != nil {
		return 0, 0, err
	}
	return latest, minDecryption, nil
}

func intField(data map[string]any, field string) (int, error) {
	number, ok := data[field].(json.Number)
	if !ok {
		return 0, fmt.Errorf("%s is %v, not a number", field, data[field])
	}
	value, err := number.Int64()
	if err != nil {
		return 0, fmt.Errorf("%s is %s, not an integer", field, number)
	}
	return int(value), nil
}

// requireApplianceKey reads a region's transit key and refuses a region the
// stage has not committed.
//
// The key is created by the vault phase from the stage's committed region list.
// Failing here rather than creating one keeps git the source of truth for which
// appliances a stage knows.
func requireApplianceKey(ctx context.Context, client *api.Client, region string) (*api.Secret, error) {
	name := vaultinit.ApplianceKeyName(region)
	key, err := client.Logical().ReadWithContext(ctx, "transit/keys/"+name)
	if err != nil {
		return nil, fmt.Errorf("read transit key %s: %w", name, err)
	}
	if key == nil {
		return nil, fmt.Errorf(
			"no transit key %s: add %q and its node's address to appliances in the stage's terraform.tfvars and merge, which creates the key and its policy",
			name, region)
	}
	return key, nil
}

// validateTokenDurations refuses an unparseable period or wrap TTL while nothing
// has been changed yet.
//
// OpenBao would reject these values itself, but only once the role write and the
// mint are already under way. Refusing during the dry run is what keeps a typo
// from being discovered halfway through a reissue.
func validateTokenDurations(plan *TokenPlan) error {
	for _, d := range []struct{ flag, value string }{
		{"--period", plan.Period},
		{"--wrap-ttl", plan.WrapTTL},
	} {
		if _, err := parseutil.ParseDurationSecond(d.value); err != nil {
			return fmt.Errorf("%s %q is not a duration openbao accepts: %w", d.flag, d.value, err)
		}
	}
	return nil
}

// tokenState is what a mint finds on record for one machine and its region.
type tokenState struct {
	// machineLive reports a token recorded for the machine that still exists.
	machineLive bool
	// legacyRecorded and legacyLive describe the single token the region held
	// before each machine had its own.
	legacyRecorded bool
	legacyLive     bool
}

// decideTokenAction settles what to do for a machine, and what to do with the
// region's single token from before each machine had its own. An empty action
// is a refusal.
//
// A live token is skipped, so the mint script can be re-run for an appliance
// that already holds one and mint only the credentials it lacks. The skip is
// what keeps minting from being the one operation in this project that is not
// idempotent: a second token means two live credentials for one machine, and
// nothing afterwards would say which of them the machine is using. A token
// that has already lapsed is a different case entirely and needs no flag,
// because a machine offline past its renewal period is the ordinary reason for
// it and minting again is the repair.
//
// While the region's single token is live, only a reissue may proceed, and it
// takes that token over. A plain mint is refused, because minting machines
// around it would leave a live token behind that no machine is listed for. The
// refusal applies even when the machine already holds a token of its own:
// that state is a takeover whose revocation failed, and a reissue finishes it.
func decideTokenAction(state tokenState, reissue bool) (action, legacyStep string) {
	if state.legacyLive {
		if !reissue {
			return "", ""
		}
		return tokenActionTakeOver, legacyStepRevoke
	}
	if state.legacyRecorded {
		legacyStep = legacyStepRemove
	}
	switch {
	case !state.machineLive:
		return tokenActionMint, legacyStep
	case reissue:
		return tokenActionReissue, legacyStep
	default:
		return tokenActionSkip, legacyStep
	}
}

// mintApplianceToken writes the machine's token role and issues the wrapped
// token.
//
// A reissue or takeover revokes the tokens it replaces last, once the
// replacement is minted and recorded. Revoking first would leave the machine
// with no renewable credential every time the role write or the mint that
// follows it failed, and it would stop being able to unseal at its next
// restart because of a reissue that never produced anything.
func mintApplianceToken(ctx context.Context, client *api.Client, store applianceTokenStore, plan *TokenPlan) (*TokenResult, error) {
	cfg := vaultinit.ApplianceTokenConfig{
		Region:   plan.Region,
		Machine:  plan.Machine,
		NodeCIDR: plan.NodeCIDR,
		Period:   plan.Period,
	}
	machine := vaultinit.ApplianceMachineRoleName(plan.Region, plan.Machine)

	slog.Info("writing the appliance token role",
		"machine", machine, "cidr", plan.NodeCIDR, "period", plan.Period)
	if err := vaultinit.EnsureApplianceTokenRole(ctx, client, cfg); err != nil {
		return nil, err
	}

	slog.Info("minting the unseal token, wrapped", "machine", machine, "wrap_ttl", plan.WrapTTL)
	wrappingToken, accessor, err := vaultinit.MintApplianceToken(ctx, client, cfg, plan.WrapTTL)
	if err != nil {
		return nil, err
	}

	if err := recordMintedAccessor(ctx, client, store, applianceService(plan.Region), machineAccessorKey(plan.Machine), accessor); err != nil {
		return nil, err
	}

	// The accessor is logged and the token is not. This is the only value in the
	// project that must stay out of CloudWatch.
	slog.Info("minted the unseal token", "machine", machine, "accessor", accessor)

	if plan.Accessor != "" && plan.TokenLive && plan.Action != tokenActionMint {
		slog.Warn("revoking the machine's previous unseal token", "machine", machine, "accessor", plan.Accessor)
		if err := vaultinit.RevokeTokenByAccessor(ctx, client, plan.Accessor); err != nil {
			// The replacement is live and recorded, so the old accessor is no
			// longer anywhere but here. Naming it is what lets the operator
			// finish the revocation by hand, and the machine keeps renewing
			// that token until they do.
			return nil, fmt.Errorf(
				"the %s replacement token was minted and recorded, but the previous one is still live and is no longer on record; revoke accessor %s by hand: %w",
				machine, plan.Accessor, err)
		}
	}

	if err := removeLegacyToken(ctx, client, store, plan); err != nil {
		return nil, err
	}

	return &TokenResult{
		Region:        plan.Region,
		Machine:       plan.Machine,
		WrappingToken: wrappingToken,
		Accessor:      accessor,
		WrapTTL:       plan.WrapTTL,
		Period:        plan.Period,
		NodeCIDR:      plan.NodeCIDR,
	}, nil
}

// removeLegacyToken carries out the plan's step for the single token the region
// held before each machine had its own: revoke it, delete its role, and delete
// its accessor last.
//
// The accessor goes last so a failure at any earlier step leaves it on record,
// and the next mint finds it and finishes the job. The role goes only together
// with its token, because OpenBao refuses to renew a token whose role no longer
// exists, and a running node would stop renewing.
func removeLegacyToken(ctx context.Context, client *api.Client, store applianceTokenStore, plan *TokenPlan) error {
	if plan.LegacyStep == "" {
		return nil
	}

	if plan.LegacyStep == legacyStepRevoke {
		slog.Warn("revoking the region's single unseal token, which the machine's own replaces",
			"region", plan.Region, "machine", plan.Machine, "accessor", plan.LegacyAccessor)
		if err := vaultinit.RevokeTokenByAccessor(ctx, client, plan.LegacyAccessor); err != nil {
			return fmt.Errorf(
				"the %s token was minted and recorded, but the region's single token is still live; run the same reissue again, or revoke accessor %s by hand: %w",
				vaultinit.ApplianceMachineRoleName(plan.Region, plan.Machine), plan.LegacyAccessor, err)
		}
	}

	if err := vaultinit.RemoveApplianceTokenRole(ctx, client, vaultinit.ApplianceKeyName(plan.Region)); err != nil {
		return err
	}
	if _, err := store.Delete(ctx, applianceService(plan.Region), unsealTokenAccessorKey); err != nil {
		return err
	}
	slog.Info("removed the region's single unseal token", "region", plan.Region, "accessor", plan.LegacyAccessor)
	return nil
}

// accessorRecorder writes a minted token's accessor to the parameter store.
type accessorRecorder interface {
	PutPublic(ctx context.Context, service, name, value string) error
}

// recordMintedAccessor records the accessor of a freshly minted token, revoking
// that token if the write fails.
//
// An unrecorded accessor is a token nothing can revoke, which is worse than a
// failed mint the operator can simply run again. Revoking here turns the first
// into the second.
//
// A crash rather than an error between the mint and this write still strands a
// token nothing records, and the operator's retry mints a second one. That one
// needs no clean-up: its wrapping token was returned to nobody, it is bound to
// the machine's own address, and unrenewed it dies at the end of its period.
func recordMintedAccessor(ctx context.Context, client *api.Client, store accessorRecorder, service, name, accessor string) error {
	err := store.PutPublic(ctx, service, name, accessor)
	if err == nil {
		return nil
	}

	if revokeErr := vaultinit.RevokeTokenByAccessor(ctx, client, accessor); revokeErr != nil {
		// Naming the accessor is what lets an operator finish the job by hand.
		return fmt.Errorf("record the minted accessor: %w, and revoking accessor %s failed: %w",
			err, accessor, revokeErr)
	}
	return fmt.Errorf("record the minted accessor, so the token was revoked: %w", err)
}

// TokenResult carries the wrapped credential back to the operator.
//
// WrappingToken is the one secret any phase returns. It is single-use and
// short-lived, and the script that reads it prints it once and keeps it out of
// every log.
type TokenResult struct {
	Region        string `json:"region"`
	Machine       string `json:"machine"`
	WrappingToken string `json:"wrapping_token"`
	Accessor      string `json:"accessor"`
	WrapTTL       string `json:"wrap_ttl"`
	Period        string `json:"period"`
	NodeCIDR      string `json:"node_cidr"`
	// UnsealAddress is where the node unwraps, which is also where it unseals.
	UnsealAddress string `json:"unseal_address"`
}
