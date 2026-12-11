package fwss

import (
	"bufio"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/santhosh-tekuri/jsonschema/v6"
)

// forgeBuild is one record of forge-builds.json: a Forge build of an upstream
// release that a Forge proxy runs or ran. docs/fwss-upgrade.md, "Running a
// Forge build", describes the fields.
type forgeBuild struct {
	ID     string `json:"id"`
	Status string `json:"status"`
	Base   struct {
		Repo   string `json:"repo"`
		Tag    string `json:"tag"`
		Commit string `json:"commit"`
	} `json:"base"`
	Forge struct {
		Repo   string `json:"repo"`
		Ref    string `json:"ref"`
		Commit string `json:"commit"`
	} `json:"forge"`
	Sources   []string   `json:"sources"`
	Modules   []string   `json:"modules"`
	Instances []instance `json:"instances"`
	Decision  string     `json:"decision"`
}

// instance is a proxy a build applies to. A record that names a chain and no
// proxy covers every Forge proxy on that chain, such as one not yet deployed.
type instance struct {
	Chain uint64 `json:"chain"`
	Proxy string `json:"proxy"`
}

func (b forgeBuild) covers(chain uint64, proxy string) bool {
	for _, in := range b.Instances {
		if in.Chain == chain && (in.Proxy == "" || strings.EqualFold(in.Proxy, proxy)) {
			return true
		}
	}
	return false
}

// ledgerState is the part of a josuke deployment state these checks read.
type ledgerState struct {
	GitCommit string `json:"gitCommit"`
	Facets    map[string]struct {
		Address string `json:"address"`
	} `json:"facets"`
}

// upstreamRepo is the repository every Forge build's base and the upstream pin
// come from. Moving the pin to another repository means changing this line.
const upstreamRepo = "https://github.com/FilOzone/filecoin-services.git"

type ledgerProxy struct {
	Address     string `json:"address"`
	Deployments map[string]struct {
		Current  *ledgerState `json:"current"`
		Proposed *ledgerState `json:"proposed"`
	} `json:"deployments"`
}

// readPin reads upstream.env's KEY=VALUE lines, which the checkout script
// sources as shell. A value in matching quotes loses them, as the shell
// reads it; the file holds no other quoting and no expansion.
func readPin(t *testing.T, path string) map[string]string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	pin := map[string]string{}
	s := bufio.NewScanner(f)
	for s.Scan() {
		line := strings.TrimSpace(s.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			t.Fatalf("%s: %q is not KEY=VALUE", path, line)
		}
		if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value)-1] == value[0] {
			value = value[1 : len(value)-1]
		}
		pin[key] = value
	}
	if err := s.Err(); err != nil {
		t.Fatal(err)
	}
	return pin
}

