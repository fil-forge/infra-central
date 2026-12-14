// Package fwss holds Forge's FWSS deployment ledger, the upstream release it
// is built from, the Forge builds of a release it may run instead
// (forge-builds.json) and the storage terms registered on each proxy. It has no Go
// code of its own: its tests are how `make check` validates those files,
// offline. The test below checks the ledger against the schema josuke itself
// validates with.
package fwss

import (
	"os"
	"testing"

	"github.com/santhosh-tekuri/jsonschema/v6"
)

func compileSchema(t *testing.T) *jsonschema.Schema {
	t.Helper()
	f, err := os.Open("josuke.schema.json")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	doc, err := jsonschema.UnmarshalJSON(f)
	if err != nil {
		t.Fatalf("josuke.schema.json: %v", err)
	}
	c := jsonschema.NewCompiler()
	if err := c.AddResource("josuke.schema.json", doc); err != nil {
		t.Fatal(err)
	}
	schema, err := c.Compile("josuke.schema.json")
	if err != nil {
		t.Fatalf("josuke.schema.json: %v", err)
	}
	return schema
}

func loadLedger(t *testing.T) any {
	t.Helper()
	f, err := os.Open("josuke.json")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	ledger, err := jsonschema.UnmarshalJSON(f)
	if err != nil {
		t.Fatalf("josuke.json is not valid JSON: %v", err)
	}
	return ledger
}

func TestLedgerMatchesJosukeSchema(t *testing.T) {
	if err := compileSchema(t).Validate(loadLedger(t)); err != nil {
		t.Fatalf("fwss/josuke.json does not match josuke.schema.json:\n%v", err)
	}
}

// A schema that compiled to nothing would pass every ledger, so one known-bad
// edit must fail: josuke rebuilds from full commit hashes only.
func TestSchemaRejectsAnAbbreviatedCommit(t *testing.T) {
	ledger := loadLedger(t)
	for _, proxy := range ledger.([]any) {
		for _, deployment := range proxy.(map[string]any)["deployments"].(map[string]any) {
			deployment.(map[string]any)["current"].(map[string]any)["gitCommit"] = "121d4ce"
		}
	}
	if err := compileSchema(t).Validate(ledger); err == nil {
		t.Fatal("a ledger whose current gitCommit is abbreviated passed the schema")
	}
}
