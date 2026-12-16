// Command provision mints every secret a Forge stage needs and seeds its
// databases, running as a Lambda inside the VPC.
//
// It exists so that private keys are generated where they will be used rather
// than on an operator's laptop. Terraform invokes it and receives only public
// identifiers: DIDs, wallet addresses, and the names of what was created. No
// private key ever enters Terraform state, and nothing is written to a local
// disk anywhere in the flow.
//
// Terraform drives seed and vault as two phases, because the ordering is
// circular otherwise. OpenBao stores its data in Postgres, so its database
// must exist before it starts; but OpenBao must be running before it can be
// configured. Phase seed runs after RDS and before OpenBao; phase vault runs
// once OpenBao is serving. Terraform also drives phase analyze on a stage that
// allows a major version upgrade and applies it at once, after the database
// changes version; it only reads data.
//
// Every other phase is for an operator, and Terraform must never invoke it: an
// apply must not move money, issue a credential or delete a registration. An
// operator runs each one through a script in scripts/ that shows the plan and
// asks before acting. The switch in handle lists them all.
//
// The same image also runs the fwss-watch function, which reads the stage's
// FWSS proxy on a schedule; see fwsswatch.go.
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"time"

	"github.com/aws/aws-lambda-go/lambda"
	"github.com/aws/aws-lambda-go/lambdacontext"
	"github.com/aws/aws-sdk-go-v2/aws/ratelimit"
	"github.com/aws/aws-sdk-go-v2/aws/retry"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/secretsmanager"
	"github.com/aws/aws-sdk-go-v2/service/ssm"

	"github.com/fil-forge/infra-central/internal/fund"
	"github.com/fil-forge/infra-central/internal/onboard"
	"github.com/fil-forge/infra-central/internal/secretstore"
	"github.com/fil-forge/infra-central/internal/ssmstore"
)

