package vaultinit

import (
	"context"
	"reflect"
	"sort"
	"strings"
	"testing"
)

// The CIDR bound to the role is the token's only network boundary, because the
// create endpoint has none: a role written without it mints tokens usable from
// anywhere.
func TestEnsureApplianceTokenRoleBindsTheNodeCIDR(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	err := EnsureApplianceTokenRole(context.Background(), client, ApplianceTokenConfig{
		Region:   "us-east-9",
		Machine:  "a",
		NodeCIDR: "203.0.113.7/32",
		Period:   "72h",
	})
	if err != nil {
		t.Fatal(err)
	}

	got := f.tokenRoles["appliance-unseal-us-east-9-a"]
	if want := []any{"203.0.113.7/32"}; !reflect.DeepEqual(got["token_bound_cidrs"], want) {
		t.Errorf("token_bound_cidrs = %v, want %v", got["token_bound_cidrs"], want)
	}
}

func TestEnsureApplianceTokenRoleRefusesAnEmptyCIDR(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	err := EnsureApplianceTokenRole(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
		Period:  "72h",
	})
	if err == nil || !strings.Contains(err.Error(), "anywhere") {
		t.Fatalf("EnsureApplianceTokenRole() error = %v, want a refusal naming the risk", err)
	}
}

// Orphan so revoking an operator's token does not cascade into the node, and
// periodic so it renews forever with no expiry cliff.
func TestEnsureApplianceTokenRoleIsOrphanAndPeriodic(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	err := EnsureApplianceTokenRole(context.Background(), client, ApplianceTokenConfig{
		Region:   "us-east-9",
		Machine:  "a",
		NodeCIDR: "203.0.113.7/32",
		Period:   "72h",
	})
	if err != nil {
		t.Fatal(err)
	}

	role := f.tokenRoles["appliance-unseal-us-east-9-a"]
	got := map[string]any{
		"orphan":                  role["orphan"],
		"token_period":            role["token_period"],
		"token_no_default_policy": role["token_no_default_policy"],
		"allowed_policies":        role["allowed_policies"],
	}
	want := map[string]any{
		"orphan":                  true,
		"token_period":            "72h",
		"token_no_default_policy": true,
		"allowed_policies":        []any{"appliance-unseal-us-east-9"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("role = %v, want %v", got, want)
	}
}

func TestMintApplianceTokenReturnsTheWrappingTokenAndAccessor(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	token, accessor, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:   "us-east-9",
		Machine:  "a",
		NodeCIDR: "203.0.113.7/32",
		Period:   "72h",
	}, "24h")
	if err != nil {
		t.Fatal(err)
	}
	if got := []string{token, accessor}; !reflect.DeepEqual(got, []string{"wrap-1", "acc-1"}) {
		t.Errorf("MintApplianceToken() = %v, want [wrap-1 acc-1]", got)
	}
}

// The role's allowed_policies would fill the policies in when a request names
// none, but that is a fallback the request should not lean on.
func TestMintApplianceTokenNamesTheRegionPolicy(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	if _, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
	}, "24h"); err != nil {
		t.Fatal(err)
	}

	want := []any{"appliance-unseal-us-east-9"}
	if got := f.tokenCreateBody["policies"]; !reflect.DeepEqual(got, want) {
		t.Errorf("policies = %v, want %v", got, want)
	}
}

// The wrap is the whole reason the real token never reaches the operator, so an
// unwrapped response is a failure rather than something to pass along.
func TestMintApplianceTokenRefusesAnUnwrappedResponse(t *testing.T) {
	f := &fakeOpenBao{initialised: true, refuseToWrap: true}
	client := newClient(t, f)

	_, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:   "us-east-9",
		Machine:  "a",
		NodeCIDR: "203.0.113.7/32",
	}, "24h")
	if err == nil || !strings.Contains(err.Error(), "unwrapped") {
		t.Fatalf("MintApplianceToken() error = %v, want a refusal to return it", err)
	}
}

// The create has already succeeded when the response comes back unwrapped, so
// the live token it carries has to go before the error does.
func TestMintApplianceTokenRevokesATokenThatCameBackUnwrapped(t *testing.T) {
	f := &fakeOpenBao{initialised: true, refuseToWrap: true, accessorKnown: true}
	client := newClient(t, f)

	if _, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
	}, "24h"); err == nil {
		t.Fatal("MintApplianceToken() error = nil, want a refusal")
	}

	if want := []string{"acc-1"}; !reflect.DeepEqual(f.revokedAccessors, want) {
		t.Errorf("revoked = %v, want %v", f.revokedAccessors, want)
	}
}

