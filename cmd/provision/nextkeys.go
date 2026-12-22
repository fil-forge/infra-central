package main

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/fil-forge/infra-central/internal/keygen"
	"github.com/fil-forge/infra-central/internal/secretstore"
)

// The mint-next and promote-next phases replace both wallets with keys minted
// in advance, for a stage that moves to another chain. The payer grants the
// signing service a session key on the new chain, so the payer needs the new
// signing key's address before the cutover, while the stage keeps signing with
// the live key until then.
//
// mint-next creates each replacement beside its live key, as <name>-next, and
// publishes only its address. promote-next writes each replacement onto the live
// secret and removes the -next copies. The live secret keeps its ARN, which ECS
// pins, so the services pick up the new key on their next deployment, and the
// key it replaced stays readable as the secret's AWSPREVIOUS version.
//
// Neither phase touches the DR replica. A -next key holds no funds and has none;
// the live secret's replica follows every value written to it.
//
// No key value reaches a log line, an error message or the response.

// nextSuffix marks a replacement key and its address parameter.
const nextSuffix = "-next"

// The actions promote-next plans for a wallet.
const (
	// nextActionPromote writes the replacement onto the live secret.
	nextActionPromote = "promote"
	// nextActionFinish deletes an address parameter an earlier run left behind
	// after it had promoted the key and deleted the secret.
	nextActionFinish = "finish"
	// nextActionNone means the wallet has no replacement.
	nextActionNone = "none"
)

// nextKeyStore is the part of secretstore.Store the two phases need.
type nextKeyStore interface {
	Name(service, name string) string
	Lookup(ctx context.Context, service, name string) (secretstore.Secret, bool, error)
	Create(ctx context.Context, service, name, value string) (secretstore.Secret, bool, error)
	PutIfChanged(ctx context.Context, service, name, value string) (secretstore.Secret, error)
	DeleteNow(ctx context.Context, service, name string) error
}

// nextPublicStore is the part of ssmstore.Store the two phases need.
type nextPublicStore interface {
	Path(service, name string) string
	LookupPublic(ctx context.Context, service, name string) (string, bool, error)
	PutPublic(ctx context.Context, service, name, value string) error
	Delete(ctx context.Context, service string, names ...string) ([]string, error)
}

// NextKeys reports both phases' plans and results. Every field is public.
type NextKeys struct {
	Stage string    `json:"stage"`
	Keys  []NextKey `json:"keys"`
}

// NextKey is one wallet and its replacement.
type NextKey struct {
	// Secret and AddressParameter name the replacement's secret and the SSM
	// parameter holding its address.
	Secret           string `json:"secret"`
	AddressParameter string `json:"address_parameter"`
	// CurrentAddress is the address the live key derives before the phase
	// runs, empty when the stage has no live key.
	CurrentAddress string `json:"current_address,omitempty"`
	// NextAddress is the replacement's address, empty until it is minted.
	NextAddress string `json:"next_address,omitempty"`
	// Action is what promote-next does with the wallet.
	Action string `json:"action,omitempty"`
}

// mintNextPhase mints each wallet's replacement and publishes its address.
func (d *deps) mintNextPhase(ctx context.Context, req Request) (*Response, error) {
	return mintNext(ctx, d.keys, d.store, d.cfg.Stage, req.Confirm)
}

// promoteNextPhase writes each replacement onto its live secret.
func (d *deps) promoteNextPhase(ctx context.Context, req Request) (*Response, error) {
	return promoteNext(ctx, d.keys, d.store, d.cfg.Stage, req.Confirm)
}