// Request is the event Terraform sends through aws_lambda_invocation.
type Request struct {
	Phase string `json:"phase"`
	// Trigger is ignored by the handler. It exists so a caller can force a
	// re-invocation by changing the input, which is how aws_lambda_invocation
	// decides whether to call again.
	Trigger string `json:"trigger,omitempty"`

	// --- analyze phase only ---

	// Target names the cluster to analyze: "central", the default, or
	// "pandora".
	Target string `json:"target,omitempty"`

	// --- vault phase only ---

	// ApplianceRegions and RetiredApplianceRegions are the region labels this
	// stage seals appliances for, and the ones it has retired. Both come from
	// committed tfvars, so they reach the phase through the invocation input and
	// changing either re-invokes on their own. Git is the source of truth: the
	// phase reconciles OpenBao against these two lists and refuses to touch a
	// key that neither one names.
	ApplianceRegions        []string `json:"appliance_regions,omitempty"`
	RetiredApplianceRegions []string `json:"retired_appliance_regions,omitempty"`
	// ApplianceMachines lists each live region's machines by their one-letter
	// suffix, and must list every live region: the phase revokes the token and
	// deletes the role of any machine Central knows and the list leaves out.
	ApplianceMachines map[string][]string `json:"appliance_machines,omitempty"`

	// --- appliance-token, appliance-backup-key and retire phases ---

	// Region is the appliance's region label, naming its transit key and policy
	// for the appliance-token phase, its backup writer user and key prefix for
	// appliance-backup-key, and the provider row and parameter prefix for
	// retire.
	Region string `json:"region,omitempty"`

	// --- appliance-token phase only ---

	// Machine is the one-letter suffix of the machine the token is for, as the
	// stage's appliances list it.
	Machine string `json:"machine,omitempty"`
	// NodeCIDR is the machine's egress address as a /32. The token is bound to
	// it and is worthless anywhere else.
	NodeCIDR string `json:"node_cidr,omitempty"`
	// Period overrides the default in appliancetoken.go.
	Period string `json:"period,omitempty"`

	// --- appliance-token and appliance-backup-key phases ---

	// WrapTTL overrides the default in appliancetoken.go.
	WrapTTL string `json:"wrap_ttl,omitempty"`
	// Reissue replaces the region's existing credential. The appliance-token
	// phase revokes the old token after minting its replacement; the
	// appliance-backup-key phase deletes the old keys before minting. Without it
	// a region that already holds the credential is skipped, because two
	// standing credentials for one node is a state nothing can reason about.
	Reissue bool `json:"reissue,omitempty"`

	// --- onboard phase only ---

	// The appliance presenting itself. Piri's DID belongs to a key generated on
	// the node, and the proof is signed by it, so neither is derivable here.
	// Ingot's is derived from its region and the stage's filonecontent.com
	// suffix, following the Forge service identity RFC.
	PiriDID string `json:"piri_did,omitempty"`
	PiriURL string `json:"piri_url,omitempty"`
	// IngotDID is accepted only to be refused, so a caller working from the old
	// contract is told the input is gone rather than having it ignored.
	IngotDID string `json:"ingot_did,omitempty"`
	// PiriProof is the delegation the appliance signed for sprue, in whatever
	// container ucantool wrote, given as text.
	PiriProof string `json:"piri_proof,omitempty"`
	// PiriProofB64 is the same delegation base64-encoded, which is how
	// scripts/onboard-appliance.sh sends it. A bare DAG-CBOR container is binary
	// and carries NUL bytes, and neither a shell variable nor a JSON string can
	// hold one, so the script encodes every proof file rather than guessing
	// which form it holds. The two fields are mutually exclusive.
	PiriProofB64 string `json:"piri_proof_b64,omitempty"`
	// Weights default to smelt's 100/100.
	Weight            int `json:"weight,omitempty"`
	ReplicationWeight int `json:"replication_weight,omitempty"`
	// PiriPath is the Piri's failure domain path, widest first: region, site,
	// enclosure, disk. Recorded once per Piri.
	PiriPath []string `json:"piri_path,omitempty"`
	// Level is the index into each path that the region's stripes are spread
	// across. Recorded once per region; omitted, the recorded one holds.
	Level *uint64 `json:"level,omitempty"`

	// --- fund, appliance-token, appliance-backup-key, appliance-root-store,
	// onboard, retire, reset-apps, mint-next and promote-next phases ---

	// Confirm must be true before a phase signs or mints anything. Without it
	// the phase reports its plan and stops, so no invocation moves money or
	// issues a credential by accident.
	Confirm bool `json:"confirm,omitempty"`

	// --- reset-apps phase only ---

	// AllowProduction lets the reset-apps phase run on the prod stage, which it
	// otherwise refuses. It has no effect on any other stage.
	AllowProduction bool `json:"allow_production,omitempty"`

	// --- appliance-root-store phase only ---

	// RootToken and RecoveryKey are what an appliance's OpenBao printed at
	// init. They are secret: the phase stores them and never logs or returns
	// them, and scripts/store-appliance-root-credentials.sh keeps them off
	// every command line.
	RootToken   string `json:"root_token,omitempty"`
	RecoveryKey string `json:"recovery_key,omitempty"`

	// --- fund phase only ---

	// Token names the payment token to fund: "usdfc", or a name from the
	// stage's payment_tokens. Empty means USDFC.
	Token string `json:"token,omitempty"`

	// Amounts are decimal strings in whole tokens of Token, exactly as the
	// operator typed them, so the number shown in the confirmation prompt is
	// the number that is signed. Empty means the default.
	Deposit         string `json:"deposit,omitempty"`
	LockupAllowance string `json:"lockup_allowance,omitempty"`
	RateAllowance   string `json:"rate_allowance,omitempty"`
	MaxLockupPeriod uint64 `json:"max_lockup_period,omitempty"`
	ForceDeposit    bool   `json:"force_deposit,omitempty"`
}

