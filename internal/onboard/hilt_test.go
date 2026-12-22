package onboard

import (
	"reflect"
	"testing"

	adminprovider "github.com/fil-forge/hilt/pkg/commands/admin/provider"
	adminnodes "github.com/fil-forge/hilt/pkg/commands/admin/provider/nodes"
	"github.com/fil-forge/ucantone/did"
)

func TestFindProviderPicksTheEntryForTheDID(t *testing.T) {
	ingot := did.MustParse("did:web:s3.us-east-9.example")
	other := did.MustParse("did:web:s3.eu-central-3.example")
	policy := did.MustParse("did:key:z6MkjFRxLLGdBqQSLkZbVnuwUFiomK8eGBkPtim9ETvP7vec")
	list := []adminprovider.Provider{
		{Provider: other, Region: "eu-central-3"},
		{Provider: ingot, Region: "us-east-9", Policy: &policy},
	}

	got := findProvider(list, ingot)
	if got == nil || got.Region != "us-east-9" || got.Policy != policy.String() {
		t.Fatalf("findProvider() = %+v, want us-east-9 with policy %s", got, policy)
	}

	// A provider hilt holds without a policy reports an empty one.
	got = findProvider(list, other)
	if got == nil || got.Region != "eu-central-3" || got.Policy != "" {
		t.Fatalf("findProvider() = %+v, want eu-central-3 with no policy", got)
	}

	if got := findProvider(list, did.MustParse("did:web:s3.ap-south-7.example")); got != nil {
		t.Fatalf("findProvider() = %+v for an unregistered DID, want nil", got)
	}
}

func TestNodePathsRendersEachPathInNodeOrder(t *testing.T) {
	one := did.MustParse("did:web:one.example")
	two := did.MustParse("did:web:two.example")

	got := nodePaths([]did.DID{two, one}, map[string][]string{
		"did:web:one.example": {"us-east-9", "any-site", "one", "pool-0"},
		"did:web:two.example": {"us-east-9", "any-site", "two", "pool-0"},
	})

	want := []adminnodes.NodePath{
		{Node: two, Path: []string{"us-east-9", "any-site", "two", "pool-0"}},
		{Node: one, Path: []string{"us-east-9", "any-site", "one", "pool-0"}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("nodePaths() = %v, want %v", got, want)
	}
}

func TestNodePathsSendsNoneWithoutPaths(t *testing.T) {
	if got := nodePaths([]did.DID{did.MustParse("did:web:one.example")}, nil); got != nil {
		t.Errorf("nodePaths() = %v, want nil", got)
	}
}
