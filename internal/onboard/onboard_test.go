package onboard

import (
	"context"
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func testRequest() Request {
	return Request{
		Region:            "us-east-9",
		PiriDID:           "did:web:piri-0.example",
		IngotDID:          "did:key:zIngot",
		PiriURL:           "https://piri.dev.forge-sandbox.fil.one",
		PiriProof:         []byte("proof-bytes"),
		Weight:            100,
		ReplicationWeight: 100,
	}
}

func TestReadReportsAFreshAppliance(t *testing.T) {
	deps := newFakes()

	state, err := Read(context.Background(), deps.deps(), testRequest())
	if err != nil {
		t.Fatal(err)
	}
	want := &State{Region: "us-east-9", AllowListed: false, Sprue: nil, HiltRegion: "", HiltPolicy: "", PiriRecorded: false}
	if !reflect.DeepEqual(state, want) {
		t.Errorf("Read() = %+v, want %+v", state, want)
	}
}

func TestPlanFromListsEveryWriteInApplyOrderForAFreshAppliance(t *testing.T) {
	plan := PlanFrom(&State{Region: "us-east-9"}, testRequest())

	want := []string{
		"add did:web:piri-0.example to the delegator's allow list",
		"register did:web:piri-0.example with sprue at https://piri.dev.forge-sandbox.fil.one",
		"set did:web:piri-0.example's weights to 100 and 100",
		"register did:key:zIngot with hilt for region us-east-9",
		"record did:web:piri-0.example as a Piri of region us-east-9",
	}
	if !reflect.DeepEqual(plan.Actions, want) {
		t.Errorf("actions = %v, want %v", plan.Actions, want)
	}
}

func TestPlanFromPlansNothingForARegisteredAppliance(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	plan := PlanFrom(state, req)

	if len(plan.Actions) != 0 || len(plan.Blockers) != 0 {
		t.Errorf("plan = %+v, want no actions and no blockers", plan)
	}
}

// sprue has no read of a provider's proofs, so a registered provider is given
// the delegation in the request on every run that carries one. That is how a
// delegation reissued with new commands reaches sprue.
func TestPlanFromReplacesTheDelegationOfARegisteredProvider(t *testing.T) {
	req := testRequest()
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	plan := PlanFrom(state, req)

	want := []string{"replace did:web:piri-0.example's delegation in sprue with the one in the request"}
	if !reflect.DeepEqual(plan.Actions, want) || len(plan.Blockers) != 0 {
		t.Errorf("plan = %+v, want actions %v and no blockers", plan, want)
	}
}

func TestApplyReplacesTheDelegationOfARegisteredProvider(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	result, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req))
	if err != nil {
		t.Fatal(err)
	}
	if string(fakes.sprue.setProof) != "proof-bytes" {
		t.Errorf("sprue was given proof %q, want the request's", fakes.sprue.setProof)
	}
	if fakes.sprue.registeredDID != "" {
		t.Errorf("registered %s again, want only the delegation replaced", fakes.sprue.registeredDID)
	}
	if !slices.Contains(result.Performed, "replaced did:web:piri-0.example's delegation in sprue") {
		t.Errorf("performed = %v, want the replacement reported", result.Performed)
	}
}

// A fresh provider is registered with the delegation, so it is not also
// replaced.
func TestApplyDoesNotReplaceTheDelegationOfAFreshProvider(t *testing.T) {
	fakes := newFakes()
	req := testRequest()

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(&State{Region: req.Region}, req)); err != nil {
		t.Fatal(err)
	}
	if fakes.sprue.setProof != nil {
		t.Errorf("replaced the delegation of a provider that was just registered with it")
	}
}

// The weights are two integers from the request, so a provider carrying
// different ones is repaired rather than left alone.
func TestPlanFromResetsMismatchedWeights(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil // a registered provider given a delegation also has it replaced
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 1, ReplicationWeight: 1},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	plan := PlanFrom(state, req)

	if len(plan.Actions) != 1 || !strings.Contains(plan.Actions[0], "weights") {
		t.Errorf("actions = %v, want only a weight change", plan.Actions)
	}
}