// checkForgeBuilds reports every way the pin, the ledger and the build records
// disagree:
//   - records with a duplicate id or fork commit, a base other than the
//     upstream repository, or a fork commit equal to its base
//   - a pin that selects a build with no record, a retired one, or one built
//     on another release than the upstream pin
//   - a ledger current or proposed state built from a Forge build whose record
//     is retired, does not list that proxy, names its build by a branch rather
//     than a tag, or lacks a module the record says differs
//   - a proposal that moves a proxy from a build's base onto the build and
//     redeploys other modules than the record's modules
//   - a proposed state built from another commit than the pin selects, which
//     is what josuke deploy records when it runs from the wrong checkout, and
//     would migrate a proxy onto or off a Forge build unannounced
//   - an active record that the pin does not select and no proxy's current or
//     proposed state runs, which should be retired
//   - a record that names a chain alone where the ledger already has a proxy
//     on that chain, which should name the proxy instead
//
// A ledger commit no record names counts as upstream here. Whether upstream
// really has it takes the network, so scripts/fwss-checkout.sh checks that.
func checkForgeBuilds(pin map[string]string, builds []forgeBuild, ledger []ledgerProxy) []error {
	var errs []error
	fail := func(format string, args ...any) { errs = append(errs, fmt.Errorf(format, args...)) }

	ledgerChains := map[uint64]bool{}
	inUse := map[string]bool{}
	for _, proxy := range ledger {
		for key, d := range proxy.Deployments {
			if chain, err := strconv.ParseUint(key, 10, 64); err == nil {
				ledgerChains[chain] = true
			}
			for _, s := range []*ledgerState{d.Current, d.Proposed} {
				if s != nil {
					inUse[s.GitCommit] = true
				}
			}
		}
	}

	byID := map[string]forgeBuild{}
	byCommit := map[string]forgeBuild{}
	for _, b := range builds {
		if _, dup := byID[b.ID]; dup {
			fail("forge-builds.json records %s twice", b.ID)
		}
		byID[b.ID] = b
		if other, dup := byCommit[b.Forge.Commit]; dup {
			fail("forge-builds.json: %s and %s record the same commit %s", other.ID, b.ID, b.Forge.Commit)
		}
		byCommit[b.Forge.Commit] = b
		if b.Base.Repo != pin["FWSS_UPSTREAM_REPO"] {
			fail("%s: base repo %s is not the upstream repository %s", b.ID, b.Base.Repo, pin["FWSS_UPSTREAM_REPO"])
		}
		if b.Forge.Commit == b.Base.Commit {
			fail("%s: the Forge commit is its base, so it is no Forge build", b.ID)
		}
		if _, err := os.Stat("../" + b.Decision); err != nil {
			fail("%s: decision record %s: %v", b.ID, b.Decision, err)
		}
		if b.Status == "active" && b.ID != pin["FWSS_FORGE_BUILD"] && !inUse[b.Forge.Commit] {
			fail("%s is active, but the pin does not select it and no proxy runs or proposes it: retire it", b.ID)
		}
		for _, in := range b.Instances {
			if in.Proxy == "" && ledgerChains[in.Chain] {
				fail("%s lists chain %d alone, but the ledger has a proxy on it: name the proxy", b.ID, in.Chain)
			}
		}
	}

	selected := pin["FWSS_UPSTREAM_COMMIT"]
	if id := pin["FWSS_FORGE_BUILD"]; id != "" {
		b, ok := byID[id]
		switch {
		case !ok:
			fail("upstream.env selects Forge build %s, which forge-builds.json does not record", id)
		case b.Status != "active":
			fail("upstream.env selects Forge build %s, which is %s", id, b.Status)
		case b.Base.Tag != pin["FWSS_UPSTREAM_TAG"] || b.Base.Commit != pin["FWSS_UPSTREAM_COMMIT"]:
			fail("upstream.env selects Forge build %s, built on %s (%s), but pins %s (%s)",
				id, b.Base.Tag, b.Base.Commit, pin["FWSS_UPSTREAM_TAG"], pin["FWSS_UPSTREAM_COMMIT"])
		}
		if ok {
			selected = b.Forge.Commit
		}
	}

	for _, proxy := range ledger {
		for key, d := range proxy.Deployments {
			chain, err := strconv.ParseUint(key, 10, 64)
			if err != nil {
				fail("josuke.json: %s has deployment key %q, not a chain id", proxy.Address, key)
				continue
			}
			for _, s := range []struct {
				name  string
				state *ledgerState
			}{{"current", d.Current}, {"proposed", d.Proposed}} {
				if s.state == nil {
					continue
				}
				where := fmt.Sprintf("josuke.json: %s on chain %d, %s", proxy.Address, chain, s.name)
				if b, ok := byCommit[s.state.GitCommit]; ok {
					if b.Status != "active" {
						fail("%s is Forge build %s, which is %s", where, b.ID, b.Status)
					}
					if !b.covers(chain, proxy.Address) {
						fail("%s is Forge build %s, whose record does not list this proxy", where, b.ID)
					}
					if !strings.HasPrefix(b.Forge.Ref, "refs/tags/") {
						fail("%s is Forge build %s, whose record names it by %s: tag the commit in the fork and name the tag",
							where, b.ID, b.Forge.Ref)
					}
					for _, m := range b.Modules {
						if _, ok := s.state.Facets[m]; !ok {
							fail("%s has no module %s, which Forge build %s says differs", where, m, b.ID)
						}
					}
				}
				if s.name == "proposed" && s.state.GitCommit != selected {
					fail("%s was built from %s, but upstream.env selects %s", where, s.state.GitCommit, selected)
				}
			}
			// Moving from a build's base onto the build, josuke copies every
			// unchanged facet forward with its address, so the facets whose
			// address changes are exactly the modules whose bytecode differs.
			if d.Current != nil && d.Proposed != nil {
				if b, ok := byCommit[d.Proposed.GitCommit]; ok && d.Current.GitCommit == b.Base.Commit {
					var moved []string
					for m, f := range d.Proposed.Facets {
						if old, ok := d.Current.Facets[m]; !ok || !strings.EqualFold(old.Address, f.Address) {
							moved = append(moved, m)
						}
					}
					slices.Sort(moved)
					want := slices.Sorted(slices.Values(b.Modules))
					if !slices.Equal(moved, want) {
						fail("josuke.json: %s on chain %d proposes Forge build %s with new deployments of %v, but its record lists %v",
							proxy.Address, chain, b.ID, moved, want)
					}
				}
			}
		}
	}
	return errs
}

