package main

import (
	"context"
	"reflect"
	"strings"
	"testing"

	"github.com/fil-forge/infra-central/internal/keygen"
	"github.com/fil-forge/infra-central/internal/secretstore"
)

// fakeLegacy is the SSM side of a key move: SecureStrings and public records,
// both keyed by service/name.
type fakeLegacy struct {
	secrets map[string]string
	public  map[string]string
	// deleteErr, when set, fails every Delete and deletes nothing.
	deleteErr error
}

func (f *fakeLegacy) LookupSecret(ctx context.Context, service, name string) (string, bool, error) {
	value, ok := f.secrets[service+"/"+name]
	return value, ok, nil
}

func (f *fakeLegacy) LookupPublic(ctx context.Context, service, name string) (string, bool, error) {
	value, ok := f.public[service+"/"+name]
	return value, ok, nil
}

func (f *fakeLegacy) Delete(ctx context.Context, service string, names ...string) ([]string, error) {
	if f.deleteErr != nil {
		return nil, f.deleteErr
	}
	var deleted []string
	for _, name := range names {
		if _, ok := f.secrets[service+"/"+name]; ok {
			delete(f.secrets, service+"/"+name)
			deleted = append(deleted, service+"/"+name)
		}
	}
	return deleted, nil
}

// fakeKeys is the Secrets Manager side, keyed by service/name.
type fakeKeys struct {
	values map[string]string
	// raced holds values a concurrent writer stores just before a Create of
	// the same name.
	raced map[string]string
	// pending names secrets scheduled for deletion, which Lookup cannot read.
	pending map[string]bool
}

func (f *fakeKeys) Lookup(ctx context.Context, service, name string) (secretstore.Secret, bool, error) {
	if f.pending[service+"/"+name] {
		return secretstore.Secret{}, false, secretstore.ErrPendingDeletion
	}
	value, ok := f.values[service+"/"+name]
	return secretstore.Secret{Value: value, ARN: "arn:" + service + "/" + name}, ok, nil
}

func (f *fakeKeys) Create(ctx context.Context, service, name, value string) (secretstore.Secret, bool, error) {
	if racer, ok := f.raced[service+"/"+name]; ok {
		f.values[service+"/"+name] = racer
	}
	if existing, ok := f.values[service+"/"+name]; ok {
		return secretstore.Secret{Value: existing, ARN: "arn:" + service + "/" + name}, false, nil
	}
	f.values[service+"/"+name] = value
	return secretstore.Secret{Value: value, ARN: "arn:" + service + "/" + name}, true, nil
}

// testPublicHalves stands in for deriving an address. Like a real one, the
// public half shares nothing with the private value.
var testPublicHalves = map[string]string{
	"k1":                "public-of-k1",
	"k2":                "public-of-k2",
	"very-secret-value": "public-of-the-secret",
}

var testKeySpec = keySpec{
	service:     "svc",
	name:        "key",
	publicName:  "key.address",
	derive:      func(value string) (string, error) { return testPublicHalves[value], nil },
	legacyNames: []string{"key", "key-copy"},
}

// keyMoveOutcome is everything ensureKey can change or report, compared in one
// go.
type keyMoveOutcome struct {
	Failed  bool
	Created bool
	Moved   bool
	Secrets map[string]string
	SSM     map[string]string
}