// This is the failure smelt's tolerance of "already registered" once masked:
// hilt reports the same error for a DID held under a different region, and has
// no command to move one.
func TestPlanFromBlocksAHiltRegionMismatch(t *testing.T) {
	req := testRequest()
	state := &State{
		Region:      req.Region,
		AllowListed: true,
		Sprue:       &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:  "eu-central-3",
	}

	plan := PlanFrom(state, req)

	if len(plan.Blockers) != 1 || !strings.Contains(plan.Blockers[0], "eu-central-3") {
		t.Errorf("blockers = %v, want one naming the region it is registered for", plan.Blockers)
	}
}

// Re-registering at a different endpoint moves where uploads are sent, so it is
// a decision rather than a repair.
func TestPlanFromBlocksASprueEndpointMismatch(t *testing.T) {
	req := testRequest()
	state := &State{
		Region:      req.Region,
		AllowListed: true,
		Sprue:       &Provider{Endpoint: "https://piri.old.example", Weight: 100, ReplicationWeight: 100},
		HiltRegion:  req.Region,
		HiltPolicy:  "did:key:zPolicy",
	}

	plan := PlanFrom(state, req)

	if len(plan.Blockers) != 1 || !strings.Contains(plan.Blockers[0], "piri.old.example") {
		t.Errorf("blockers = %v, want one naming the endpoint on record", plan.Blockers)
	}
}

// A region's second Piri finds hilt already holding the Ingot, so it joins the
// provider's node set instead of re-registering the provider. hilt replaces the
// set rather than adding to it, so the first Piri has to be sent again.
func TestPlanFromAddsASecondPiriToHiltsNodes(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil // a registered provider given a delegation also has it replaced
	req.PiriDID = "did:web:piri-1.example"
	state := &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		HiltPolicy:    "did:key:zPolicy",
		RecordedPiris: []string{"did:web:piri-0.example"},
	}

	plan := PlanFrom(state, req)

	want := []string{
		"add did:web:piri-1.example to did:key:zIngot's storage nodes in hilt",
		"record did:web:piri-1.example as a Piri of region us-east-9",
	}
	if !reflect.DeepEqual(plan.Actions, want) {
		t.Errorf("actions = %v, want %v", plan.Actions, want)
	}
}

func TestApplySendsHiltTheWholeNodeSetForASecondPiri(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriDID = "did:web:piri-1.example"
	state := &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		HiltPolicy:    "did:key:zPolicy",
		RecordedPiris: []string{"did:web:piri-0.example"},
	}

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatal(err)
	}

	if fakes.hilt.added {
		t.Error("Apply() re-registered a provider hilt already holds")
	}
	if want := []string{"did:web:piri-0.example", "did:web:piri-1.example"}; !reflect.DeepEqual(fakes.hilt.nodes, want) {
		t.Errorf("hilt nodes = %v, want %v", fakes.hilt.nodes, want)
	}
	if fakes.piri.added != "us-east-9 did:web:piri-1.example" {
		t.Errorf("piri record = %q, want the second Piri recorded", fakes.piri.added)
	}
}

// A provider registered before hilt took storage nodes has a row with no policy,
// so the region's buckets still use default routing. The recorded Piri set is
// what repairs it.
func TestPlanFromSetsNodesForAProviderWithoutAPolicy(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil // a registered provider given a delegation also has it replaced
	state := &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		RecordedPiris: []string{req.PiriDID},
		PiriRecorded:  true,
	}

	plan := PlanFrom(state, req)

	want := []string{"set did:key:zIngot's storage nodes in hilt to did:web:piri-0.example"}
	if !reflect.DeepEqual(plan.Actions, want) {
		t.Errorf("actions = %v, want %v", plan.Actions, want)
	}
}