func TestForgeBuildsMatchSchema(t *testing.T) {
	f, err := os.Open("forge-builds.schema.json")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	doc, err := jsonschema.UnmarshalJSON(f)
	if err != nil {
		t.Fatalf("forge-builds.schema.json: %v", err)
	}
	c := jsonschema.NewCompiler()
	if err := c.AddResource("forge-builds.schema.json", doc); err != nil {
		t.Fatal(err)
	}
	schema, err := c.Compile("forge-builds.schema.json")
	if err != nil {
		t.Fatalf("forge-builds.schema.json: %v", err)
	}

	load := func() []any {
		g, err := os.Open("forge-builds.json")
		if err != nil {
			t.Fatal(err)
		}
		defer g.Close()
		v, err := jsonschema.UnmarshalJSON(g)
		if err != nil {
			t.Fatalf("forge-builds.json is not valid JSON: %v", err)
		}
		return v.([]any)
	}
	if err := schema.Validate(load()); err != nil {
		t.Fatalf("fwss/forge-builds.json does not match forge-builds.schema.json:\n%v", err)
	}

	// A schema that compiled to nothing would pass every record, so known-bad
	// edits must fail: a retired record names the day it was retired, and an
	// active one names none.
	for _, edit := range []struct {
		name  string
		apply func(map[string]any)
	}{
		{"retired with no retiredOn", func(r map[string]any) { r["status"] = "retired"; delete(r, "retiredOn") }},
		{"active with a retiredOn", func(r map[string]any) { r["status"] = "active"; r["retiredOn"] = "2027-01-01" }},
		{"no reviewBy", func(r map[string]any) { delete(r, "reviewBy") }},
		{"no modules", func(r map[string]any) { r["modules"] = []any{} }},
		{"an abbreviated fork commit", func(r map[string]any) { r["forge"].(map[string]any)["commit"] = "38f609d" }},
		{"a source that spans two lines", func(r map[string]any) {
			r["sources"] = []any{"service_contracts/src/lib/A.sol\nservice_contracts/src/modules/X.sol"}
		}},
	} {
		records := load()
		if len(records) == 0 {
			t.Fatal("forge-builds.json records no build to edit")
		}
		edit.apply(records[0].(map[string]any))
		if schema.Validate(records) == nil {
			t.Errorf("a record with %s passed the schema", edit.name)
		}
	}
}

// The committed pin, records and ledger agree.
func TestForgeBuildsAgreeWithPinAndLedger(t *testing.T) {
	var builds []forgeBuild
	readJSON(t, "forge-builds.json", &builds)
	var ledger []ledgerProxy
	readJSON(t, "josuke.json", &ledger)
	pin := readPin(t, "upstream.env")
	if pin["FWSS_UPSTREAM_REPO"] != upstreamRepo {
		t.Errorf("upstream.env pins %s; Forge builds and the upstream pin come from %s", pin["FWSS_UPSTREAM_REPO"], upstreamRepo)
	}
	for _, err := range checkForgeBuilds(pin, builds, ledger) {
		t.Error(err)
	}
}