// Response carries public material back into Terraform state. Every field here
// is safe to read by anyone with state access, which is the point.
type Response struct {
	Phase string `json:"phase"`

	// DIDs maps a service name to its did:key.
	DIDs map[string]string `json:"dids,omitempty"`
	// Addresses maps a wallet name to its EIP-55 address, the value to fund.
	Addresses map[string]string `json:"addresses,omitempty"`
	// Secrets maps a service and key name to the full ARN of the Secrets
	// Manager secret holding it. The apps root hands these to ECS.
	Secrets map[string]map[string]string `json:"secrets,omitempty"`
	// Databases lists the Postgres databases now present.
	Databases []string `json:"databases,omitempty"`
	// Analyzed lists the databases the analyze phase ran ANALYZE in.
	Analyzed []string `json:"analyzed,omitempty"`
	// BackupReplicaRegion is the region the seed phase replicated the keys to.
	// Terraform checks it against the region it configured, so an image that
	// predates replication fails the apply rather than skipping it.
	BackupReplicaRegion string `json:"backup_replica_region,omitempty"`
	// Replicated lists the secrets this invocation added a DR replica to. Like
	// Created, it is empty on a steady-state apply.
	Replicated []string `json:"replicated,omitempty"`
	// Created lists parameters and secrets this invocation minted. On a steady-state apply
	// it is empty, which is the signal that nothing was regenerated.
	Created []string `json:"created"`

	// Initialised reports whether this invocation initialised OpenBao.
	Initialised bool `json:"initialised,omitempty"`

	// ApplianceKeys lists the transit keys this stage now holds, one per live
	// region. Retired lists the regions this invocation destroyed keys for.
	ApplianceKeys     []string `json:"appliance_keys,omitempty"`
	RetiredAppliances []string `json:"retired_appliances,omitempty"`
	// ApplianceMachines echoes the machines the vault phase reconciled, keyed
	// by region. Terraform checks it against what it sent, so an image that
	// does not reconcile machines fails the apply.
	// RemovedMachines lists the machines, as <region>-<machine>, whose token
	// this invocation revoked because the list no longer names them.
	ApplianceMachines map[string][]string `json:"appliance_machines,omitempty"`
	RemovedMachines   []string            `json:"removed_machines,omitempty"`

	// DryRun is true when a phase reported a plan without acting.
	DryRun     bool         `json:"dry_run,omitempty"`
	FundPlan   *fund.Plan   `json:"fund_plan,omitempty"`
	FundResult *fund.Result `json:"fund_result,omitempty"`

	// TokenPlan and TokenResult belong to the appliance-token phase.
	//
	// TokenResult is the one field in this struct that is not safe to put in
	// Terraform state: it carries a wrapping token that exchanges for a live
	// credential. That is why no aws_lambda_invocation calls that phase.
	TokenPlan   *TokenPlan   `json:"token_plan,omitempty"`
	TokenResult *TokenResult `json:"token_result,omitempty"`

	// BackupKeyPlan and BackupKeyResult belong to the appliance-backup-key
	// phase. The result carries a wrapping token that exchanges for a secret
	// access key, so it is no safer for Terraform state than TokenResult.
	BackupKeyPlan   *BackupKeyPlan   `json:"backup_key_plan,omitempty"`
	BackupKeyResult *BackupKeyResult `json:"backup_key_result,omitempty"`

	// RootCredentialsPlan and RootCredentialsResult belong to the
	// appliance-root-store phase, and carry only a region and version numbers.
	RootCredentialsPlan   *RootCredentialsPlan   `json:"root_credentials_plan,omitempty"`
	RootCredentialsResult *RootCredentialsResult `json:"root_credentials_result,omitempty"`

	// OnboardPlan and OnboardResult belong to the onboard phase. Both are
	// public: the result's proof is a delegation, which is useless without the
	// audience's own key.
	OnboardPlan   *onboard.Plan   `json:"onboard_plan,omitempty"`
	OnboardResult *onboard.Result `json:"onboard_result,omitempty"`

	// RetirePlan and RetireResult belong to the retire phase, and carry only
	// DIDs, row counts and parameter names.
	RetirePlan   *RetirePlan   `json:"retire_plan,omitempty"`
	RetireResult *RetireResult `json:"retire_result,omitempty"`

	// ResetAppsPlan and ResetAppsResult belong to the reset-apps phase, and
	// carry only database names and a count of secrets.
	ResetAppsPlan   *ResetAppsPlan   `json:"reset_apps_plan,omitempty"`
	ResetAppsResult *ResetAppsResult `json:"reset_apps_result,omitempty"`

	// NextKeysPlan and NextKeysResult belong to the mint-next and
	// promote-next phases, and carry only names and addresses.
	NextKeysPlan   *NextKeys `json:"next_keys_plan,omitempty"`
	NextKeysResult *NextKeys `json:"next_keys_result,omitempty"`
}

// baseLogger is the logger every invocation's default logger derives from.
var baseLogger = slog.New(slog.NewJSONHandler(os.Stderr, nil))

func main() {
	slog.SetDefault(baseLogger)
	if os.Getenv("FORGE_FUNCTION") == fwssWatchFunction {
		lambda.Start(fwssWatch)
		return
	}
	lambda.Start(handle)
}