func TestApplySetsNodesForAProviderWithoutAPolicy(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriProof = nil // a registered provider given a delegation also has it replaced
	state := &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		RecordedPiris: []string{req.PiriDID},
		PiriRecorded:  true,
	}

	result, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req))
	if err != nil {
		t.Fatal(err)
	}

	if fakes.hilt.added {
		t.Error("Apply() re-registered a provider hilt already holds")
	}
	if want := []string{"did:web:piri-0.example"}; !reflect.DeepEqual(fakes.hilt.nodes, want) {
		t.Errorf("hilt nodes = %v, want %v", fakes.hilt.nodes, want)
	}
	if fakes.piri.added != "" {
		t.Errorf("recorded %q, want the existing record left alone", fakes.piri.added)
	}
	if len(result.Performed) != 2 || !strings.Contains(result.Performed[1], "storage nodes") {
		t.Errorf("performed = %v, want the weights and the node write", result.Performed)
	}
}

// A run that changes nothing about the region's Piri sends hilt nothing either.
func TestApplyLeavesHiltsNodesAloneForARecordedPiri(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	state := &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		HiltPolicy:    "did:key:zPolicy",
		RecordedPiris: []string{req.PiriDID},
		PiriRecorded:  true,
	}

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatal(err)
	}
	if fakes.hilt.nodes != nil {
		t.Errorf("hilt was sent nodes %v, want no call", fakes.hilt.nodes)
	}
}

func TestApplyRefusesAPlanWithBlockers(t *testing.T) {
	fakes := newFakes()
	plan := &Plan{Blockers: []string{"hilt has it in another region"}}

	if _, err := Apply(context.Background(), fakes.deps(), testRequest(), plan); err == nil {
		t.Fatal("Apply() returned no error for a blocked plan")
	}
	if fakes.allowList.added != "" {
		t.Errorf("a blocked plan wrote %q to the allow list", fakes.allowList.added)
	}
}

func TestApplyPerformsEveryWriteForAFreshAppliance(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	plan := PlanFrom(&State{Region: req.Region}, req)

	result, err := Apply(context.Background(), fakes.deps(), req, plan)
	if err != nil {
		t.Fatal(err)
	}

	got := map[string]any{
		"allowListed":  fakes.allowList.added,
		"sprueDID":     fakes.sprue.registeredDID,
		"sprueProof":   string(fakes.sprue.registeredProof),
		"hiltRegion":   fakes.hilt.region,
		"hiltNodes":    fakes.hilt.nodes,
		"weight":       fakes.sprue.weight,
		"piriRecord":   fakes.piri.added,
		"proofReturns": result.HiltIngotS3Proof,
	}
	want := map[string]any{
		"allowListed":  "did:web:piri-0.example",
		"sprueDID":     "did:web:piri-0.example",
		"sprueProof":   "proof-bytes",
		"hiltRegion":   "us-east-9",
		"hiltNodes":    []string{"did:web:piri-0.example"},
		"weight":       100,
		"piriRecord":   "us-east-9 did:web:piri-0.example",
		"proofReturns": "the-proof",
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("Apply() performed %v, want %v", got, want)
	}
}

// hilt answers "already registered" for a DID held under another region as well
// as for this one, so what it holds afterwards is the only real evidence.
func TestApplyFailsWhenHiltDisagreesAfterTheWrite(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.regionAfterAdd = "eu-central-3"
	req := testRequest()
	plan := PlanFrom(&State{Region: req.Region}, req)

	_, err := Apply(context.Background(), fakes.deps(), req, plan)
	if err == nil || !strings.Contains(err.Error(), "eu-central-3") {
		t.Fatalf("Apply() error = %v, want one naming the region hilt actually recorded", err)
	}
}

// Registering with sprue is the one write that needs something only the
// appliance can produce, so a request without it is a blocker the dry run
// reports rather than an error the writes run into.
func TestPlanFromBlocksAFreshApplianceWithoutThePiriProof(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil

	plan := PlanFrom(&State{Region: req.Region}, req)

	if len(plan.Blockers) != 1 || !strings.Contains(plan.Blockers[0], "proof") {
		t.Fatalf("blockers = %v, want one naming the missing proof", plan.Blockers)
	}
}