// mintNext refuses a stage where any replacement, or its address, exists
// already: overwriting one would lose a key the payer may have granted.
//
// A run that fails part-way leaves some replacements in place, and the next
// run refuses. docs/next-keys.md says how to clear them.
func mintNext(ctx context.Context, keys nextKeyStore, public nextPublicStore, stage string, confirm bool) (*Response, error) {
	report := &NextKeys{Stage: stage, Keys: []NextKey{}}

	for _, spec := range wallets {
		key := spec.nextKey(keys, public)

		if _, found, err := keys.Lookup(ctx, spec.service, spec.nextName()); err != nil {
			return nil, err
		} else if found {
			return nil, fmt.Errorf("%s already exists; promote it with promote-next, or delete it as docs/next-keys.md describes", key.Secret)
		}
		if _, found, err := public.LookupPublic(ctx, spec.service, spec.nextAddressName()); err != nil {
			return nil, err
		} else if found {
			return nil, fmt.Errorf("%s already exists; promote its key with promote-next, or delete it as docs/next-keys.md describes", key.AddressParameter)
		}

		current, _, err := public.LookupPublic(ctx, spec.service, spec.addressName())
		if err != nil {
			return nil, err
		}
		key.CurrentAddress = current
		report.Keys = append(report.Keys, key)
	}

	if !confirm {
		slog.Info("mint-next plan prepared", "keys", len(report.Keys))
		return &Response{Phase: "mint-next", DryRun: true, NextKeysPlan: report}, nil
	}

	for i, spec := range wallets {
		key := &report.Keys[i]

		slog.Info("minting the next key", "secret", key.Secret)
		wallet, err := keygen.GenerateEVMWallet()
		if err != nil {
			return nil, fmt.Errorf("generate %s: %w", key.Secret, err)
		}
		stored, created, err := keys.Create(ctx, spec.service, spec.nextName(), spec.encode(wallet))
		if err != nil {
			return nil, err
		}
		if !created {
			return nil, fmt.Errorf("%s was created concurrently; refusing to publish the address of a key this run did not mint", key.Secret)
		}

		address, err := walletAddress(spec, key.Secret, stored.Value)
		if err != nil {
			return nil, err
		}
		slog.Info("publishing the next key's address", "parameter", key.AddressParameter, "address", address)
		if err := public.PutPublic(ctx, spec.service, spec.nextAddressName(), address); err != nil {
			return nil, err
		}
		key.NextAddress = address
	}

	return &Response{Phase: "mint-next", NextKeysResult: report}, nil
}

// promoteNext checks every wallet before it writes anything, so a replacement
// that does not derive its published address, the one the payer granted,
// stops the run with both live keys unchanged.
//
// Each wallet then goes in turn: its live secret takes the replacement's
// value, is read back and checked, its address parameter is overwritten, and
// only then are the -next secret and parameter deleted. A run that fails
// part-way can run again: a promoted wallet with nothing left over plans
// nothing, and one whose -next parameter outlived its secret plans a finish.
func promoteNext(ctx context.Context, keys nextKeyStore, public nextPublicStore, stage string, confirm bool) (*Response, error) {
	report := &NextKeys{Stage: stage, Keys: []NextKey{}}
	nextValues := make([]string, len(wallets))
	pending := 0

	for i, spec := range wallets {
		key, nextValue, err := planPromotion(ctx, keys, public, spec)
		if err != nil {
			return nil, err
		}
		if key.Action != nextActionNone {
			pending++
		}
		report.Keys = append(report.Keys, key)
		nextValues[i] = nextValue
	}
	if pending == 0 {
		return nil, fmt.Errorf("stage %s has no -next keys to promote; mint them with mint-next first", stage)
	}

	if !confirm {
		slog.Info("promote-next plan prepared", "keys", pending)
		return &Response{Phase: "promote-next", DryRun: true, NextKeysPlan: report}, nil
	}

	for i, spec := range wallets {
		key := report.Keys[i]
		switch key.Action {
		case nextActionPromote:
			if err := promoteWallet(ctx, keys, public, spec, key, nextValues[i]); err != nil {
				return nil, err
			}
		case nextActionFinish:
			if err := finishWallet(ctx, public, spec, key); err != nil {
				return nil, err
			}
		}
	}

	slog.Info("promote-next complete", "keys", pending)
	return &Response{Phase: "promote-next", NextKeysResult: report}, nil
}