// proposeForgeBuild gives the proxy at address on chain in ledger a proposed
// state on build b, moving the record's modules, as josuke deploy records it.
// It reports false, with the ledger unchanged, when the proxy already runs the
// build: it has accepted it, and there is nothing left to propose. A proxy
// starts from the build's base or from another build in builds, as it does when
// a new record replaces a deployed one; any other commit is an error. A proxy
// the record does not list starts from whatever it runs, an older release
// included, since its proposal exists only to be refused.
func proposeForgeBuild(ledger []ledgerProxy, builds []forgeBuild, b forgeBuild, chain, address string) (bool, error) {
	n, _ := strconv.ParseUint(chain, 10, 64)
	listed := b.covers(n, address)
	for _, p := range ledger {
		d, ok := p.Deployments[chain]
		if !ok || !strings.EqualFold(p.Address, address) {
			continue
		}
		switch {
		case d.Current == nil:
			return false, fmt.Errorf("%s on chain %s has no current state", address, chain)
		case d.Current.GitCommit == b.Forge.Commit:
			return false, nil
		case listed && d.Current.GitCommit != b.Base.Commit && !slices.ContainsFunc(builds, func(o forgeBuild) bool {
			return o.Forge.Commit == d.Current.GitCommit
		}):
			return false, fmt.Errorf("%s on chain %s runs %s, which is neither %s, its base %s nor another recorded build",
				address, chain, d.Current.GitCommit, b.ID, b.Base.Commit)
		}
		proposed := &ledgerState{GitCommit: b.Forge.Commit, Facets: maps.Clone(d.Current.Facets)}
		for n, m := range b.Modules {
			f, ok := proposed.Facets[m]
			if !ok {
				return false, fmt.Errorf("%s on chain %s records no module %s", address, chain, m)
			}
			f.Address = fmt.Sprintf("0x%040x", n+1)
			proposed.Facets[m] = f
		}
		d.Proposed = proposed
		p.Deployments[chain] = d
		return true, nil
	}
	return false, fmt.Errorf("the ledger records no %s on chain %s", address, chain)
}

// checkForgeBuildProposals runs docs/fwss-upgrade.md's "Going on a Forge
// build" step 5 for build b on the ledgers load returns, a fresh one for each
// proposal, and reports what goes wrong. Each proxy the record lists that is
// on b's base proposes b, and the result passes the checks; a proxy that
// already runs b has nothing to propose, and its ledger passes as it stands.
// A proposal of b by a proxy on that chain that the record does not list fails
// the checks with "does not list this proxy".
func checkForgeBuildProposals(pin map[string]string, builds []forgeBuild, b forgeBuild, load func() []ledgerProxy) []error {
	var errs []error
	for _, in := range b.Instances {
		if in.Proxy == "" {
			continue
		}
		chain := strconv.FormatUint(in.Chain, 10)
		ledger := load()
		if _, err := proposeForgeBuild(ledger, builds, b, chain, in.Proxy); err != nil {
			errs = append(errs, err)
			continue
		}
		if failed := checkForgeBuilds(pin, builds, ledger); len(failed) != 0 {
			errs = append(errs, fmt.Errorf("%s on chain %s on %s fails the checks: %v", in.Proxy, chain, b.ID, failed))
		}

		for _, p := range load() {
			if _, ok := p.Deployments[chain]; !ok || b.covers(in.Chain, p.Address) {
				continue
			}
			ledger := load()
			if _, err := proposeForgeBuild(ledger, builds, b, chain, p.Address); err != nil {
				errs = append(errs, err)
				continue
			}
			failed := checkForgeBuilds(pin, builds, ledger)
			if !slices.ContainsFunc(failed, func(err error) bool {
				return strings.Contains(err.Error(), "does not list this proxy")
			}) {
				errs = append(errs, fmt.Errorf("%s on chain %s, outside %s's record, proposes it: want \"does not list this proxy\", got %v",
					p.Address, chain, b.ID, failed))
			}
		}
	}
	return errs
}