func TestApplyWritesNothingWithoutThePiriProof(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	req.PiriProof = nil
	plan := PlanFrom(&State{Region: req.Region}, req)

	if _, err := Apply(context.Background(), fakes.deps(), req, plan); err == nil {
		t.Fatal("Apply() error = nil, want one naming the missing proof")
	}
	if fakes.allowList.added != "" {
		t.Errorf("allow-listed %q, want nothing written", fakes.allowList.added)
	}
}

// A second run must not need the proof again, because sprue already holds the
// provider and nothing is re-registered.
func TestApplyNeedsNoProofWhenSprueAlreadyHoldsTheProvider(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	req.PiriProof = nil
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatalf("Apply() error = %v, want nil", err)
	}
}

func TestApplyReturnsTheProofOnEveryRun(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	state := &State{
		Region:       req.Region,
		AllowListed:  true,
		Sprue:        &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:   req.Region,
		HiltPolicy:   "did:key:zPolicy",
		PiriRecorded: true,
	}

	result, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req))
	if err != nil {
		t.Fatal(err)
	}
	if result.HiltIngotS3Proof != "the-proof" {
		t.Errorf("proof = %q, want it returned even when nothing was written", result.HiltIngotS3Proof)
	}
}

// --- fakes ---

type fakes struct {
	allowList *fakeAllowList
	sprue     *fakeSprue
	hilt      *fakeHilt
	piri      *fakePiriRecord
}

func newFakes() *fakes {
	return &fakes{
		allowList: &fakeAllowList{},
		sprue:     &fakeSprue{},
		hilt:      &fakeHilt{},
		piri:      &fakePiriRecord{},
	}
}

func (f *fakes) deps() Deps {
	return Deps{
		AllowList: f.allowList,
		Sprue:     f.sprue,
		Hilt:      f.hilt,
		IssueProof: func(ctx context.Context, region, ingotDID string) (string, error) {
			return "the-proof", nil
		},
		PiriRecord: f.piri,
	}
}

type fakeAllowList struct {
	has   bool
	added string
}

func (a *fakeAllowList) Has(ctx context.Context, did string) (bool, error) { return a.has, nil }

func (a *fakeAllowList) Add(ctx context.Context, did string) error {
	a.added = did
	return nil
}

type fakeSprue struct {
	provider *Provider

	registeredDID   string
	registeredProof []byte
	setProof        []byte
	weight          int
}

func (s *fakeSprue) Provider(ctx context.Context, did string) (*Provider, error) {
	return s.provider, nil
}

func (s *fakeSprue) Register(ctx context.Context, did, endpoint string, proof []byte) error {
	s.registeredDID = did
	s.registeredProof = proof
	return nil
}

func (s *fakeSprue) SetProofs(ctx context.Context, did string, proof []byte) error {
	s.setProof = proof
	return nil
}

func (s *fakeSprue) SetWeight(ctx context.Context, did string, weight, replicationWeight int) error {
	s.weight = weight
	return nil
}

type fakeHilt struct {
	region string
	policy string
	// regionAfterAdd is what the row says once AddProvider has run, which is how
	// a region mismatch is simulated.
	regionAfterAdd string
	added          bool
	// nodes, paths and level are what hilt was last given, by either call.
	nodes []string
	paths map[string][]string
	level *uint64
	// setErr is what SetProviderNodes fails with, when set.
	setErr error
}

type fakePiriRecord struct {
	recorded []string
	added    string

	paths      map[string][]string
	level      *uint64
	addedPath  string
	addedLevel *uint64
}

func (p *fakePiriRecord) Recorded(_ context.Context, _ string) ([]string, error) {
	return p.recorded, nil
}

func (p *fakePiriRecord) Record(_ context.Context, region, piriDID string) error {
	p.added = region + " " + piriDID
	return nil
}

func (p *fakePiriRecord) Paths(_ context.Context, _ string) (map[string][]string, error) {
	return p.paths, nil
}