func TestEnsureKey(t *testing.T) {
	testCases := []struct {
		name       string
		secrets    map[string]string
		ssm        map[string]string
		public     map[string]string
		wantResult keyMoveOutcome
	}{
		{
			name:    "copies a key found only in SSM and leaves the SSM copies for later",
			secrets: map[string]string{},
			ssm:     map[string]string{"svc/key": "k1", "svc/key-copy": "k1-copy"},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Moved:   true,
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{"svc/key": "k1", "svc/key-copy": "k1-copy"},
			},
		},
		{
			name:    "refuses a key whose public record does not match",
			secrets: map[string]string{},
			ssm:     map[string]string{"svc/key": "k1"},
			public:  map[string]string{"svc/key.address": "public-of-other"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{},
				SSM:     map[string]string{"svc/key": "k1"},
			},
		},
		{
			name:    "refuses a key with no public record",
			secrets: map[string]string{},
			ssm:     map[string]string{"svc/key": "k1"},
			public:  map[string]string{},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{},
				SSM:     map[string]string{"svc/key": "k1"},
			},
		},
		{
			name:    "reports a move that stopped before deleting the SSM copy",
			secrets: map[string]string{"svc/key": "k1"},
			ssm:     map[string]string{"svc/key": "k1"},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Moved:   true,
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{"svc/key": "k1"},
			},
		},
		{
			name:    "refuses to delete an SSM copy that differs from the secret",
			secrets: map[string]string{"svc/key": "k1"},
			ssm:     map[string]string{"svc/key": "k2"},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{"svc/key": "k2"},
			},
		},
		{
			name:    "mints a key that exists nowhere",
			secrets: map[string]string{},
			ssm:     map[string]string{},
			public:  map[string]string{},
			wantResult: keyMoveOutcome{
				Created: true,
				Secrets: map[string]string{"svc/key": "minted"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "keeps a key already in Secrets Manager",
			secrets: map[string]string{"svc/key": "k1"},
			ssm:     map[string]string{},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{},
			},
		},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			keys := &fakeKeys{values: tc.secrets}
			legacy := &fakeLegacy{secrets: tc.ssm, public: tc.public}

			_, created, moved, err := ensureKey(context.Background(), keys, legacy, testKeySpec, func() (string, error) {
				return "minted", nil
			})

			got := keyMoveOutcome{Failed: err != nil, Created: created, Moved: moved, Secrets: keys.values, SSM: legacy.secrets}
			if !reflect.DeepEqual(got, tc.wantResult) {
				t.Errorf("ensureKey() outcome = %+v, want %+v (err = %v)", got, tc.wantResult, err)
			}
		})
	}
}

var testRenamedKeySpec = keySpec{
	service:          "svc",
	name:             "key",
	publicName:       "key.address",
	derive:           func(value string) (string, error) { return testPublicHalves[value], nil },
	legacyNames:      []string{"old-key"},
	formerName:       "old-key",
	formerPublicName: "old-key.address",
}