// selectedForgeBuild loads the build records and the build upstream.env
// selects, with its ref a tag, as step 4 makes it before any proposal.
func selectedForgeBuild(t *testing.T) (map[string]string, []forgeBuild, forgeBuild) {
	t.Helper()
	pin := readPin(t, "upstream.env")
	var builds []forgeBuild
	readJSON(t, "forge-builds.json", &builds)
	i := slices.IndexFunc(builds, func(b forgeBuild) bool { return b.ID == pin["FWSS_FORGE_BUILD"] })
	if i < 0 {
		t.Skip("upstream.env selects no Forge build")
	}
	builds[i].Forge.Ref = "refs/tags/" + builds[i].ID
	return pin, builds, builds[i]
}

// The transition step 5 makes on the committed ledger passes: a proxy the
// selected build's record lists proposes the build, with only the record's
// modules at new addresses, unless it already runs the build, while every
// other proxy on its chain stays as it is. A proposal for a proxy on that chain
// the record does not list fails.
func TestForgeBuildProposalOnCommittedLedger(t *testing.T) {
	pin, builds, b := selectedForgeBuild(t)
	load := func() []ledgerProxy {
		var ledger []ledgerProxy
		readJSON(t, "josuke.json", &ledger)
		return ledger
	}
	for _, err := range checkForgeBuildProposals(pin, builds, b, load) {
		t.Error(err)
	}
}

// Step 5 passes at every point of a rollout, from the committed ledger with the
// selected build's listed proxies set to the build's base and then some or all
// of them accepting it, and fails for a listed proxy on a commit that is
// neither.
func TestForgeBuildProposalThroughRollout(t *testing.T) {
	pin, builds, b := selectedForgeBuild(t)
	var listed []instance
	for _, in := range b.Instances {
		if in.Proxy != "" {
			listed = append(listed, in)
		}
	}
	if len(listed) < 2 {
		t.Skipf("%s lists %d proxies; a rollout needs two", b.ID, len(listed))
	}
	// state finds the current state of the listed proxy in on ledger.
	state := func(t *testing.T, ledger []ledgerProxy, in instance) *ledgerState {
		t.Helper()
		chain := strconv.FormatUint(in.Chain, 10)
		for _, p := range ledger {
			if d, ok := p.Deployments[chain]; ok && strings.EqualFold(p.Address, in.Proxy) && d.Current != nil {
				return d.Current
			}
		}
		t.Fatalf("the ledger records no current state for %s on chain %s", in.Proxy, chain)
		return nil
	}
	// accept moves the listed proxy in from the base onto the build, as josuke
	// accept does once its migration has run.
	accept := func(t *testing.T, ledger []ledgerProxy, in instance) {
		t.Helper()
		chain := strconv.FormatUint(in.Chain, 10)
		if ok, err := proposeForgeBuild(ledger, builds, b, chain, in.Proxy); err != nil || !ok {
			t.Fatalf("%s on chain %s cannot propose %s: %v", in.Proxy, chain, b.ID, err)
		}
		for _, p := range ledger {
			if d, ok := p.Deployments[chain]; ok && strings.EqualFold(p.Address, in.Proxy) {
				d.Current, d.Proposed = d.Proposed, nil
				p.Deployments[chain] = d
			}
		}
	}

	for _, c := range []struct {
		name    string
		edit    func(t *testing.T, ledger []ledgerProxy)
		wantErr string
	}{
		{"every listed proxy on the base", func(*testing.T, []ledgerProxy) {}, ""},
		{"one proxy accepted and one on the base", func(t *testing.T, ledger []ledgerProxy) {
			accept(t, ledger, listed[0])
		}, ""},
		{"every listed proxy accepted", func(t *testing.T, ledger []ledgerProxy) {
			for _, in := range listed {
				accept(t, ledger, in)
			}
		}, ""},
		{"a listed proxy on a stray commit", func(t *testing.T, ledger []ledgerProxy) {
			state(t, ledger, listed[0]).GitCommit = "5555555555555555555555555555555555555555"
		}, "which is neither"},
	} {
		t.Run(c.name, func(t *testing.T) {
			load := func() []ledgerProxy {
				var ledger []ledgerProxy
				readJSON(t, "josuke.json", &ledger)
				for _, in := range listed {
					state(t, ledger, in).GitCommit = b.Base.Commit
				}
				c.edit(t, ledger)
				return ledger
			}
			errs := checkForgeBuildProposals(pin, builds, b, load)
			if c.wantErr == "" {
				for _, err := range errs {
					t.Error(err)
				}
				return
			}
			if !slices.ContainsFunc(errs, func(err error) bool { return strings.Contains(err.Error(), c.wantErr) }) {
				t.Errorf("want an error containing %q, got %v", c.wantErr, errs)
			}
		})
	}
}