func (p *fakePiriRecord) RecordPath(_ context.Context, region, piriDID string, path []string) error {
	p.addedPath = region + " " + piriDID + " " + strings.Join(path, ",")
	return nil
}

func (p *fakePiriRecord) Level(_ context.Context, _ string) (*uint64, error) {
	return p.level, nil
}

func (p *fakePiriRecord) RecordLevel(_ context.Context, _ string, level uint64) error {
	p.addedLevel = &level
	return nil
}

func (h *fakeHilt) Provider(ctx context.Context, did string) (*HiltProvider, error) {
	if h.added && h.regionAfterAdd != "" {
		return &HiltProvider{Region: h.regionAfterAdd}, nil
	}
	if h.region == "" {
		return nil, nil
	}
	return &HiltProvider{Region: h.region, Policy: h.policy}, nil
}

func (h *fakeHilt) AddProvider(ctx context.Context, did, region string, nodes []string, paths map[string][]string, level *uint64) error {
	h.added = true
	h.region = region
	h.nodes = nodes
	h.paths = paths
	h.level = level
	return nil
}

func (h *fakeHilt) SetProviderNodes(ctx context.Context, did string, nodes []string, paths map[string][]string, level *uint64) error {
	if h.setErr != nil {
		return h.setErr
	}
	h.nodes = nodes
	h.paths = paths
	h.level = level
	return nil
}

// A region that still has a Piri recorded under another DID method would hand
// it to hilt beside the new one, so onboarding stops until it is cleared.
func TestPlanFromBlocksARegionWithANonWebPiriRecorded(t *testing.T) {
	req := testRequest()
	state := &State{
		Region:        req.Region,
		RecordedPiris: []string{"did:key:zOldPiri", "did:web:piri-9.example"},
	}

	plan := PlanFrom(state, req)

	if len(plan.Blockers) != 1 || !strings.Contains(plan.Blockers[0], "did:key:zOldPiri") {
		t.Fatalf("blockers = %v, want one naming the did:key record", plan.Blockers)
	}
	if strings.Contains(plan.Blockers[0], "piri-9.example") {
		t.Errorf("the did:web record is named as a blocker: %v", plan.Blockers)
	}
}

// --- failure domains ---

func levelOf(level uint64) *uint64 { return &level }

// onboardedPiri is the state of a region whose one Piri, the request's, is
// already onboarded.
func onboardedPiri(req Request) *State {
	return &State{
		Region:        req.Region,
		AllowListed:   true,
		Sprue:         &Provider{Endpoint: req.PiriURL, Weight: 100, ReplicationWeight: 100},
		HiltRegion:    req.Region,
		HiltPolicy:    "did:key:zPolicy",
		RecordedPiris: []string{req.PiriDID},
		PiriRecorded:  true,
	}
}

