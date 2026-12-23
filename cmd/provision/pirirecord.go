package main

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// piriRecords is central's record of which Piri DIDs belong to which region,
// held in SSM under each appliance's own prefix.
//
// It exists because nothing else pairs the two readably. sprue's provider record
// carries no region, and hilt keeps only the DID of the routing policy whose
// candidates are the region's Piri, so a region's set of Piri DIDs is knowable
// only at onboard time, when one request names both. A node whose Piri is
// renamed would otherwise leave a provider row in sprue that no later run can
// attribute to a region. The record is also what hilt is given as the region's
// node set, since setting nodes replaces them.
//
// One parameter per DID rather than a list in one. The set has no fixed size, and
// a parameter written once obeys this package's never-overwrite rule; a list
// would have to be read, merged and rewritten on every onboard.
type piriRecords struct {
	store publicStore
}

// publicStore is the slice of ssmstore this record needs.
type publicStore interface {
	EnsurePublic(ctx context.Context, service, name string, generate func() (string, error)) (string, bool, error)
	ListPublic(ctx context.Context, service, subPrefix string) (map[string]string, error)
	LookupPublic(ctx context.Context, service, name string) (string, bool, error)
}

// piriSubPrefix is where a region's Piri DIDs sit, one parameter each, under the
// appliance's own prefix. A sub-prefix rather than the prefix itself: the
// appliance's prefix also holds its unseal credential's accessor and its stored
// delegation.
const piriSubPrefix = "piri"

// pathSubPrefix is where each Piri's failure domain path sits, named like its
// DID's record and holding the path comma-separated, widest first. Not under
// piriSubPrefix, whose every value is read as a DID.
const pathSubPrefix = "failure-domain"

// levelName is the parameter holding the region's level: the index into each
// path that its stripes are spread across. Recorded once, like a path, so a
// later onboard that names no level keeps sending hilt the one it was given.
const levelName = "spread-level"

// Recorded returns every Piri DID recorded for a region.
func (r *piriRecords) Recorded(ctx context.Context, region string) ([]string, error) {
	values, err := r.store.ListPublic(ctx, applianceService(region), piriSubPrefix)
	if err != nil {
		return nil, err
	}

	dids := make([]string, 0, len(values))
	for _, did := range values {
		dids = append(dids, did)
	}
	// Sorted so the plan an operator approves lists them in the same order twice.
	sort.Strings(dids)
	return dids, nil
}

// Record adds a Piri DID to a region's set.
func (r *piriRecords) Record(ctx context.Context, region, piriDID string) error {
	name, err := piriParameterName(piriDID)
	if err != nil {
		return err
	}
	_, _, err = r.store.EnsurePublic(ctx, applianceService(region), name,
		func() (string, error) { return piriDID, nil })
	return err
}

// Paths returns every failure domain path recorded for a region, keyed by DID.
func (r *piriRecords) Paths(ctx context.Context, region string) (map[string][]string, error) {
	values, err := r.store.ListPublic(ctx, applianceService(region), pathSubPrefix)
	if err != nil {
		return nil, err
	}
	paths := make(map[string][]string, len(values))
	for host, path := range values {
		paths["did:web:"+host] = strings.Split(path, ",")
	}
	return paths, nil
}

// RecordPath records a Piri's failure domain path, and refuses one that
// differs from the path already recorded.
func (r *piriRecords) RecordPath(ctx context.Context, region, piriDID string, path []string) error {
	name, err := piriParameterName(piriDID)
	if err != nil {
		return err
	}
	want := strings.Join(path, ",")
	stored, _, err := r.store.EnsurePublic(ctx, applianceService(region),
		pathSubPrefix+strings.TrimPrefix(name, piriSubPrefix),
		func() (string, error) { return want, nil })
	if err != nil {
		return err
	}
	if stored != want {
		return fmt.Errorf("%s has failure domain path %s recorded, not %s, and a recorded path is never overwritten", piriDID, stored, want)
	}
	return nil
}

// Level returns the region's recorded level, nil when it has none.
func (r *piriRecords) Level(ctx context.Context, region string) (*uint64, error) {
	stored, found, err := r.store.LookupPublic(ctx, applianceService(region), levelName)
	if err != nil || !found {
		return nil, err
	}
	level, err := strconv.ParseUint(stored, 10, 64)
	if err != nil {
		return nil, fmt.Errorf("region %s's recorded level %q: %w", region, stored, err)
	}
	return &level, nil
}

// RecordLevel records the region's level, and refuses one that differs from
// the level already recorded.
func (r *piriRecords) RecordLevel(ctx context.Context, region string, level uint64) error {
	want := strconv.FormatUint(level, 10)
	stored, _, err := r.store.EnsurePublic(ctx, applianceService(region), levelName,
		func() (string, error) { return want, nil })
	if err != nil {
		return err
	}
	if stored != want {
		return fmt.Errorf("region %s has level %s recorded, not %s, and a recorded level is never overwritten", region, stored, want)
	}
	return nil
}

// piriParameterName renders the parameter a DID is recorded under.
//
// SSM parameter names allow letters, digits, dot, underscore, hyphen and slash,
// and a DID has colons, so the host a Piri's did:web names is the parameter name
// and the full DID is the value. A Piri is the did:web of its public URL, which
// is a host on the default port, so a DID of another method, or one with a port
// or a path, is refused rather than mangled into a name. See
// docs/decisions/2026-11-piri-did-web.md.
func piriParameterName(piriDID string) (string, error) {
	host, found := strings.CutPrefix(piriDID, "did:web:")
	if !found || !isHostName(host) {
		return "", fmt.Errorf(
			"a Piri identity has to be the did:web of its host, such as did:web:piri-0.example.com, and %q is not; central records a region's Piri DIDs under names SSM accepts, which a colon or a percent sign is not",
			piriDID)
	}
	return piriSubPrefix + "/" + host, nil
}

// isHostName reports whether s is a lower-case host name: labels of letters,
// digits and hyphens, separated by dots.
func isHostName(s string) bool {
	if s == "" || len(s) > 253 {
		return false
	}
	for _, label := range strings.Split(s, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for i := 0; i < len(label); i++ {
			if c := label[i]; !('a' <= c && c <= 'z' || '0' <= c && c <= '9' || c == '-') {
				return false
			}
		}
	}
	return true
}
