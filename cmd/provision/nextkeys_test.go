package main

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/fil-forge/infra-central/internal/keygen"
	"github.com/fil-forge/infra-central/internal/secretstore"
)

// nextFake is both stores the next-key phases use, keyed by service/name:
// secrets for Secrets Manager and params for SSM.
type nextFake struct {
	secrets map[string]string
	params  map[string]string
	// dropWrites makes PutIfChanged report success without storing anything.
	dropWrites bool
}

func (f *nextFake) Name(service, name string) string {
	return "forge-central/test/" + service + "/" + name
}

func (f *nextFake) Path(service, name string) string {
	return "/forge-central/test/" + service + "/" + name
}

func (f *nextFake) Lookup(ctx context.Context, service, name string) (secretstore.Secret, bool, error) {
	value, ok := f.secrets[service+"/"+name]
	return secretstore.Secret{Value: value, ARN: "arn:" + service + "/" + name}, ok, nil
}

func (f *nextFake) Create(ctx context.Context, service, name, value string) (secretstore.Secret, bool, error) {
	if existing, ok := f.secrets[service+"/"+name]; ok {
		return secretstore.Secret{Value: existing}, false, nil
	}
	f.secrets[service+"/"+name] = value
	return secretstore.Secret{Value: value}, true, nil
}

func (f *nextFake) PutIfChanged(ctx context.Context, service, name, value string) (secretstore.Secret, error) {
	if !f.dropWrites {
		f.secrets[service+"/"+name] = value
	}
	return secretstore.Secret{Value: value}, nil
}

func (f *nextFake) DeleteNow(ctx context.Context, service, name string) error {
	delete(f.secrets, service+"/"+name)
	return nil
}

func (f *nextFake) LookupPublic(ctx context.Context, service, name string) (string, bool, error) {
	value, ok := f.params[service+"/"+name]
	return value, ok, nil
}

func (f *nextFake) PutPublic(ctx context.Context, service, name, value string) error {
	f.params[service+"/"+name] = value
	return nil
}

func (f *nextFake) Delete(ctx context.Context, service string, names ...string) ([]string, error) {
	var deleted []string
	for _, name := range names {
		if _, ok := f.params[service+"/"+name]; ok {
			delete(f.params, service+"/"+name)
			deleted = append(deleted, f.Path(service, name))
		}
	}
	return deleted, nil
}

// testWallet is a wallet stored in its consumer's encoding.
type testWallet struct {
	value   string
	address string
}

func newTestWallet(t *testing.T, spec walletSpec) testWallet {
	t.Helper()
	wallet, err := keygen.GenerateEVMWallet()
	if err != nil {
		t.Fatal(err)
	}
	return testWallet{value: spec.encode(wallet), address: wallet.Address}
}

// nextFixture is a seeded stage: both live wallets with their addresses.
type nextFixture struct {
	fake *nextFake
	live map[string]testWallet
	next map[string]testWallet
}

func newNextFixture(t *testing.T) *nextFixture {
	t.Helper()
	fixture := &nextFixture{
		fake: &nextFake{secrets: map[string]string{}, params: map[string]string{}},
		live: map[string]testWallet{},
		next: map[string]testWallet{},
	}
	for _, spec := range wallets {
		live := newTestWallet(t, spec)
		fixture.live[spec.name] = live
		fixture.fake.secrets[spec.service+"/"+spec.name] = live.value
		fixture.fake.params[spec.service+"/"+spec.addressName()] = live.address
	}
	return fixture
}

// addNext stores a replacement for every wallet, as mint-next would.
func (f *nextFixture) addNext(t *testing.T) {
	t.Helper()
	for _, spec := range wallets {
		next := newTestWallet(t, spec)
		f.next[spec.name] = next
		f.fake.secrets[spec.service+"/"+spec.nextName()] = next.value
		f.fake.params[spec.service+"/"+spec.nextAddressName()] = next.address
	}
}