// This is how a Piri onboarded before paths existed is backfilled: a region
// without a level sends hilt nothing, so only the record is written.
func TestApplyRecordsThePathOfAnOnboardedPiri(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriProof = nil
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-0"}
	plan := PlanFrom(onboardedPiri(req), req)

	if _, err := Apply(context.Background(), fakes.deps(), req, plan); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"actions": plan.Actions, "recorded": fakes.piri.addedPath, "hiltNodes": fakes.hilt.nodes}
	want := map[string]any{
		"actions":   []string{"record did:web:piri-0.example's failure domain path as us-east-9,any-site,piri-0,pool-0"},
		"recorded":  "us-east-9 did:web:piri-0.example us-east-9,any-site,piri-0,pool-0",
		"hiltNodes": []string(nil),
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// Giving the recorded path and level again records nothing new but sends them
// to hilt once more, which is how a run that failed at hilt is repaired.
func TestPlanFromPlansOnlyAHiltWriteForTheSamePathAndLevelAgain(t *testing.T) {
	req := testRequest()
	req.PiriProof = nil
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-0"}
	req.Level = levelOf(2)
	state := onboardedPiri(req)
	state.RecordedPaths = map[string][]string{req.PiriDID: {"us-east-9", "any-site", "piri-0", "pool-0"}}
	state.RecordedLevel = levelOf(2)

	plan := PlanFrom(state, req)

	want := []string{"set did:key:zIngot's failure domains in hilt, spreading stripes at level 2 across did:web:piri-0.example at us-east-9,any-site,piri-0,pool-0"}
	if !reflect.DeepEqual(plan.Actions, want) || len(plan.Blockers) != 0 {
		t.Errorf("actions = %v, blockers = %v, want actions %v and no blockers", plan.Actions, plan.Blockers, want)
	}
}

// The level is recorded before hilt is told, so a run that fails at hilt
// cannot leave hilt holding a level central does not know about.
func TestApplyRecordsTheLevelEvenWhenHiltFails(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	fakes.hilt.setErr = errors.New("any hilt failure")
	req := testRequest()
	req.PiriProof = nil
	req.Level = levelOf(2)
	state := onboardedPiri(req)
	state.RecordedPaths = map[string][]string{req.PiriDID: {"us-east-9", "any-site", "piri-0", "pool-0"}}

	_, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req))

	if !errors.Is(err, fakes.hilt.setErr) || !reflect.DeepEqual(fakes.piri.addedLevel, levelOf(2)) {
		t.Errorf("err = %v, recorded level = %v, want the hilt failure and level 2", err, fakes.piri.addedLevel)
	}
}

// A rerun with the recorded level sends it to hilt again, for a run whose
// hilt write failed after the level was recorded.
func TestApplySendsHiltTheRecordedLevelWhenItIsGivenAgain(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriProof = nil
	req.Level = levelOf(2)
	state := onboardedPiri(req)
	state.RecordedPaths = map[string][]string{req.PiriDID: {"us-east-9", "any-site", "piri-0", "pool-0"}}
	state.RecordedLevel = levelOf(2)

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"nodes": fakes.hilt.nodes, "level": fakes.hilt.level, "recordedLevel": fakes.piri.addedLevel}
	want := map[string]any{"nodes": []string{"did:web:piri-0.example"}, "level": levelOf(2), "recordedLevel": (*uint64)(nil)}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

func TestPlanFromBlocksADifferentPathForARecordedPiri(t *testing.T) {
	req := testRequest()
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-1"}
	state := onboardedPiri(req)
	state.RecordedPaths = map[string][]string{req.PiriDID: {"us-east-9", "any-site", "piri-0", "pool-0"}}

	plan := PlanFrom(state, req)

	want := []string{"did:web:piri-0.example has failure domain path us-east-9,any-site,piri-0,pool-0 recorded, not us-east-9,any-site,piri-0,pool-1; a recorded path is never overwritten, so delete its parameter deliberately first"}
	if !reflect.DeepEqual(plan.Blockers, want) {
		t.Errorf("blockers = %v, want %v", plan.Blockers, want)
	}
}

func TestPlanFromBlocksADifferentLevelForARegion(t *testing.T) {
	req := testRequest()
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-0"}
	req.Level = levelOf(1)
	state := onboardedPiri(req)
	state.RecordedLevel = levelOf(2)

	plan := PlanFrom(state, req)

	want := []string{"region us-east-9 has level 2 recorded, not 1; a recorded level is never overwritten, so delete its parameter deliberately first"}
	if !reflect.DeepEqual(plan.Blockers, want) {
		t.Errorf("blockers = %v, want %v", plan.Blockers, want)
	}
}

// hilt refuses a level some node's path does not reach, so the plan names
// every Piri that would make it refuse.
func TestPlanFromBlocksALevelSomeRecordedPiriHasNoPathFor(t *testing.T) {
	req := testRequest()
	req.PiriDID = "did:web:piri-2.example"
	req.PiriPath = []string{"us-east-9", "any-site", "piri-2", "pool-0"}
	req.Level = levelOf(2)
	state := onboardedPiri(testRequest())
	state.PiriRecorded = false
	state.RecordedPiris = []string{"did:web:piri-0.example", "did:web:piri-1.example"}
	state.RecordedPaths = map[string][]string{
		"did:web:piri-1.example": {"us-east-9", "any-site"}, // ends before the level's entry
	}

	plan := PlanFrom(state, req)

	want := []string{"region us-east-9 spreads stripes at level 2, and did:web:piri-0.example, did:web:piri-1.example have no failure domain path with an entry there; onboard each again with its PIRI_PATH first"}
	if !reflect.DeepEqual(plan.Blockers, want) {
		t.Errorf("blockers = %v, want %v", plan.Blockers, want)
	}
}

