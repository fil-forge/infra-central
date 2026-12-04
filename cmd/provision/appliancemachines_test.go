package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// These tests cover what each machine of a node holding its own unseal token
// changes: per-machine plans and mints, removing a machine the stage no longer
// lists, and retiring a region with several machines.

const testRegion = "eu-central-3"

// regionKey names the region's transit key and policy, which every machine's
// role name starts with.
const regionKey = "appliance-unseal-" + testRegion

func TestDecideTokenAction(t *testing.T) {
	cases := []struct {
		desc        string
		machineLive bool
		reissue     bool
		want        string
	}{
		{desc: "nothing on record", want: tokenActionMint},
		{desc: "nothing on record, reissue asked for", reissue: true, want: tokenActionMint},
		{desc: "the machine's token is live", machineLive: true, want: tokenActionSkip},
		{desc: "the machine's token is live, reissue asked for", machineLive: true, reissue: true, want: tokenActionReissue},
	}

	for _, c := range cases {
		t.Run(c.desc, func(t *testing.T) {
			if got := decideTokenAction(c.machineLive, c.reissue); got != c.want {
				t.Errorf("decideTokenAction(%v, %v) = %q, want %q", c.machineLive, c.reissue, got, c.want)
			}
		})
	}
}

// mintOutcome is what a mint leaves behind, compared in one assertion.
type mintOutcome struct {
	Recorded map[string]string
	Roles    []string
	Revoked  []string
}

func outcome(bao *fakeBao, store *fakeStore) mintOutcome {
	return mintOutcome{Recorded: store.params, Roles: bao.roleNames(), Revoked: bao.revoked}
}

