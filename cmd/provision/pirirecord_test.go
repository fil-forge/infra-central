package main

import (
	"context"
	"reflect"
	"strings"
	"testing"
)

// A DID cannot be a parameter name, so the host the did:web names is the name
// and the DID is the value.
func TestPiriParameterName(t *testing.T) {
	got, err := piriParameterName("did:web:piri-0.eu-central-3.staging.example.com")
	if err != nil {
		t.Fatalf("piriParameterName: %v", err)
	}
	if want := "piri/piri-0.eu-central-3.staging.example.com"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

// Anything but the did:web of a host carries characters SSM rejects, so it is
// refused rather than mangled into a name.
func TestPiriParameterNameRefusesWhatSSMCannotHold(t *testing.T) {
	cases := map[string]string{
		"a did:key":             "did:key:z6MkExample",
		"a did:web with a port": "did:web:piri.example%3A8443",
		"a did:web with a path": "did:web:piri.example:nodes:one",
		"an upper-case host":    "did:web:Piri.Example",
		"a bare did:web":        "did:web:",
		"not a DID at all":      "piri.example",
		"an empty argument":     "",
	}

	for desc, did := range cases {
		t.Run(desc, func(t *testing.T) {
			_, err := piriParameterName(did)
			if err == nil || !strings.Contains(err.Error(), "did:web") {
				t.Errorf("err = %v, want one naming the did:web requirement", err)
			}
		})
	}
}

func TestRecordedReturnsEveryPiriTheRegionHolds(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{
		"piri/one.example": "did:web:one.example",
		"piri/two.example": "did:web:two.example",
	}}

	got, err := (&piriRecords{store: store}).Recorded(context.Background(), "us-east-9")
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"did:web:one.example", "did:web:two.example"}; !reflect.DeepEqual(got, want) {
		t.Errorf("Recorded() = %v, want %v", got, want)
	}
}

func TestRecordedReturnsNothingForAnUnrecordedRegion(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{}}

	got, err := (&piriRecords{store: store}).Recorded(context.Background(), "us-east-9")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 0 {
		t.Errorf("Recorded() = %v, want nothing", got)
	}
}

func TestRecordWritesTheDIDUnderItsTail(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{}}

	if err := (&piriRecords{store: store}).Record(context.Background(), "us-east-9", "did:web:one.example"); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"piri/one.example": "did:web:one.example"}
	if !reflect.DeepEqual(store.params, want) {
		t.Errorf("params = %v, want %v", store.params, want)
	}
}

func TestRecordPathWritesThePathBesideTheDID(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{}}
	records := &piriRecords{store: store}

	if err := records.RecordPath(context.Background(), "us-east-9", "did:web:one.example", []string{"us-east-9", "any-site", "one", "pool-0"}); err != nil {
		t.Fatal(err)
	}
	paths, err := records.Paths(context.Background(), "us-east-9")
	if err != nil {
		t.Fatal(err)
	}

	got := map[string]any{"params": store.params, "paths": paths}
	want := map[string]any{
		"params": map[string]string{"failure-domain/one.example": "us-east-9,any-site,one,pool-0"},
		"paths":  map[string][]string{"did:web:one.example": {"us-east-9", "any-site", "one", "pool-0"}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

func TestRecordPathAcceptsTheRecordedPathAgain(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{"failure-domain/one.example": "us-east-9,any-site,one,pool-0"}}

	err := (&piriRecords{store: store}).RecordPath(context.Background(), "us-east-9", "did:web:one.example", []string{"us-east-9", "any-site", "one", "pool-0"})
	if err != nil {
		t.Errorf("RecordPath() = %v, want nil", err)
	}
}

func TestRecordPathRefusesADifferentPath(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{"failure-domain/one.example": "us-east-9,any-site,one,pool-0"}}

	err := (&piriRecords{store: store}).RecordPath(context.Background(), "us-east-9", "did:web:one.example", []string{"us-east-9", "any-site", "one", "pool-1"})
	want := "did:web:one.example has failure domain path us-east-9,any-site,one,pool-0 recorded, not us-east-9,any-site,one,pool-1, and a recorded path is never overwritten"
	if err == nil || err.Error() != want {
		t.Errorf("RecordPath() = %v, want %q", err, want)
	}
	if got := store.params["failure-domain/one.example"]; got != "us-east-9,any-site,one,pool-0" {
		t.Errorf("recorded path = %q, want the original kept", got)
	}
}

func TestRecordLevelWritesTheLevelLevelReads(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{}}
	records := &piriRecords{store: store}

	if err := records.RecordLevel(context.Background(), "us-east-9", 2); err != nil {
		t.Fatal(err)
	}
	level, err := records.Level(context.Background(), "us-east-9")
	if err != nil {
		t.Fatal(err)
	}
	if level == nil || *level != 2 {
		t.Errorf("Level() = %v, want 2", level)
	}
}

func TestLevelIsNilForARegionWithoutOne(t *testing.T) {
	level, err := (&piriRecords{store: &fakePublicStore{params: map[string]string{}}}).Level(context.Background(), "us-east-9")
	if err != nil || level != nil {
		t.Errorf("Level() = %v, %v, want nil, nil", level, err)
	}
}

func TestRecordLevelRefusesADifferentLevel(t *testing.T) {
	store := &fakePublicStore{params: map[string]string{"spread-level": "2"}}

	err := (&piriRecords{store: store}).RecordLevel(context.Background(), "us-east-9", 1)
	want := "region us-east-9 has level 2 recorded, not 1, and a recorded level is never overwritten"
	if err == nil || err.Error() != want {
		t.Errorf("RecordLevel() = %v, want %q", err, want)
	}
}

// fakePublicStore holds parameters by their name within one service, which is
// the only service these tests use.
type fakePublicStore struct {
	params map[string]string
}

func (f *fakePublicStore) EnsurePublic(_ context.Context, _, name string, generate func() (string, error)) (string, bool, error) {
	if existing, found := f.params[name]; found {
		return existing, false, nil
	}
	value, err := generate()
	if err != nil {
		return "", false, err
	}
	f.params[name] = value
	return value, true, nil
}

func (f *fakePublicStore) ListPublic(_ context.Context, _, subPrefix string) (map[string]string, error) {
	values := map[string]string{}
	for name, value := range f.params {
		if strings.HasPrefix(name, subPrefix+"/") {
			values[name[strings.LastIndex(name, "/")+1:]] = value
		}
	}
	return values, nil
}

func (f *fakePublicStore) LookupPublic(_ context.Context, _, name string) (string, bool, error) {
	value, found := f.params[name]
	return value, found, nil
}