func TestEnsureKeyCopiesARenamedKey(t *testing.T) {
	testCases := []struct {
		name       string
		secrets    map[string]string
		raced      map[string]string
		pending    map[string]bool
		ssm        map[string]string
		public     map[string]string
		wantResult keyMoveOutcome
	}{
		{
			name:    "copies a key found only under its former name and keeps the former secret",
			secrets: map[string]string{"svc/old-key": "k1"},
			public:  map[string]string{"svc/old-key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "refuses a former key whose public record does not match",
			secrets: map[string]string{"svc/old-key": "k1"},
			public:  map[string]string{"svc/old-key.address": "public-of-other"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{"svc/old-key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "refuses a former key with no public record",
			secrets: map[string]string{"svc/old-key": "k1"},
			public:  map[string]string{},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{"svc/old-key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "refuses a copy that a concurrent run created with a different key",
			secrets: map[string]string{"svc/old-key": "k1"},
			raced:   map[string]string{"svc/key": "k2"},
			public:  map[string]string{"svc/old-key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k2"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "keeps a key found under both names when they agree",
			secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k1"},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "refuses a key found under both names when they differ",
			secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k2"},
			public:  map[string]string{"svc/key.address": "public-of-k2"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{"svc/old-key": "k1", "svc/key": "k2"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "keeps the current key while the former secret is pending deletion",
			secrets: map[string]string{"svc/key": "k1"},
			pending: map[string]bool{"svc/old-key": true},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "refuses to mint while the former secret is pending deletion and no current key exists",
			secrets: map[string]string{},
			pending: map[string]bool{"svc/old-key": true},
			public:  map[string]string{"svc/old-key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Failed:  true,
				Secrets: map[string]string{},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "keeps a key found only under its current name",
			secrets: map[string]string{"svc/key": "k1"},
			public:  map[string]string{"svc/key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "mints a key found under neither name",
			secrets: map[string]string{},
			public:  map[string]string{},
			wantResult: keyMoveOutcome{
				Created: true,
				Secrets: map[string]string{"svc/key": "minted"},
				SSM:     map[string]string{},
			},
		},
		{
			name:    "copies a key still in SSM under its former name, checked against the former record",
			secrets: map[string]string{},
			ssm:     map[string]string{"svc/old-key": "k1"},
			public:  map[string]string{"svc/old-key.address": "public-of-k1"},
			wantResult: keyMoveOutcome{
				Moved:   true,
				Secrets: map[string]string{"svc/key": "k1"},
				SSM:     map[string]string{"svc/old-key": "k1"},
			},
		},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			ssm := tc.ssm
			if ssm == nil {
				ssm = map[string]string{}
			}
			keys := &fakeKeys{values: tc.secrets, raced: tc.raced, pending: tc.pending}
			legacy := &fakeLegacy{secrets: ssm, public: tc.public}

			_, created, moved, err := ensureKey(context.Background(), keys, legacy, testRenamedKeySpec, func() (string, error) {
				return "minted", nil
			})

			got := keyMoveOutcome{Failed: err != nil, Created: created, Moved: moved, Secrets: keys.values, SSM: legacy.secrets}
			if !reflect.DeepEqual(got, tc.wantResult) {
				t.Errorf("ensureKey() outcome = %+v, want %+v (err = %v)", got, tc.wantResult, err)
			}
		})
	}
}

func TestEnsureKeyNeverPutsARenamedKeyInAnError(t *testing.T) {
	keys := &fakeKeys{values: map[string]string{"svc/old-key": "very-secret-value", "svc/key": "k2"}}
	legacy := &fakeLegacy{secrets: map[string]string{}, public: map[string]string{}}

	_, _, _, err := ensureKey(context.Background(), keys, legacy, testRenamedKeySpec, func() (string, error) {
		return "minted", nil
	})
	if err == nil {
		t.Fatal("ensureKey() succeeded for two different keys")
	}
	if strings.Contains(err.Error(), "very-secret-value") {
		t.Errorf("ensureKey() error %q contains the key", err)
	}
}

func TestEnsureKeyNeverPutsTheKeyInAnError(t *testing.T) {
	keys := &fakeKeys{values: map[string]string{}}
	legacy := &fakeLegacy{
		secrets: map[string]string{"svc/key": "very-secret-value"},
		public:  map[string]string{"svc/key.address": "public-of-other"},
	}

	_, _, _, err := ensureKey(context.Background(), keys, legacy, testKeySpec, func() (string, error) {
		return "minted", nil
	})
	if err == nil {
		t.Fatal("ensureKey() succeeded for a mismatched key")
	}
	if strings.Contains(err.Error(), "very-secret-value") {
		t.Errorf("ensureKey() error %q contains the key", err)
	}
}

func TestDeleteMovedKeysDeletesEveryLegacyName(t *testing.T) {
	legacy := &fakeLegacy{
		secrets: map[string]string{"svc/key": "k1", "svc/key-copy": "k1-copy", "svc/other": "kept"},
		public:  map[string]string{},
	}

	if err := deleteMovedKeys(context.Background(), legacy, []keySpec{testKeySpec}); err != nil {
		t.Fatalf("deleteMovedKeys() error = %v", err)
	}
	if want := map[string]string{"svc/other": "kept"}; !reflect.DeepEqual(legacy.secrets, want) {
		t.Errorf("SSM after deleteMovedKeys() = %v, want %v", legacy.secrets, want)
	}
}

func TestIdentitySpecDeletesTheMultibaseCopy(t *testing.T) {
	testCases := map[string][]string{
		"sprue":           {"identity"},
		"delegator":       {"identity", "identity-multibase"},
		"signing-service": {"identity", "identity-multibase"},
	}
	for service, want := range testCases {
		t.Run(service, func(t *testing.T) {
			if got := identitySpec(service).legacyNames; !reflect.DeepEqual(got, want) {
				t.Errorf("identitySpec(%q).legacyNames = %v, want %v", service, got, want)
			}
		})
	}
}

func TestIdentitySpecDerivesTheDID(t *testing.T) {
	id, err := keygen.GenerateIdentity()
	if err != nil {
		t.Fatal(err)
	}

	if got, err := identitySpec("sprue").derive(string(id.PrivatePEM)); err != nil || got != id.DID {
		t.Errorf("derive() = (%q, %v), want (%q, nil)", got, err, id.DID)
	}
}

func TestSigningKeySpecCopiesTheFormerPayerKey(t *testing.T) {
	spec := wallets[0].keySpec()
	got := []string{spec.name, spec.formerName, spec.formerPublicName, spec.legacyNames[0]}
	want := []string{"signing-key", "payer-key", "payer-key.address", "payer-key"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("signing key spec names = %v, want %v", got, want)
	}
}

func TestWalletSpecDerivesTheAddress(t *testing.T) {
	for _, spec := range wallets {
		t.Run(spec.service+"/"+spec.name, func(t *testing.T) {
			w, err := keygen.GenerateEVMWallet()
			if err != nil {
				t.Fatal(err)
			}

			if got, err := spec.keySpec().derive(spec.encode(w)); err != nil || got != w.Address {
				t.Errorf("derive() = (%q, %v), want (%q, nil)", got, err, w.Address)
			}
		})
	}
}