func TestMintApplianceTokenReissuesTheMachinesOwnToken(t *testing.T) {
	bao := newFakeBao("acc-b-1")
	store := newFakeStore()
	store.put("b/unseal-token.accessor", "acc-b-1")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store,
		Request{Region: testRegion, Machine: "b", NodeCIDR: "203.0.113.8/32", Reissue: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mintApplianceToken(context.Background(), client, store, plan); err != nil {
		t.Fatal(err)
	}

	want := mintOutcome{
		Recorded: map[string]string{"b/unseal-token.accessor": "acc-new-1"},
		Roles:    []string{"appliance-unseal-eu-central-3-b"},
		Revoked:  []string{"acc-b-1"},
	}
	if got := outcome(bao, store); !reflect.DeepEqual(got, want) {
		t.Errorf("after the reissue: %+v, want %+v", got, want)
	}
}

// Two machines behind one address each get their own role and token, so one
// can be revoked without cutting the other off.
func TestMintApplianceTokenGivesMachinesSharingAnAddressTheirOwnRoles(t *testing.T) {
	bao := newFakeBao()
	store := newFakeStore()
	client := newTokenClient(t, bao)

	for _, machine := range []string{"a", "b"} {
		plan, err := planApplianceToken(context.Background(), client, store,
			Request{Region: testRegion, Machine: machine, NodeCIDR: "203.0.113.7/32"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := mintApplianceToken(context.Background(), client, store, plan); err != nil {
			t.Fatal(err)
		}
	}

	got := map[string]any{}
	for name, role := range bao.roles {
		got[name] = role["token_bound_cidrs"]
	}
	want := map[string]any{
		"appliance-unseal-eu-central-3-a": []any{"203.0.113.7/32"},
		"appliance-unseal-eu-central-3-b": []any{"203.0.113.7/32"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("bound CIDRs by role = %v, want %v", got, want)
	}
}

// Machine b has a token, machine c only a role from a mint that died before
// recording it. Neither is listed any more; a is.
func TestRemoveUnlistedMachinesRevokesWhatTheListLeavesOut(t *testing.T) {
	bao := newFakeBao("acc-a", "acc-b")
	for _, role := range []string{regionKey + "-a", regionKey + "-b", regionKey + "-c"} {
		bao.roles[role] = map[string]any{}
	}
	store := newFakeStore()
	store.put("a/unseal-token.accessor", "acc-a")
	store.put("b/unseal-token.accessor", "acc-b")

	removed, err := removeUnlistedMachines(context.Background(), newTokenClient(t, bao), store, testRegion, []string{"a"})
	if err != nil {
		t.Fatal(err)
	}

	got := []any{removed, outcome(bao, store)}
	want := []any{
		[]string{"appliance-unseal-eu-central-3-b", "appliance-unseal-eu-central-3-c"},
		mintOutcome{
			Recorded: map[string]string{"a/unseal-token.accessor": "acc-a"},
			Roles:    []string{regionKey + "-a"},
			Revoked:  []string{"acc-b"},
		},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("removeUnlistedMachines: %+v, want %+v", got, want)
	}
}

func TestRevokeRegionTokensRevokesEveryMachine(t *testing.T) {
	bao := newFakeBao("acc-a", "acc-b")
	for _, role := range []string{regionKey + "-a", regionKey + "-b"} {
		bao.roles[role] = map[string]any{}
	}
	store := newFakeStore()
	store.put("a/unseal-token.accessor", "acc-a")
	store.put("b/unseal-token.accessor", "acc-b")

	if err := revokeRegionTokens(context.Background(), newTokenClient(t, bao), store, testRegion); err != nil {
		t.Fatal(err)
	}

	got := []any{bao.roleNames(), sorted(bao.revoked)}
	want := []any{[]string(nil), []string{"acc-a", "acc-b"}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("(roles left, revoked) = %v, want %v", got, want)
	}
}

func TestValidateApplianceMachines(t *testing.T) {
	cases := []struct {
		desc     string
		active   []string
		machines map[string][]string
		want     string
	}{
		{desc: "every live region listed", active: []string{"eu-central-3"}, machines: map[string][]string{"eu-central-3": {"a", "b"}}},
		{desc: "no live regions and no machines", machines: map[string][]string{}},
		{desc: "no machines sent for a live region", active: []string{"eu-central-3"}, machines: nil, want: "no machine for live region eu-central-3"},
		{desc: "a live region missing", active: []string{"eu-central-3"}, machines: map[string][]string{}, want: "no machine for live region eu-central-3"},
		{desc: "a live region with no machines", active: []string{"eu-central-3"}, machines: map[string][]string{"eu-central-3": {}}, want: "no machine for live region eu-central-3"},
		{desc: "a region that is not live", active: []string{"eu-central-3"}, machines: map[string][]string{"eu-central-3": {"a"}, "us-east-2": {"a"}}, want: "region us-east-2, which appliance_regions does not"},
		{desc: "an invalid machine", active: []string{"eu-central-3"}, machines: map[string][]string{"eu-central-3": {"ab"}}, want: `machine "ab"`},
		{desc: "a machine twice", active: []string{"eu-central-3"}, machines: map[string][]string{"eu-central-3": {"a", "a"}}, want: "machine a of region eu-central-3 twice"},
	}

	for _, c := range cases {
		t.Run(c.desc, func(t *testing.T) {
			err := validateApplianceMachines(c.active, c.machines)
			switch {
			case c.want == "" && err != nil:
				t.Errorf("validateApplianceMachines() = %v, want nil", err)
			case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
				t.Errorf("validateApplianceMachines() = %v, want an error naming %q", err, c.want)
			}
		})
	}
}

func TestRegionHasTokenOnRecord(t *testing.T) {
	cases := []struct {
		desc   string
		params map[string]string
		want   bool
	}{
		{desc: "a machine's accessor", params: map[string]string{"a/unseal-token.accessor": "acc-a"}, want: true},
		{desc: "only a proof", params: map[string]string{"hilt-ingot-s3-proof": "proof"}, want: false},
	}

	for _, c := range cases {
		t.Run(c.desc, func(t *testing.T) {
			store := &fakeStore{params: c.params}
			got, err := regionHasTokenOnRecord(context.Background(), store, testRegion)
			if err != nil || got != c.want {
				t.Errorf("regionHasTokenOnRecord() = (%v, %v), want (%v, nil)", got, err, c.want)
			}
		})
	}
}

// fakeStore holds one region's parameters, keyed by name relative to the
// region's prefix.
type fakeStore struct {
	params map[string]string
}

func newFakeStore() *fakeStore { return &fakeStore{params: map[string]string{}} }

func (f *fakeStore) put(name, value string) { f.params[name] = value }

func (f *fakeStore) checkService(service string) {
	if service != applianceService(testRegion) {
		panic("unexpected service " + service)
	}
}

func (f *fakeStore) LookupPublic(_ context.Context, service, name string) (string, bool, error) {
	f.checkService(service)
	value, found := f.params[name]
	return value, found, nil
}

func (f *fakeStore) PutPublic(_ context.Context, service, name, value string) error {
	f.checkService(service)
	f.params[name] = value
	return nil
}

func (f *fakeStore) ListPublicTree(_ context.Context, service string) (map[string]string, error) {
	f.checkService(service)
	values := map[string]string{}
	for name, value := range f.params {
		values[name] = value
	}
	return values, nil
}

func (f *fakeStore) Delete(_ context.Context, service string, names ...string) ([]string, error) {
	f.checkService(service)
	var deleted []string
	for _, name := range names {
		if _, found := f.params[name]; found {
			delete(f.params, name)
			deleted = append(deleted, name)
		}
	}
	return deleted, nil
}

// fakeBao answers the OpenBao endpoints a mint and a machine removal reach:
// the region's transit key, token roles, wrapped token creation, and accessor
// lookups and revocations.
type fakeBao struct {
	live    map[string]bool
	roles   map[string]map[string]any
	revoked []string
	minted  int
}

func newFakeBao(liveAccessors ...string) *fakeBao {
	f := &fakeBao{live: map[string]bool{}, roles: map[string]map[string]any{}}
	for _, accessor := range liveAccessors {
		f.live[accessor] = true
	}
	return f
}

func (f *fakeBao) roleNames() []string {
	var names []string
	for name := range f.roles {
		names = append(names, name)
	}
	return sorted(names)
}

func (f *fakeBao) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	const rolesPath = "/v1/auth/token/roles"
	path := r.URL.Path
	isList := r.Method == "LIST" || (r.Method == "GET" && r.URL.Query().Get("list") == "true")

	switch {
	case r.Method == "GET" && path == "/v1/transit/keys/"+regionKey:
		writeBaoJSON(w, map[string]any{"data": map[string]any{"latest_version": 1, "min_decryption_version": 1}})

	case isList && path == rolesPath:
		names := f.roleNames()
		if len(names) == 0 {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		writeBaoJSON(w, map[string]any{"data": map[string]any{"keys": names}})

	case (r.Method == "PUT" || r.Method == "POST") && strings.HasPrefix(path, rolesPath+"/"):
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.roles[strings.TrimPrefix(path, rolesPath+"/")] = body
		w.WriteHeader(http.StatusNoContent)

	case r.Method == "DELETE" && strings.HasPrefix(path, rolesPath+"/"):
		delete(f.roles, strings.TrimPrefix(path, rolesPath+"/"))
		w.WriteHeader(http.StatusNoContent)

	case strings.HasPrefix(path, "/v1/auth/token/create/"):
		if _, found := f.roles[strings.TrimPrefix(path, "/v1/auth/token/create/")]; !found {
			http.Error(w, `{"errors":["unknown role"]}`, http.StatusBadRequest)
			return
		}
		if r.Header.Get("X-Vault-Wrap-TTL") == "" {
			http.Error(w, `{"errors":["this fake only mints wrapped"]}`, http.StatusBadRequest)
			return
		}
		f.minted++
		accessor := fmt.Sprintf("acc-new-%d", f.minted)
		f.live[accessor] = true
		writeBaoJSON(w, map[string]any{"wrap_info": map[string]any{
			"token": "wrap-" + accessor, "wrapped_accessor": accessor, "ttl": 86400,
		}})

	case path == "/v1/auth/token/lookup-accessor":
		if !f.live[readAccessor(r)] {
			http.Error(w, `{"errors":["invalid accessor"]}`, http.StatusBadRequest)
			return
		}
		writeBaoJSON(w, map[string]any{"data": map[string]any{"policies": []string{regionKey}}})

	case path == "/v1/auth/token/revoke-accessor":
		accessor := readAccessor(r)
		if !f.live[accessor] {
			http.Error(w, `{"errors":["invalid accessor"]}`, http.StatusBadRequest)
			return
		}
		delete(f.live, accessor)
		f.revoked = append(f.revoked, accessor)
		w.WriteHeader(http.StatusNoContent)

	default:
		http.Error(w, "unexpected "+r.Method+" "+path, http.StatusNotFound)
	}
}

func readAccessor(r *http.Request) string {
	var body struct {
		Accessor string `json:"accessor"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	return body.Accessor
}

func writeBaoJSON(w http.ResponseWriter, body map[string]any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(body)
}

func sorted(values []string) []string {
	if values == nil {
		return nil
	}
	return slices.Sorted(slices.Values(values))
}