// Step 5 passes when the listed proxies run an earlier recorded build, as they
// do when a new record replaces a deployed one.
func TestForgeBuildProposalFromPreviousBuild(t *testing.T) {
	pin, builds, b := selectedForgeBuild(t)
	prev := b
	prev.ID, prev.Forge.Ref, prev.Forge.Commit = b.ID+"-prev", "refs/tags/"+b.ID+"-prev", "6666666666666666666666666666666666666666"
	builds = append(slices.Clone(builds), prev)
	load := func() []ledgerProxy {
		var ledger []ledgerProxy
		readJSON(t, "josuke.json", &ledger)
		for _, p := range ledger {
			for chain, d := range p.Deployments {
				n, _ := strconv.ParseUint(chain, 10, 64)
				if d.Current != nil && b.covers(n, p.Address) {
					d.Current.GitCommit = prev.Forge.Commit
				}
			}
		}
		return ledger
	}
	for _, err := range checkForgeBuildProposals(pin, builds, b, load) {
		t.Error(err)
	}
}

// Step 5 passes while a proxy the record does not list stays on an older
// release, as the legacy proxy does once the build moves to a newer one.
func TestForgeBuildProposalBesideProxyOnOlderRelease(t *testing.T) {
	pin, builds, b := selectedForgeBuild(t)
	unlisted := 0
	load := func() []ledgerProxy {
		var ledger []ledgerProxy
		readJSON(t, "josuke.json", &ledger)
		unlisted = 0
		for _, p := range ledger {
			for chain, d := range p.Deployments {
				n, _ := strconv.ParseUint(chain, 10, 64)
				if d.Current != nil && !b.covers(n, p.Address) {
					d.Current.GitCommit = "7777777777777777777777777777777777777777"
					unlisted++
				}
			}
		}
		return ledger
	}
	errs := checkForgeBuildProposals(pin, builds, b, load)
	if unlisted == 0 {
		t.Skipf("%s lists every proxy in the ledger", b.ID)
	}
	for _, err := range errs {
		t.Error(err)
	}
}