// Wrapping is what keeps the credential out of the channel, and an empty TTL
// asks for it unwrapped. Refusing before the mint means there is no token to
// clean up.
func TestMintApplianceTokenRefusesAnEmptyWrapTTL(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	_, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
	}, "")
	if err == nil || !strings.Contains(err.Error(), "in the clear") {
		t.Fatalf("MintApplianceToken() error = %v, want a refusal naming the risk", err)
	}
}

func TestMintApplianceTokenRefusesAnEmptyWrapTTLBeforeMinting(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	_, _, _ = MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
	}, "")
	if f.tokenCreateBody != nil {
		t.Errorf("token create body = %v, want no create request at all", f.tokenCreateBody)
	}
}

func TestMintApplianceTokenAsksForTheWrapTTL(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	if _, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "a",
	}, "1h"); err != nil {
		t.Fatal(err)
	}
	if f.wrapTTLSeen != "1h" {
		t.Errorf("wrap TTL header = %q, want %q", f.wrapTTLSeen, "1h")
	}
}

func TestTokenLiveReportsAKnownAccessor(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true, accessorKnown: true})

	live, err := TokenLive(context.Background(), client, "acc-1")
	if err != nil {
		t.Fatal(err)
	}
	if !live {
		t.Error("TokenLive() = false, want true")
	}
}

func TestTokenLiveReportsALapsedAccessor(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	live, err := TokenLive(context.Background(), client, "acc-gone")
	if err != nil {
		t.Fatal(err)
	}
	if live {
		t.Error("TokenLive() = true, want false")
	}
}

// A lookup that fails for any other reason says nothing about the token. The
// caller mints when this reports not live, so a denied or timed-out lookup
// answered that way would give a node a second standing credential.
func TestTokenLiveReturnsALookupFailure(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true, lookupFails: true})

	_, err := TokenLive(context.Background(), client, "acc-1")
	if err == nil {
		t.Fatal("TokenLive() error = nil, want the lookup failure")
	}
}

func TestRevokeTokenByAccessorRevokesALiveToken(t *testing.T) {
	f := &fakeOpenBao{initialised: true, accessorKnown: true}
	client := newClient(t, f)

	if err := RevokeTokenByAccessor(context.Background(), client, "acc-1"); err != nil {
		t.Fatal(err)
	}
	if want := []string{"acc-1"}; !reflect.DeepEqual(f.revokedAccessors, want) {
		t.Errorf("revoked = %v, want %v", f.revokedAccessors, want)
	}
}

// Retiring a region normally means a node that has been offline past its period,
// so its token is already gone. Failing on that would make retirement
// impossible to complete on the one path that matters most.
func TestRevokeTokenByAccessorToleratesALapsedToken(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	if err := RevokeTokenByAccessor(context.Background(), client, "acc-gone"); err != nil {
		t.Fatalf("RevokeTokenByAccessor() error = %v, want nil for an accessor already gone", err)
	}
}

func TestWrapDataReturnsTheWrappingToken(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	got, err := WrapData(context.Background(), client, map[string]any{"bucket": "b"}, "24h")
	if err != nil {
		t.Fatal(err)
	}
	if got != "wrap-2" {
		t.Errorf("WrapData() = %q, want %q", got, "wrap-2")
	}
}

// The node unwraps exactly what was sent, so the payload and the TTL that
// bounds the hand-off both have to reach OpenBao unchanged.
func TestWrapDataSendsTheDataWithTheWrapTTL(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	data := map[string]any{"access_key_id": "AKIA1", "bucket": "b"}
	if _, err := WrapData(context.Background(), client, data, "24h"); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"data": f.wrappedData, "ttl": f.wrapTTLSeen}
	want := map[string]any{"data": data, "ttl": "24h"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("wrap request = %v, want %v", got, want)
	}
}

// Without a TTL there is no wrapping, and the data would come back in the
// response it was meant to stay out of.
func TestWrapDataRefusesAnEmptyTTL(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	_, err := WrapData(context.Background(), client, map[string]any{"bucket": "b"}, "")
	if err == nil || !strings.Contains(err.Error(), "in the clear") {
		t.Fatalf("WrapData() error = %v, want a refusal naming the risk", err)
	}
}

