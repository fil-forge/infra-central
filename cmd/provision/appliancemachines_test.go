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
// changes: per-machine plans and mints, taking over the region's single token
// from before, removing a machine the stage no longer lists, and retiring a
// region that holds both kinds.

const testRegion = "eu-central-3"

// legacyRole is the single role a region minted through before each machine
// had its own.
const legacyRole = "appliance-unseal-" + testRegion

func TestDecideTokenAction(t *testing.T) {
	cases := []struct {
		desc       string
		state      tokenState
		reissue    bool
		wantAction string
		wantLegacy string
	}{
		{desc: "nothing on record", wantAction: tokenActionMint},
		{desc: "nothing on record, reissue asked for", reissue: true, wantAction: tokenActionMint},
		{desc: "the machine's token is live", state: tokenState{machineLive: true}, wantAction: tokenActionSkip},
		{desc: "the machine's token is live, reissue asked for", state: tokenState{machineLive: true}, reissue: true, wantAction: tokenActionReissue},
		{
			desc:       "the region's single token is live",
			state:      tokenState{legacyRecorded: true, legacyLive: true},
			wantAction: "",
		},
		{
			desc:       "the region's single token is live and the machine holds one too",
			state:      tokenState{machineLive: true, legacyRecorded: true, legacyLive: true},
			wantAction: "",
		},
		{
			desc:       "the region's single token is live, reissue asked for",
			state:      tokenState{legacyRecorded: true, legacyLive: true},
			reissue:    true,
			wantAction: tokenActionTakeOver,
			wantLegacy: legacyStepRevoke,
		},
		{
			desc:       "the region's single token is live and the machine holds one too, reissue asked for",
			state:      tokenState{machineLive: true, legacyRecorded: true, legacyLive: true},
			reissue:    true,
			wantAction: tokenActionTakeOver,
			wantLegacy: legacyStepRevoke,
		},
		{
			desc:       "the region's single token has lapsed",
			state:      tokenState{legacyRecorded: true},
			wantAction: tokenActionMint,
			wantLegacy: legacyStepRemove,
		},
		{
			desc:       "the region's single token has lapsed and the machine's token is live",
			state:      tokenState{machineLive: true, legacyRecorded: true},
			wantAction: tokenActionSkip,
			wantLegacy: legacyStepRemove,
		},
		{
			desc:       "the region's single token has lapsed and the machine's token is live, reissue asked for",
			state:      tokenState{machineLive: true, legacyRecorded: true},
			reissue:    true,
			wantAction: tokenActionReissue,
			wantLegacy: legacyStepRemove,
		},
	}

	for _, c := range cases {
		t.Run(c.desc, func(t *testing.T) {
			action, legacy := decideTokenAction(c.state, c.reissue)
			if got, want := []string{action, legacy}, []string{c.wantAction, c.wantLegacy}; !reflect.DeepEqual(got, want) {
				t.Errorf("decideTokenAction(%+v, %v) = %q, want %q", c.state, c.reissue, got, want)
			}
		})
	}
}

// Minting machines around a live single token would leave it behind with no
// machine listed for it, so the plan refuses and names the takeover.
func TestPlanApplianceTokenRefusesAPlainMintWhileTheSingleTokenIsLive(t *testing.T) {
	bao := newFakeBao("acc-legacy")
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")

	_, err := planApplianceToken(context.Background(), newTokenClient(t, bao), store, "staging",
		Request{Region: testRegion, Machine: "b", NodeCIDR: "203.0.113.8/32"})

	want := "make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-unseal-token"
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Errorf("planApplianceToken() = %v, want an error naming %q", err, want)
	}
}