// Each disagreement checkForgeBuilds names is caught, from a fixture that
// passes: a proxy on chain 1 running Forge build "fb" on release v1, beside a
// retired build "old". Release v1 deploys modules M and O; fb redeploys M and
// reuses O. Cases can add a second proxy on chain 1, as the ledger holds while
// a stage moves to a new proxy: josuke deploy then proposes for both.
func TestForgeBuildChecksCatchEachMistake(t *testing.T) {
	const (
		upstream = "https://github.com/example/upstream.git"
		v1       = "1111111111111111111111111111111111111111"
		fb       = "2222222222222222222222222222222222222222"
		old      = "3333333333333333333333333333333333333333"
		v2       = "4444444444444444444444444444444444444444"
		proxy    = "0x00000000000000000000000000000000000000A1"
		other    = "0x00000000000000000000000000000000000000B2"
		module   = "src/modules/M.sol:M"
		reused   = "src/modules/O.sol:O"
	)
	build := func(id, status, commit string) forgeBuild {
		var b forgeBuild
		b.ID, b.Status, b.Decision = id, status, "docs/decisions/2026-12-fwss-forge-builds.md"
		b.Base.Repo, b.Base.Tag, b.Base.Commit = upstream, "v1", v1
		b.Forge.Repo, b.Forge.Ref, b.Forge.Commit = "https://github.com/example/fork.git", "refs/tags/"+id, commit
		b.Sources, b.Modules = []string{"src/lib/Fees.sol"}, []string{module}
		b.Instances = []instance{{Chain: 1, Proxy: proxy}}
		return b
	}
	type fixture struct {
		pin      map[string]string
		builds   []forgeBuild
		current  string
		proposed string
		// The proposed state's module addresses, when not the ones its
		// commit deploys.
		proposedFacets map[string]string
		key, address   string
		// A second proxy on the same chain, with its own states.
		otherCurrent, otherProposed string
	}
	good := func() fixture {
		return fixture{
			pin: map[string]string{
				"FWSS_UPSTREAM_REPO": upstream, "FWSS_UPSTREAM_TAG": "v1",
				"FWSS_UPSTREAM_COMMIT": v1, "FWSS_FORGE_BUILD": "fb",
			},
			builds:  []forgeBuild{build("fb", "active", fb), build("old", "retired", old)},
			current: fb,
			key:     "1",
			address: proxy,
		}
	}
	// facets gives each commit's module addresses: fb and old redeploy M and
	// reuse the release's O.
	facets := func(commit string) map[string]string {
		if commit == v1 || commit == v2 {
			return map[string]string{module: "0xa" + commit[:3], reused: "0xc1"}
		}
		return map[string]string{module: "0xb" + commit[:3], reused: "0xc1"}
	}
	run := func(f fixture) []error {
		state := func(commit string, addrs map[string]string) *ledgerState {
			if commit == "" {
				return nil
			}
			if addrs == nil {
				addrs = facets(commit)
			}
			s := &ledgerState{GitCommit: commit, Facets: map[string]struct {
				Address string `json:"address"`
			}{}}
			for m, a := range addrs {
				s.Facets[m] = struct {
					Address string `json:"address"`
				}{a}
			}
			return s
		}
		entry := func(address, current, proposed string, proposedFacets map[string]string) ledgerProxy {
			var p ledgerProxy
			if err := json.Unmarshal([]byte(`{"deployments": {"`+f.key+`": {}}}`), &p); err != nil {
				t.Fatal(err)
			}
			p.Address = address
			d := p.Deployments[f.key]
			d.Current, d.Proposed = state(current, nil), state(proposed, proposedFacets)
			p.Deployments[f.key] = d
			return p
		}
		ledger := []ledgerProxy{entry(f.address, f.current, f.proposed, f.proposedFacets)}
		if f.otherCurrent != "" {
			ledger = append(ledger, entry(other, f.otherCurrent, f.otherProposed, nil))
		}
		return checkForgeBuilds(f.pin, f.builds, ledger)
	}

	if errs := run(good()); len(errs) != 0 {
		t.Fatalf("the fixture fails the checks: %v", errs)
	}

	for _, c := range []struct {
		name string
		edit func(*fixture)
		want string
	}{
		{"the pin selects an unrecorded build", func(f *fixture) { f.pin["FWSS_FORGE_BUILD"] = "nope" },
			"does not record"},
		{"the pin selects a retired build", func(f *fixture) { f.pin["FWSS_FORGE_BUILD"] = "old"; f.current = v1 },
			"which is retired"},
		{"the pin moved to a release the build is not built on", func(f *fixture) { f.pin["FWSS_UPSTREAM_COMMIT"] = v2 },
			"built on v1"},
		{"the pin moved to another tag of the build's base commit", func(f *fixture) { f.pin["FWSS_UPSTREAM_TAG"] = "v1.0.1" },
			"built on v1"},
		{"the ledger runs a retired build", func(f *fixture) { f.current = old },
			"Forge build old, which is retired"},
		{"the ledger runs a build on a chain its record does not list", func(f *fixture) {
			f.builds[0].Instances = []instance{{Chain: 2}}
		}, "does not list this proxy"},
		{"the ledger runs a build on another proxy of a chain its record lists", func(f *fixture) {
			f.builds[0].Instances = []instance{{Chain: 1, Proxy: other}}
		}, "does not list this proxy"},
		{"the build's record names a module the ledger lacks", func(f *fixture) {
			f.builds[0].Modules = append(f.builds[0].Modules, "src/modules/N.sol:N")
		}, "has no module src/modules/N.sol:N"},
		{"a proxy runs a build its record names by a branch", func(f *fixture) {
			f.builds[0].Forge.Ref = "refs/heads/fb"
		}, "names it by refs/heads/fb: tag the commit"},
		{"a proposal onto a build redeploys a module its record does not list", func(f *fixture) {
			f.current, f.proposed = v1, fb
			f.proposedFacets = map[string]string{module: "0xbnew", reused: "0xc2"}
		}, "new deployments of [" + module + " " + reused + "], but its record lists [" + module + "]"},
		{"a proposal onto a build reuses a module its record lists", func(f *fixture) {
			f.current, f.proposed = v1, fb
			f.builds[0].Modules = []string{module, reused}
		}, "new deployments of [" + module + "], but its record lists [" + module + " " + reused + "]"},
		{"a proposal from the upstream tag while the pin selects a build", func(f *fixture) { f.proposed = v1 },
			"but upstream.env selects " + fb},
		{"a proposal from a build while the pin selects upstream", func(f *fixture) {
			f.pin["FWSS_FORGE_BUILD"] = ""
			f.proposed = fb
		}, "but upstream.env selects " + v1},
		{"an active build nothing selects or runs", func(f *fixture) {
			f.pin["FWSS_FORGE_BUILD"] = ""
			f.current = v1
		}, "fb is active, but the pin does not select it and no proxy runs or proposes it"},
		{"a second proxy on the chain proposes the build its record does not list", func(f *fixture) {
			f.otherCurrent, f.otherProposed = v1, fb
		}, "josuke.json: " + other + " on chain 1, proposed is Forge build fb, whose record does not list this proxy"},
		{"a record names a chain alone where the ledger has a proxy", func(f *fixture) {
			f.builds[0].Instances = append(f.builds[0].Instances, instance{Chain: 1})
		}, "fb lists chain 1 alone, but the ledger has a proxy on it"},
		{"two records with one id", func(f *fixture) { f.builds[1].ID = "fb" }, "records fb twice"},
		{"two records with one commit", func(f *fixture) { f.builds[1].Forge.Commit = fb }, "record the same commit"},
		{"a fork commit equal to its base", func(f *fixture) { f.builds[1].Forge.Commit = v1 }, "is no Forge build"},
		{"a base outside the upstream repository", func(f *fixture) {
			f.builds[0].Base.Repo = "https://github.com/example/fork.git"
		}, "is not the upstream repository"},
		{"a record with no decision record", func(f *fixture) { f.builds[0].Decision = "docs/decisions/none.md" },
			"decision record docs/decisions/none.md"},
		{"a deployment key that is not a chain id", func(f *fixture) { f.key = "calibration" },
			`deployment key "calibration", not a chain id`},
	} {
		f := good()
		f.builds = append([]forgeBuild(nil), f.builds...)
		c.edit(&f)
		errs := run(f)
		found := false
		for _, err := range errs {
			found = found || strings.Contains(err.Error(), c.want)
		}
		if !found {
			t.Errorf("%s: want an error containing %q, got %v", c.name, c.want, errs)
		}
	}

	// The steps of running a build pass at each point.
	for _, c := range []struct {
		name string
		edit func(*fixture)
	}{
		{"recorded and selected, before any proxy runs it", func(f *fixture) { f.current = v1 }},
		{"going on: the proxy proposes the build from its base", func(f *fixture) { f.current, f.proposed = v1, fb }},
		{"coming off: the pin selects upstream and the proxy proposes it", func(f *fixture) {
			f.pin["FWSS_FORGE_BUILD"] = ""
			f.proposed = v1
		}},
		{"the ledger writes the proxy in other letter case", func(f *fixture) { f.address = strings.ToLower(proxy) }},
		{"a second proxy on the chain stays on the release", func(f *fixture) { f.otherCurrent = v1 }},
		{"a second proxy on the chain goes on the build its record lists", func(f *fixture) {
			f.builds[0].Instances = append(f.builds[0].Instances, instance{Chain: 1, Proxy: other})
			f.otherCurrent, f.otherProposed = v1, fb
		}},
	} {
		f := good()
		f.builds = append([]forgeBuild(nil), f.builds...)
		c.edit(&f)
		if errs := run(f); len(errs) != 0 {
			t.Errorf("%s fails the checks: %v", c.name, errs)
		}
	}
}