func handle(ctx context.Context, req Request) (*Response, error) {
	requestID := beginInvocation(ctx, baseLogger)

	cfg, err := loadConfig()
	if err != nil {
		return nil, err
	}

	awsCfg, err := awsconfig.LoadDefaultConfig(ctx)
	if err != nil {
		return nil, fmt.Errorf("load AWS config: %w", err)
	}

	secretsClient := secretsmanager.NewFromConfig(awsCfg)
	deps := &deps{
		cfg:       cfg,
		store:     ssmstore.New(ssm.NewFromConfig(awsCfg, throttleTolerantRetries), cfg.Stage),
		keys:      secretstore.New(secretsClient, cfg.Stage),
		secrets:   secretsClient,
		requestID: requestID,
	}

	// Every log line here announces the step about to start, never the one
	// that just finished. A phase fails by hanging at least as often as it
	// fails by returning an error, and the last line of a hung invocation
	// should name what it is stuck on rather than the last thing that worked.
	//
	// The phase is logged first because all three share one log group, and
	// without this line a stream gives no clue which one it belongs to.
	slog.Info("starting phase", "phase", req.Phase, "stage", cfg.Stage)

	switch req.Phase {
	case "seed":
		return deps.seed(ctx)
	case "vault":
		return deps.vault(ctx, req)
	case "analyze":
		return deps.analyze(ctx, req)
	case "fund":
		return deps.fund(ctx, req)
	case "appliance-token":
		return deps.applianceToken(ctx, req)
	case "appliance-backup-key":
		return deps.applianceBackupKey(ctx, req)
	case "appliance-root-store":
		return deps.applianceRootStore(ctx, req)
	case "onboard":
		return deps.onboardPhase(ctx, req)
	case "retire":
		return deps.retirePhase(ctx, req)
	case "reset-apps":
		return deps.resetAppsPhase(ctx, req)
	case "mint-next":
		return deps.mintNextPhase(ctx, req)
	case "promote-next":
		return deps.promoteNextPhase(ctx, req)
	default:
		return nil, fmt.Errorf(
			"unknown phase %q; want \"seed\", \"vault\", \"analyze\", \"fund\", \"appliance-token\", \"appliance-backup-key\", \"appliance-root-store\", \"onboard\", \"retire\", \"reset-apps\", \"mint-next\" or \"promote-next\"", req.Phase)
	}
}

// beginInvocation tags every log line of this invocation with the Lambda
// request ID and returns it. CloudTrail records the same ID for the Invoke,
// and the OpenBao client sends it as X-Correlation-Id, so one value finds the
// caller, the function's log and OpenBao's audit entries; docs/observability.md
// has the lookup. Outside Lambda there is no ID, and the lines go untagged.
//
// It replaces the default logger rather than threading a logger through every
// phase. An execution environment runs one invocation at a time and nothing
// here starts a goroutine, so the default logger belongs to the invocation in
// progress. It derives from base every time, so a warm environment does not
// carry the previous invocation's ID along.
func beginInvocation(ctx context.Context, base *slog.Logger) string {
	lc, ok := lambdacontext.FromContext(ctx)
	if !ok || lc.AwsRequestID == "" {
		slog.SetDefault(base)
		return ""
	}
	slog.SetDefault(base.With("request_id", lc.AwsRequestID))
	return lc.AwsRequestID
}

// throttleTolerantRetries slows the SSM client down to the write quota instead
// of failing the invocation.
//
// PutParameter is capped at 3 transactions per second on standard throughput,
// and the seed phase writes dozens of parameters back to back, so a first apply
// is throttled by design. The SDK's default retryer gives up after three
// attempts with sub-second backoff, which is not enough to wait out a quota
// this small. Adaptive mode adds a client-side rate limiter that learns the
// real rate from the throttling responses, so the burst is paced rather than
// retried blindly.
func throttleTolerantRetries(o *ssm.Options) {
	o.Retryer = retry.NewAdaptiveMode(func(ao *retry.AdaptiveModeOptions) {
		ao.StandardOptions = append(ao.StandardOptions, func(so *retry.StandardOptions) {
			so.MaxAttempts = 10
			so.MaxBackoff = 10 * time.Second
			// The default token bucket stops retrying once a run has spent its
			// budget, which is the wrong trade here: the Lambda has a 600s
			// timeout and nothing else competing for the quota.
			so.RateLimiter = ratelimit.None
		})
	})
}

// deps is what every phase needs: configuration, the two stores and the
// Secrets Manager client that reads the RDS master secret.
type deps struct {
	cfg   config
	store *ssmstore.Store
	// keys holds the service identities and the wallets.
	keys    *secretstore.Store
	secrets *secretsmanager.Client
	// requestID is the Lambda request ID, empty outside Lambda. The OpenBao
	// client sends it with every request; see beginInvocation.
	requestID string
}

// addSecret records the ARN of a secret the seed phase ensured.
func (r *Response) addSecret(service, name, arn string) {
	if r.Secrets == nil {
		r.Secrets = map[string]map[string]string{}
	}
	if r.Secrets[service] == nil {
		r.Secrets[service] = map[string]string{}
	}
	r.Secrets[service][name] = arn
}