func TestPlanApplianceTokenReportsTheTakeover(t *testing.T) {
	bao := newFakeBao("acc-legacy")
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")

	plan, err := planApplianceToken(context.Background(), newTokenClient(t, bao), store, "staging",
		Request{Region: testRegion, Machine: "a", NodeCIDR: "203.0.113.7/32", Reissue: true})
	if err != nil {
		t.Fatal(err)
	}

	got := []string{plan.Machine, plan.Action, plan.LegacyStep, plan.LegacyAccessor}
	if want := []string{"a", tokenActionTakeOver, legacyStepRevoke, "acc-legacy"}; !reflect.DeepEqual(got, want) {
		t.Errorf("plan = %v, want %v", got, want)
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

func TestMintApplianceTokenTakesOverTheSingleToken(t *testing.T) {
	bao := newFakeBao("acc-legacy")
	bao.roles[legacyRole] = map[string]any{}
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store, "staging",
		Request{Region: testRegion, Machine: "a", NodeCIDR: "203.0.113.7/32", Reissue: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mintApplianceToken(context.Background(), client, store, plan); err != nil {
		t.Fatal(err)
	}

	want := mintOutcome{
		Recorded: map[string]string{"a/unseal-token.accessor": "acc-new-1"},
		Roles:    []string{"appliance-unseal-eu-central-3-a"},
		Revoked:  []string{"acc-legacy"},
	}
	if got := outcome(bao, store); !reflect.DeepEqual(got, want) {
		t.Errorf("after the takeover: %+v, want %+v", got, want)
	}
}

// A takeover whose revocation failed leaves the single token live and on
// record, and the machine holding a token of its own. Running the same reissue
// again replaces both.
func TestMintApplianceTokenFinishesAnInterruptedTakeover(t *testing.T) {
	bao := newFakeBao("acc-legacy", "acc-a-1")
	bao.roles[legacyRole] = map[string]any{}
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")
	store.put("a/unseal-token.accessor", "acc-a-1")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store, "staging",
		Request{Region: testRegion, Machine: "a", NodeCIDR: "203.0.113.7/32", Reissue: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mintApplianceToken(context.Background(), client, store, plan); err != nil {
		t.Fatal(err)
	}

	want := mintOutcome{
		Recorded: map[string]string{"a/unseal-token.accessor": "acc-new-1"},
		Roles:    []string{"appliance-unseal-eu-central-3-a"},
		Revoked:  []string{"acc-a-1", "acc-legacy"},
	}
	if got := outcome(bao, store); !reflect.DeepEqual(got, want) {
		t.Errorf("after the second takeover: %+v, want %+v", got, want)
	}
}

// The single token's accessor goes last, so a failed revocation leaves it on
// record for the next run to find.
func TestMintApplianceTokenKeepsTheSingleTokenOnRecordWhenRevokingItFails(t *testing.T) {
	bao := newFakeBao("acc-legacy")
	bao.failRevoke = "acc-legacy"
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store, "staging",
		Request{Region: testRegion, Machine: "a", NodeCIDR: "203.0.113.7/32", Reissue: true})
	if err != nil {
		t.Fatal(err)
	}
	_, err = mintApplianceToken(context.Background(), client, store, plan)

	got := []any{err != nil && strings.Contains(err.Error(), "acc-legacy"), store.params[unsealTokenAccessorKey]}
	if want := []any{true, "acc-legacy"}; !reflect.DeepEqual(got, want) {
		t.Errorf("(error names the accessor, single accessor on record) = %v, want %v; error: %v", got, want, err)
	}
}

// A lapsed single token has nothing left to revoke, so a plain mint proceeds and
// clears its role and accessor.
func TestMintApplianceTokenRemovesALapsedSingleToken(t *testing.T) {
	bao := newFakeBao()
	bao.roles[legacyRole] = map[string]any{}
	store := newFakeStore()
	store.put(unsealTokenAccessorKey, "acc-legacy")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store, "staging",
		Request{Region: testRegion, Machine: "b", NodeCIDR: "203.0.113.8/32"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mintApplianceToken(context.Background(), client, store, plan); err != nil {
		t.Fatal(err)
	}

	want := mintOutcome{
		Recorded: map[string]string{"b/unseal-token.accessor": "acc-new-1"},
		Roles:    []string{"appliance-unseal-eu-central-3-b"},
	}
	if got := outcome(bao, store); !reflect.DeepEqual(got, want) {
		t.Errorf("after the mint: %+v, want %+v", got, want)
	}
}

func TestMintApplianceTokenReissuesTheMachinesOwnToken(t *testing.T) {
	bao := newFakeBao("acc-b-1")
	store := newFakeStore()
	store.put("b/unseal-token.accessor", "acc-b-1")
	client := newTokenClient(t, bao)

	plan, err := planApplianceToken(context.Background(), client, store, "staging",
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
		plan, err := planApplianceToken(context.Background(), client, store, "prod",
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
// recording it. Neither is listed any more; a is, and the region's single token
// is not a machine at all.
func TestRemoveUnlistedMachinesRevokesWhatTheListLeavesOut(t *testing.T) {
	bao := newFakeBao("acc-a", "acc-b", "acc-legacy")
	for _, role := range []string{legacyRole, legacyRole + "-a", legacyRole + "-b", legacyRole + "-c"} {
		bao.roles[role] = map[string]any{}
	}
	store := newFakeStore()
	store.put("a/unseal-token.accessor", "acc-a")
	store.put("b/unseal-token.accessor", "acc-b")
	store.put(unsealTokenAccessorKey, "acc-legacy")

	removed, err := removeUnlistedMachines(context.Background(), newTokenClient(t, bao), store, testRegion, []string{"a"})
	if err != nil {
		t.Fatal(err)
	}

	got := []any{removed, outcome(bao, store)}
	want := []any{
		[]string{"appliance-unseal-eu-central-3-b", "appliance-unseal-eu-central-3-c"},
		mintOutcome{
			Recorded: map[string]string{"a/unseal-token.accessor": "acc-a", unsealTokenAccessorKey: "acc-legacy"},
			Roles:    []string{legacyRole, legacyRole + "-a"},
			Revoked:  []string{"acc-b"},
		},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("removeUnlistedMachines: %+v, want %+v", got, want)
	}
}

func TestRevokeRegionTokensRevokesEveryMachineAndTheSingleToken(t *testing.T) {
	bao := newFakeBao("acc-a", "acc-b", "acc-legacy")
	for _, role := range []string{legacyRole, legacyRole + "-a", legacyRole + "-b"} {
		bao.roles[role] = map[string]any{}
	}
	store := newFakeStore()
	store.put("a/unseal-token.accessor", "acc-a")
	store.put("b/unseal-token.accessor", "acc-b")
	store.put(unsealTokenAccessorKey, "acc-legacy")

	if err := revokeRegionTokens(context.Background(), newTokenClient(t, bao), store, testRegion); err != nil {
		t.Fatal(err)
	}

	got := []any{bao.roleNames(), sorted(bao.revoked)}
	want := []any{[]string(nil), []string{"acc-a", "acc-b", "acc-legacy"}}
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

// A stage still on one address per region sends no machines, and the vault phase
// then touches no token. An empty object is a stage on machines with no region.
func TestRequestTellsAbsentMachinesFromNone(t *testing.T) {
	cases := []struct {
		input string
		want  bool
	}{
		{input: `{"phase":"vault","appliance_regions":["eu-central-3"]}`, want: false},
		{input: `{"phase":"vault","appliance_machines":{}}`, want: true},
	}

	for _, c := range cases {
		t.Run(c.input, func(t *testing.T) {
			var req Request
			if err := json.Unmarshal([]byte(c.input), &req); err != nil {
				t.Fatal(err)
			}
			if got := req.ApplianceMachines != nil; got != c.want {
				t.Errorf("machines present = %v, want %v", got, c.want)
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
		{desc: "the region's single accessor", params: map[string]string{unsealTokenAccessorKey: "acc-legacy"}, want: true},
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
	live       map[string]bool
	roles      map[string]map[string]any
	revoked    []string
	failRevoke string
	minted     int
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
	case r.Method == "GET" && path == "/v1/transit/keys/"+legacyRole:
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
		writeBaoJSON(w, map[string]any{"data": map[string]any{"policies": []string{legacyRole}}})

	case path == "/v1/auth/token/revoke-accessor":
		accessor := readAccessor(r)
		if accessor == f.failRevoke {
			http.Error(w, `{"errors":["permission denied"]}`, http.StatusForbidden)
			return
		}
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