// snapshot copies both stores, to compare a whole state in one assertion.
func (f *nextFixture) snapshot() map[string]map[string]string {
	secrets := map[string]string{}
	for k, v := range f.fake.secrets {
		secrets[k] = v
	}
	params := map[string]string{}
	for k, v := range f.fake.params {
		params[k] = v
	}
	return map[string]map[string]string{"secrets": secrets, "params": params}
}

// promotedState is the stores after promote-next: each live secret and
// address holds what its replacement held, and no -next is left.
func (f *nextFixture) promotedState() map[string]map[string]string {
	secrets := map[string]string{}
	params := map[string]string{}
	for _, spec := range wallets {
		secrets[spec.service+"/"+spec.name] = f.next[spec.name].value
		params[spec.service+"/"+spec.addressName()] = f.next[spec.name].address
	}
	return map[string]map[string]string{"secrets": secrets, "params": params}
}

func TestMintNextDryRunReportsThePlanAndMintsNothing(t *testing.T) {
	fixture := newNextFixture(t)

	resp, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", false)
	if err != nil {
		t.Fatalf("mintNext() error = %v", err)
	}
	want := &Response{Phase: "mint-next", DryRun: true, NextKeysPlan: &NextKeys{Stage: "test", Keys: []NextKey{
		{
			Secret:           "forge-central/test/signing-service/signing-key-next",
			AddressParameter: "/forge-central/test/signing-service/signing-key-next.address",
			CurrentAddress:   fixture.live["signing-key"].address,
		},
		{
			Secret:           "forge-central/test/delegator/transactor-key-next",
			AddressParameter: "/forge-central/test/delegator/transactor-key-next.address",
			CurrentAddress:   fixture.live["transactor-key"].address,
		},
	}}}
	if !reflect.DeepEqual(resp, want) {
		t.Errorf("mintNext() = %+v, want %+v", resp, want)
	}
}

func TestMintNextDryRunLeavesTheStoresUnchanged(t *testing.T) {
	fixture := newNextFixture(t)
	before := fixture.snapshot()

	if _, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", false); err != nil {
		t.Fatalf("mintNext() error = %v", err)
	}
	if got := fixture.snapshot(); !reflect.DeepEqual(got, before) {
		t.Errorf("stores = %v, want unchanged %v", got, before)
	}
}

// Each replacement is stored in the encoding its consumer reads, and its
// published address is the one that value derives.
func TestMintNextStoresEachKeyInItsConsumersEncoding(t *testing.T) {
	for _, spec := range wallets {
		t.Run(spec.name, func(t *testing.T) {
			fixture := newNextFixture(t)

			if _, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", true); err != nil {
				t.Fatalf("mintNext() error = %v", err)
			}
			wallet, err := parseWallet(spec, fixture.fake.secrets[spec.service+"/"+spec.nextName()])
			if err != nil {
				t.Fatalf("the stored %s does not parse in its encoding: %v", spec.nextName(), err)
			}
			if got, want := fixture.fake.params[spec.service+"/"+spec.nextAddressName()], wallet.Address; got != want {
				t.Errorf("%s = %q, want the address the stored key derives, %q", spec.nextAddressName(), got, want)
			}
		})
	}
}

func TestMintNextReportsThePublishedAddresses(t *testing.T) {
	fixture := newNextFixture(t)

	resp, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", true)
	if err != nil {
		t.Fatalf("mintNext() error = %v", err)
	}
	var got, want []string
	for i, spec := range wallets {
		got = append(got, resp.NextKeysResult.Keys[i].NextAddress)
		want = append(want, fixture.fake.params[spec.service+"/"+spec.nextAddressName()])
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("reported addresses = %v, want the published %v", got, want)
	}
}

