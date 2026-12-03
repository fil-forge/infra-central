package main

import (
	"context"
	"regexp"
)

// Parameter naming for regional appliances.
//
// Each region gets its own parameter prefix, /forge-central/<stage>/appliance/
// <region>/, so retiring one is a prefix to delete rather than a list of names
// to remember. The stage's services keep their own prefixes untouched.

// unsealTokenAccessorKey names the parameter holding the accessor of an unseal
// token. Each machine's sits under its suffix, at <machine>/unseal-token.accessor.
// The one directly under the region belongs to the single token a region held
// before each machine had its own.
//
// The accessor, not the token. An accessor cannot authenticate: it can only be
// used to look a token up or revoke it, which is exactly what this stage needs
// it for and is why it is stored as a plain String. The token itself is never
// stored anywhere in AWS; it is delivered once to the node.
const unsealTokenAccessorKey = "unseal-token.accessor"

// machineAccessorKey names the parameter holding a machine's accessor, relative
// to its region's prefix.
func machineAccessorKey(machine string) string {
	return machine + "/" + unsealTokenAccessorKey
}

// machineAccessorPath matches a machine's accessor key, so a listing of the
// region's prefix can be read back into machines.
var machineAccessorPath = regexp.MustCompile(`^([a-z])/unseal-token\.accessor$`)

// applianceService renders the ssmstore service prefix for a region.
func applianceService(region string) string {
	return "appliance/" + region
}

// applianceTokenStore is the slice of the parameter store that unseal-token
// bookkeeping uses, split out so tests can substitute a map.
type applianceTokenStore interface {
	LookupPublic(ctx context.Context, service, name string) (string, bool, error)
	PutPublic(ctx context.Context, service, name, value string) error
	ListPublicTree(ctx context.Context, service string) (map[string]string, error)
	Delete(ctx context.Context, service string, names ...string) ([]string, error)
}

// recordedMachineAccessors returns the accessor each machine of a region has on
// record, keyed by machine. The single accessor recorded directly under the
// region is not a machine's and is left out.
func recordedMachineAccessors(ctx context.Context, store applianceTokenStore, region string) (map[string]string, error) {
	values, err := store.ListPublicTree(ctx, applianceService(region))
	if err != nil {
		return nil, err
	}
	accessors := map[string]string{}
	for name, value := range values {
		if match := machineAccessorPath.FindStringSubmatch(name); match != nil {
			accessors[match[1]] = value
		}
	}
	return accessors, nil
}