func TestApplySendsHiltEveryPathAndTheLevelWhenRegisteringAProvider(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-0"}
	req.Level = levelOf(2)

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(&State{Region: req.Region}, req)); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"added": fakes.hilt.added, "paths": fakes.hilt.paths, "level": fakes.hilt.level, "recordedLevel": fakes.piri.addedLevel}
	want := map[string]any{
		"added":         true,
		"paths":         map[string][]string{"did:web:piri-0.example": {"us-east-9", "any-site", "piri-0", "pool-0"}},
		"level":         levelOf(2),
		"recordedLevel": levelOf(2),
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// The level is recorded, so a later onboard that names none still sends it,
// with every recorded path beside the new Piri's.
func TestApplySendsHiltEveryRecordedPathAndTheRecordedLevelWhenSettingNodes(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriDID = "did:web:piri-1.example"
	req.PiriPath = []string{"us-east-9", "any-site", "piri-1", "pool-0"}
	state := onboardedPiri(testRequest())
	state.PiriRecorded = false
	state.RecordedPaths = map[string][]string{"did:web:piri-0.example": {"us-east-9", "any-site", "piri-0", "pool-0"}}
	state.RecordedLevel = levelOf(2)

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"added": fakes.hilt.added, "nodes": fakes.hilt.nodes, "paths": fakes.hilt.paths, "level": fakes.hilt.level}
	want := map[string]any{
		"added": false,
		"nodes": []string{"did:web:piri-0.example", "did:web:piri-1.example"},
		"paths": map[string][]string{
			"did:web:piri-0.example": {"us-east-9", "any-site", "piri-0", "pool-0"},
			"did:web:piri-1.example": {"us-east-9", "any-site", "piri-1", "pool-0"},
		},
		"level": levelOf(2),
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// The last of a region's backfilled Piri turns the level on: hilt's node set
// is unchanged but is sent again with the paths and the level.
func TestApplySetsTheLevelOnceEveryPiriHasAPath(t *testing.T) {
	fakes := newFakes()
	fakes.hilt.region = "us-east-9"
	req := testRequest()
	req.PiriProof = nil
	req.Level = levelOf(2)
	state := onboardedPiri(req)
	state.RecordedPaths = map[string][]string{req.PiriDID: {"us-east-9", "any-site", "piri-0", "pool-0"}}

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(state, req)); err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"nodes": fakes.hilt.nodes, "paths": fakes.hilt.paths, "level": fakes.hilt.level, "recordedLevel": fakes.piri.addedLevel}
	want := map[string]any{
		"nodes":         []string{"did:web:piri-0.example"},
		"paths":         map[string][]string{"did:web:piri-0.example": {"us-east-9", "any-site", "piri-0", "pool-0"}},
		"level":         levelOf(2),
		"recordedLevel": levelOf(2),
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// A region with no level stores no stripes, so hilt is sent no paths even
// when the request carries one.
func TestApplySendsHiltNoPathsOrLevelWithoutALevel(t *testing.T) {
	fakes := newFakes()
	req := testRequest()
	req.PiriPath = []string{"us-east-9", "any-site", "piri-0", "pool-0"}

	if _, err := Apply(context.Background(), fakes.deps(), req, PlanFrom(&State{Region: req.Region}, req)); err != nil {
		t.Fatal(err)
	}

	if fakes.hilt.paths != nil || fakes.hilt.level != nil {
		t.Errorf("hilt was sent paths %v and level %v, want nil and nil", fakes.hilt.paths, fakes.hilt.level)
	}
}