func TestMintNextLeavesTheLiveKeysAlone(t *testing.T) {
	fixture := newNextFixture(t)
	before := fixture.snapshot()

	if _, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", true); err != nil {
		t.Fatalf("mintNext() error = %v", err)
	}
	got := map[string]string{}
	for _, spec := range wallets {
		got[spec.service+"/"+spec.name] = fixture.fake.secrets[spec.service+"/"+spec.name]
		got[spec.service+"/"+spec.addressName()] = fixture.fake.params[spec.service+"/"+spec.addressName()]
	}
	want := map[string]string{}
	for k, v := range before["secrets"] {
		want[k] = v
	}
	for k, v := range before["params"] {
		want[k] = v
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("live keys and addresses = %v, want unchanged %v", got, want)
	}
}

func TestMintNextRefusesWhenAReplacementExists(t *testing.T) {
	cases := map[string]func(f *nextFake){
		"the signing key's secret exists": func(f *nextFake) {
			f.secrets["signing-service/signing-key-next"] = "anything"
		},
		"the transactor's address exists": func(f *nextFake) {
			f.params["delegator/transactor-key-next.address"] = "0xanything"
		},
	}
	for desc, arrange := range cases {
		t.Run(desc, func(t *testing.T) {
			fixture := newNextFixture(t)
			arrange(fixture.fake)
			before := fixture.snapshot()

			_, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", true)
			if err == nil || !reflect.DeepEqual(fixture.snapshot(), before) {
				t.Errorf("mintNext() error = %v and stores %v, want an error and unchanged %v", err, fixture.snapshot(), before)
			}
		})
	}
}

func TestMintNextResponseCarriesNoKeyMaterial(t *testing.T) {
	fixture := newNextFixture(t)

	resp, err := mintNext(context.Background(), fixture.fake, fixture.fake, "test", true)
	if err != nil {
		t.Fatalf("mintNext() error = %v", err)
	}
	assertNoKeyMaterial(t, resp, fixture.fake.secrets)
}

func TestPromoteNextDryRunReportsThePlan(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)

	resp, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", false)
	if err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	want := &Response{Phase: "promote-next", DryRun: true, NextKeysPlan: &NextKeys{Stage: "test", Keys: []NextKey{
		{
			Secret:           "forge-central/test/signing-service/signing-key-next",
			AddressParameter: "/forge-central/test/signing-service/signing-key-next.address",
			CurrentAddress:   fixture.live["signing-key"].address,
			NextAddress:      fixture.next["signing-key"].address,
			Action:           nextActionPromote,
		},
		{
			Secret:           "forge-central/test/delegator/transactor-key-next",
			AddressParameter: "/forge-central/test/delegator/transactor-key-next.address",
			CurrentAddress:   fixture.live["transactor-key"].address,
			NextAddress:      fixture.next["transactor-key"].address,
			Action:           nextActionPromote,
		},
	}}}
	if !reflect.DeepEqual(resp, want) {
		t.Errorf("promoteNext() = %+v, want %+v", resp, want)
	}
}

func TestPromoteNextDryRunLeavesTheStoresUnchanged(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	before := fixture.snapshot()

	if _, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", false); err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	if got := fixture.snapshot(); !reflect.DeepEqual(got, before) {
		t.Errorf("stores = %v, want unchanged %v", got, before)
	}
}

func TestPromoteNextMovesEachReplacementOntoItsLiveKey(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)

	if _, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true); err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	if got, want := fixture.snapshot(), fixture.promotedState(); !reflect.DeepEqual(got, want) {
		t.Errorf("stores = %v, want %v", got, want)
	}
}

// A run that promoted the signing key and failed before the transactor
// finishes the job when run again.
func TestPromoteNextResumesAfterAPartialRun(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	signingKey := wallets[0]
	fixture.fake.secrets[signingKey.service+"/"+signingKey.name] = fixture.next[signingKey.name].value
	fixture.fake.params[signingKey.service+"/"+signingKey.addressName()] = fixture.next[signingKey.name].address
	delete(fixture.fake.secrets, signingKey.service+"/"+signingKey.nextName())
	delete(fixture.fake.params, signingKey.service+"/"+signingKey.nextAddressName())

	if _, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true); err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	if got, want := fixture.snapshot(), fixture.promotedState(); !reflect.DeepEqual(got, want) {
		t.Errorf("stores = %v, want %v", got, want)
	}
}