// planPromotion reads one wallet's live key and replacement and decides what
// promoting it takes. It returns the replacement's value for the write.
func planPromotion(ctx context.Context, keys nextKeyStore, public nextPublicStore, spec walletSpec) (NextKey, string, error) {
	key := spec.nextKey(keys, public)
	liveName := keys.Name(spec.service, spec.name)

	live, found, err := keys.Lookup(ctx, spec.service, spec.name)
	if err != nil {
		return NextKey{}, "", err
	}
	if !found {
		return NextKey{}, "", fmt.Errorf("%s does not exist; the seed phase mints it, and promote-next only replaces it", liveName)
	}
	key.CurrentAddress, err = walletAddress(spec, liveName, live.Value)
	if err != nil {
		return NextKey{}, "", err
	}

	next, nextFound, err := keys.Lookup(ctx, spec.service, spec.nextName())
	if err != nil {
		return NextKey{}, "", err
	}
	published, publishedFound, err := public.LookupPublic(ctx, spec.service, spec.nextAddressName())
	if err != nil {
		return NextKey{}, "", err
	}

	switch {
	case nextFound:
		if !publishedFound {
			return NextKey{}, "", fmt.Errorf("%s has no %s, the address the payer was given; refusing to promote a key nobody can check",
				key.Secret, key.AddressParameter)
		}
		derived, err := walletAddress(spec, key.Secret, next.Value)
		if err != nil {
			return NextKey{}, "", err
		}
		if derived != published {
			return NextKey{}, "", fmt.Errorf("%s derives %s, but %s records %s; refusing to promote it",
				key.Secret, derived, key.AddressParameter, published)
		}
		key.NextAddress, key.Action = derived, nextActionPromote
		return key, next.Value, nil

	case publishedFound:
		if key.CurrentAddress != published {
			return NextKey{}, "", fmt.Errorf("%s is gone, but %s records %s and %s derives %s; resolve it by hand",
				key.Secret, key.AddressParameter, published, liveName, key.CurrentAddress)
		}
		key.NextAddress, key.Action = published, nextActionFinish
		return key, "", nil

	default:
		key.Action = nextActionNone
		return key, "", nil
	}
}

func promoteWallet(ctx context.Context, keys nextKeyStore, public nextPublicStore, spec walletSpec, key NextKey, nextValue string) error {
	liveName := keys.Name(spec.service, spec.name)

	slog.Info("writing the next key onto the live secret", "secret", liveName, "address", key.NextAddress)
	if _, err := keys.PutIfChanged(ctx, spec.service, spec.name, nextValue); err != nil {
		return err
	}

	// Read back before deleting the only other copy.
	stored, found, err := keys.Lookup(ctx, spec.service, spec.name)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("%s is missing after the write; %s is kept", liveName, key.Secret)
	}
	derived, err := walletAddress(spec, liveName, stored.Value)
	if err != nil {
		return err
	}
	if derived != key.NextAddress {
		return fmt.Errorf("%s derives %s after the write, want %s; %s is kept", liveName, derived, key.NextAddress, key.Secret)
	}

	slog.Info("publishing the live key's address", "parameter", public.Path(spec.service, spec.addressName()), "address", derived)
	if err := public.PutPublic(ctx, spec.service, spec.addressName(), derived); err != nil {
		return err
	}

	slog.Info("deleting the next key", "secret", key.Secret)
	if err := keys.DeleteNow(ctx, spec.service, spec.nextName()); err != nil {
		return err
	}
	slog.Info("deleting the next key's address", "parameter", key.AddressParameter)
	_, err = public.Delete(ctx, spec.service, spec.nextAddressName())
	return err
}

// finishWallet completes a promotion whose secret is already gone. The live
// address is written again in case the earlier run stopped before it.
func finishWallet(ctx context.Context, public nextPublicStore, spec walletSpec, key NextKey) error {
	slog.Info("publishing the live key's address", "parameter", public.Path(spec.service, spec.addressName()), "address", key.NextAddress)
	if err := public.PutPublic(ctx, spec.service, spec.addressName(), key.NextAddress); err != nil {
		return err
	}
	slog.Info("deleting the next key's address", "parameter", key.AddressParameter)
	_, err := public.Delete(ctx, spec.service, spec.nextAddressName())
	return err
}

// walletAddress derives a stored wallet's address. A value that does not parse
// is reported without the parser's error, which can quote part of the key.
func walletAddress(spec walletSpec, secretName, value string) (string, error) {
	wallet, err := parseWallet(spec, value)
	if err != nil {
		return "", fmt.Errorf("%s does not hold a valid %s key", secretName, spec.name)
	}
	return wallet.Address, nil
}

func (spec walletSpec) nextName() string        { return spec.name + nextSuffix }
func (spec walletSpec) addressName() string     { return spec.name + ".address" }
func (spec walletSpec) nextAddressName() string { return spec.nextName() + ".address" }

// nextKey names the replacement's secret and address parameter.
func (spec walletSpec) nextKey(keys nextKeyStore, public nextPublicStore) NextKey {
	return NextKey{
		Secret:           keys.Name(spec.service, spec.nextName()),
		AddressParameter: public.Path(spec.service, spec.nextAddressName()),
	}
}
