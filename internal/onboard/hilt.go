package onboard

import (
	"context"
	"fmt"
	"net/url"
	"strings"

	hiltclient "github.com/fil-forge/hilt/pkg/client"
	adminprovider "github.com/fil-forge/hilt/pkg/commands/admin/provider"
	adminnodes "github.com/fil-forge/hilt/pkg/commands/admin/provider/nodes"
	"github.com/fil-forge/ucantone/did"
	"github.com/fil-forge/ucantone/ucan"
	"go.uber.org/zap"
)

// HiltClient adapts hilt's admin client.
//
// Reading a provider back is not belt and braces. hilt raises one error,
// ErrProviderExists, for a DID already registered under this region and for one
// registered under a different region, and it ships no command to move a
// provider. So what hilt lists for the DID is the only thing that says which
// region it actually serves, and reading it is how a region rename is caught
// instead of silently accepted.
type HiltClient struct {
	admin *hiltclient.AdminClient
}

// NewHiltClient builds the admin client from hilt's did:web and its key.
func NewHiltClient(endpoint string, issuer ucan.Issuer) (*HiltClient, error) {
	address, err := url.Parse(endpoint)
	if err != nil {
		return nil, fmt.Errorf("parse hilt's endpoint %q: %w", endpoint, err)
	}

	admin, err := hiltclient.NewAdminClient(issuer, *address, zap.NewNop())
	if err != nil {
		return nil, fmt.Errorf("build hilt's admin client: %w", err)
	}
	return &HiltClient{admin: admin}, nil
}

// Provider returns hilt's record for a DID, or nil when it has none.
func (c *HiltClient) Provider(ctx context.Context, providerDID string) (*HiltProvider, error) {
	parsed, err := did.Parse(providerDID)
	if err != nil {
		return nil, fmt.Errorf("parse provider DID %q: %w", providerDID, err)
	}

	// hilt has no read for one provider, so the list is filtered here. It holds
	// one entry per region, so there is nothing to paginate.
	list, err := c.admin.ListProviders(ctx)
	if err != nil {
		return nil, fmt.Errorf("list hilt's providers: %w", err)
	}
	return findProvider(list.Providers, parsed), nil
}

// findProvider picks one DID's entry out of hilt's provider list.
func findProvider(providers []adminprovider.Provider, id did.DID) *HiltProvider {
	for _, p := range providers {
		if p.Provider != id {
			continue
		}
		provider := &HiltProvider{Region: p.Region}
		if p.Policy != nil {
			provider.Policy = p.Policy.String()
		}
		return provider
	}
	return nil
}

// AddProvider registers a DID as the provider for a region, with the storage
// nodes that serve it.
//
// An already-registered DID is tolerated here and checked by the caller, which
// re-reads the row. The error cannot distinguish this region from another one, so
// tolerating it is only safe because nothing trusts it.
func (c *HiltClient) AddProvider(ctx context.Context, providerDID, region string, nodeDIDs []string, paths map[string][]string, level *uint64) error {
	parsed, err := did.Parse(providerDID)
	if err != nil {
		return fmt.Errorf("parse provider DID %q: %w", providerDID, err)
	}
	nodes, err := parseNodeDIDs(nodeDIDs)
	if err != nil {
		return err
	}

	err = c.admin.AddProvider(ctx, parsed, region, nodes, nodePaths(nodes, paths), level)
	if err == nil || isAlreadyRegistered(err) {
		return nil
	}
	return fmt.Errorf("add %s for region %s: %w", providerDID, region, err)
}

// SetProviderNodes replaces the storage nodes a registered provider serves
// with. hilt holds no node list of its own: the set lives in the routing policy
// it manages on sprue, so the caller has to send the whole set every time.
func (c *HiltClient) SetProviderNodes(ctx context.Context, providerDID string, nodeDIDs []string, paths map[string][]string, level *uint64) error {
	parsed, err := did.Parse(providerDID)
	if err != nil {
		return fmt.Errorf("parse provider DID %q: %w", providerDID, err)
	}
	nodes, err := parseNodeDIDs(nodeDIDs)
	if err != nil {
		return err
	}

	if err := c.admin.SetProviderNodes(ctx, parsed, nodes, nodePaths(nodes, paths), level); err != nil {
		return fmt.Errorf("set %s's storage nodes: %w", providerDID, err)
	}
	return nil
}

func parseNodeDIDs(nodeDIDs []string) ([]did.DID, error) {
	nodes := make([]did.DID, 0, len(nodeDIDs))
	for _, n := range nodeDIDs {
		parsed, err := did.Parse(n)
		if err != nil {
			return nil, fmt.Errorf("parse node DID %q: %w", n, err)
		}
		nodes = append(nodes, parsed)
	}
	return nodes, nil
}

// nodePaths renders the paths in node order, nil when there are none.
func nodePaths(nodes []did.DID, paths map[string][]string) []adminnodes.NodePath {
	if paths == nil {
		return nil
	}
	rendered := make([]adminnodes.NodePath, 0, len(paths))
	for _, node := range nodes {
		if path, found := paths[node.String()]; found {
			rendered = append(rendered, adminnodes.NodePath{Node: node, Path: path})
		}
	}
	return rendered
}

func isAlreadyRegistered(err error) bool {
	return strings.Contains(strings.ToLower(err.Error()), "already registered")
}