// A run that deleted a -next secret and failed before its parameter deletes
// the parameter when run again.
func TestPromoteNextFinishesAnAddressLeftBehind(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	for _, spec := range wallets {
		fixture.fake.secrets[spec.service+"/"+spec.name] = fixture.next[spec.name].value
		delete(fixture.fake.secrets, spec.service+"/"+spec.nextName())
	}

	if _, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true); err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	if got, want := fixture.snapshot(), fixture.promotedState(); !reflect.DeepEqual(got, want) {
		t.Errorf("stores = %v, want %v", got, want)
	}
}

func TestPromoteNextRefusesAndChangesNothing(t *testing.T) {
	cases := map[string]func(f *nextFixture){
		"no -next keys exist": func(f *nextFixture) {
			for _, spec := range wallets {
				delete(f.fake.secrets, spec.service+"/"+spec.nextName())
				delete(f.fake.params, spec.service+"/"+spec.nextAddressName())
			}
		},
		"a replacement derives another address than the published one": func(f *nextFixture) {
			f.fake.params["delegator/transactor-key-next.address"] = f.live["transactor-key"].address
		},
		"a replacement has no published address": func(f *nextFixture) {
			delete(f.fake.params, "delegator/transactor-key-next.address")
		},
		"a live key is missing": func(f *nextFixture) {
			delete(f.fake.secrets, "delegator/transactor-key")
		},
		"an address left behind is not the live key's": func(f *nextFixture) {
			delete(f.fake.secrets, "delegator/transactor-key-next")
		},
		"a replacement does not parse": func(f *nextFixture) {
			f.fake.secrets["delegator/transactor-key-next"] = "0xnot-a-key"
		},
	}
	for desc, arrange := range cases {
		t.Run(desc, func(t *testing.T) {
			fixture := newNextFixture(t)
			fixture.addNext(t)
			arrange(fixture)
			before := fixture.snapshot()

			_, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true)
			if err == nil || !reflect.DeepEqual(fixture.snapshot(), before) {
				t.Errorf("promoteNext() error = %v and stores %v, want an error and unchanged %v", err, fixture.snapshot(), before)
			}
		})
	}
}

// A write that does not land keeps the only other copy of the key.
func TestPromoteNextKeepsTheReplacementWhenTheWriteDoesNotLand(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	fixture.fake.dropWrites = true
	before := fixture.snapshot()

	_, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true)
	if err == nil || !reflect.DeepEqual(fixture.snapshot(), before) {
		t.Errorf("promoteNext() error = %v and stores %v, want an error and unchanged %v", err, fixture.snapshot(), before)
	}
}

func TestPromoteNextResponseCarriesNoKeyMaterial(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	secrets := fixture.snapshot()["secrets"]

	resp, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true)
	if err != nil {
		t.Fatalf("promoteNext() error = %v", err)
	}
	assertNoKeyMaterial(t, resp, secrets)
}

func TestPromoteNextErrorsCarryNoKeyMaterial(t *testing.T) {
	fixture := newNextFixture(t)
	fixture.addNext(t)
	fixture.fake.params["signing-service/signing-key-next.address"] = "0xsomething-else"
	secrets := fixture.snapshot()["secrets"]

	_, err := promoteNext(context.Background(), fixture.fake, fixture.fake, "test", true)
	if err == nil {
		t.Fatal("promoteNext() succeeded, want an address mismatch")
	}
	assertNoKeyMaterial(t, err.Error(), secrets)
}

// assertNoKeyMaterial fails when the JSON of got contains any stored key, in
// either hex form.
func assertNoKeyMaterial(t *testing.T, got any, secrets map[string]string) {
	t.Helper()
	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatal(err)
	}
	for name, value := range secrets {
		if strings.Contains(string(encoded), strings.TrimPrefix(value, "0x")) {
			t.Errorf("%s carries the key stored at %s", encoded, name)
		}
	}
}