func TestWrapDataReturnsARefusedWrap(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true, refuseToWrap: true})

	if _, err := WrapData(context.Background(), client, map[string]any{"bucket": "b"}, "24h"); err == nil {
		t.Fatal("WrapData() error = nil, want OpenBao's refusal")
	}
}

// Each machine of a region mints through a role of its own, so revoking one
// machine's role leaves the others able to mint.
func TestEnsureApplianceTokenRoleNamesTheRoleAfterTheMachine(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	err := EnsureApplianceTokenRole(context.Background(), client, ApplianceTokenConfig{
		Region:   "us-east-9",
		Machine:  "b",
		NodeCIDR: "203.0.113.8/32",
		Period:   "72h",
	})
	if err != nil {
		t.Fatal(err)
	}

	var roles []string
	for name := range f.tokenRoles {
		roles = append(roles, name)
	}
	if want := []string{"appliance-unseal-us-east-9-b"}; !reflect.DeepEqual(roles, want) {
		t.Errorf("roles = %v, want %v", roles, want)
	}
}

func TestMintApplianceTokenMintsThroughTheMachineRole(t *testing.T) {
	f := &fakeOpenBao{initialised: true}
	client := newClient(t, f)

	if _, _, err := MintApplianceToken(context.Background(), client, ApplianceTokenConfig{
		Region:  "us-east-9",
		Machine: "b",
	}, "24h"); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{
		"display_name": f.tokenCreateBody["display_name"],
		"meta":         f.tokenCreateBody["meta"],
	}
	want := map[string]any{
		"display_name": "appliance-unseal-us-east-9-b",
		"meta":         map[string]any{"region": "us-east-9", "machine": "b"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("token create = %v, want %v", got, want)
	}
}

func TestValidateApplianceMachine(t *testing.T) {
	cases := []struct {
		desc    string
		region  string
		machine string
		want    string
	}{
		{desc: "one letter", region: "eu-central-3", machine: "a"},
		{desc: "no machine", region: "eu-central-3", machine: "", want: `machine ""`},
		{desc: "two letters", region: "eu-central-3", machine: "ab", want: `machine "ab"`},
		{desc: "an uppercase letter", region: "eu-central-3", machine: "A", want: `machine "A"`},
		{desc: "a digit", region: "eu-central-3", machine: "1", want: `machine "1"`},
		{desc: "no region", region: "", machine: "a", want: "a region is required"},
		{desc: "a region ending in a hyphen and a letter", region: "foo-a", machine: "b", want: `region "foo-a"`},
	}

	for _, c := range cases {
		t.Run(c.desc, func(t *testing.T) {
			err := ValidateApplianceMachine(c.region, c.machine)
			switch {
			case c.want == "" && err != nil:
				t.Errorf("ValidateApplianceMachine(%q, %q) = %v, want nil", c.region, c.machine, err)
			case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
				t.Errorf("ValidateApplianceMachine(%q, %q) = %v, want an error naming %s", c.region, c.machine, err, c.want)
			}
		})
	}
}

// Only roles named after one machine of the region count. The region's single
// role from before machines had roles of their own, and other regions' roles,
// are left out.
func TestApplianceMachineRolesListsTheRegionsMachines(t *testing.T) {
	f := &fakeOpenBao{initialised: true, tokenRoles: map[string]map[string]any{
		"appliance-unseal-us-east-9":    {},
		"appliance-unseal-us-east-9-a":  {},
		"appliance-unseal-us-east-9-b":  {},
		"appliance-unseal-us-east-9-ab": {},
		"appliance-unseal-us-east-90-a": {},
		"hilt":                          {},
	}}
	client := newClient(t, f)

	got, err := ApplianceMachineRoles(context.Background(), client, "us-east-9")
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(got)
	if want := []string{"a", "b"}; !reflect.DeepEqual(got, want) {
		t.Errorf("ApplianceMachineRoles() = %v, want %v", got, want)
	}
}

func TestApplianceMachineRolesReturnsNothingWithoutRoles(t *testing.T) {
	client := newClient(t, &fakeOpenBao{initialised: true})

	got, err := ApplianceMachineRoles(context.Background(), client, "us-east-9")
	if err != nil || len(got) != 0 {
		t.Errorf("ApplianceMachineRoles() = (%v, %v), want (nothing, nil)", got, err)
	}
}
