// Package fwsswatch reads the state of Forge's FWSS proxy that on-call has to
// know about: who owns it, which release it runs, which implementation the
// ERC-1967 slot names, and whether a migration has been announced.
//
// Only the owner can change any of these, so a change nobody planned means the
// owner key is in someone else's hands. The fwss-watch function logs what this
// package reads, and Grafana's rules compare the lines over time
// (docs/observability.md).
//
// The reads follow FilOzone/filecoin-services v1.7.0, the release
// fwss/upstream.env pins:
//
//	owner()     modules/OwnershipModule.sol
//	VERSION()   modules/FWSSMetadataModule.sol
//	slot 19     lib/FilecoinWarmStorageServiceLayout.sol, NEXT_UPGRADE_SLOT:
//	            the announced target in the low 160 bits and afterEpoch in
//	            the high 96, cleared when the migration runs
//
// The pending plan is read from raw storage, as tools/UPGRADE-CHECKLIST.md
// does, so the result does not depend on any route or view contract.
//
// The four values can miss a migration. announceMigration accepts a one-epoch
// delay, so an owner can announce and migrate inside one five-minute run, and
// migrate clears the plan and leaves the implementation as it was. A migration
// that keeps the VERSION() route then changes nothing Read returns. Events
// reads the proxy's UpgradeAnnounced and DiamondDelegateCall logs
// (modules/FWSSMigrateModule.sol) over the last LookbackBlocks, which catches
// it.
package fwsswatch

import (
	"context"
	"fmt"
	"math/big"
	"strings"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
)

// Only the two view functions read here.
const proxyABI = `[
	{"name":"owner","type":"function","stateMutability":"view",
	 "inputs":[],"outputs":[{"type":"address"}]},
	{"name":"VERSION","type":"function","stateMutability":"view",
	 "inputs":[],"outputs":[{"type":"string"}]}
]`

var (
	// ImplementationSlot is the ERC-1967 implementation slot,
	// keccak256("eip1967.proxy.implementation") - 1.
	ImplementationSlot = common.HexToHash("0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc")
	// PendingPlanSlot is NEXT_UPGRADE_SLOT.
	PendingPlanSlot = common.BigToHash(big.NewInt(19))

	// UpgradeAnnouncedTopic is emitted by announceMigration, with the plan's
	// target and afterEpoch as data.
	UpgradeAnnouncedTopic = crypto.Keccak256Hash([]byte("UpgradeAnnounced((address,uint96))"))
	// DiamondDelegateCallTopic is emitted by migrate, and by the proxy's
	// initializer, with the delegate as the first indexed topic.
	DiamondDelegateCallTopic = crypto.Keccak256Hash([]byte("DiamondDelegateCall(address,bytes)"))

	parsedABI = func() abi.ABI {
		parsed, err := abi.JSON(strings.NewReader(proxyABI))
		if err != nil {
			panic(err)
		}
		return parsed
	}()
)

// Chain is the part of go-ethereum's ethclient.Client that Read uses.
type Chain interface {
	ChainID(ctx context.Context) (*big.Int, error)
	BlockNumber(ctx context.Context) (uint64, error)
	CallContract(ctx context.Context, msg ethereum.CallMsg, block *big.Int) ([]byte, error)
	StorageAt(ctx context.Context, account common.Address, key common.Hash, block *big.Int) ([]byte, error)
	FilterLogs(ctx context.Context, q ethereum.FilterQuery) ([]types.Log, error)
}

// LookbackBlocks is how far back Events reads: twenty minutes of 30-second
// epochs, four runs of the five-minute schedule, so a run or three that fail
// lose nothing. An event appears in up to four runs' output.
const LookbackBlocks = 40

// State is the proxy's state at one block. Addresses are EIP-55 strings and
// numbers are decimal strings, so the log line carries them as Grafana's rules
// read them.
type State struct {
	Proxy          string
	ChainID        string
	Block          uint64
	Owner          string
	Version        string
	Implementation string
	// PendingTarget is the zero address and PendingAfterEpoch "0" when no
	// migration is announced.
	PendingTarget     string
	PendingAfterEpoch string
}

// LogArgs returns the state as slog key-value pairs.
func (s State) LogArgs() []any {
	return []any{
		"proxy", s.Proxy,
		"chain_id", s.ChainID,
		"block", s.Block,
		"owner", s.Owner,
		"version", s.Version,
		"implementation", s.Implementation,
		"pending_target", s.PendingTarget,
		"pending_after_epoch", s.PendingAfterEpoch,
	}
}

// Read reads every value at one block, so a migration that lands between two
// reads cannot pair one release's owner with another's version. It refuses a
// chain other than wantChainID: the same address on another network is
// another contract, or none.
func Read(ctx context.Context, chain Chain, proxy common.Address, wantChainID int64) (State, error) {
	chainID, err := chain.ChainID(ctx)
	if err != nil {
		return State{}, fmt.Errorf("read chain id: %w", err)
	}
	if !chainID.IsInt64() || chainID.Int64() != wantChainID {
		return State{}, fmt.Errorf("RPC serves chain %s, configured for chain %d", chainID, wantChainID)
	}

	head, err := chain.BlockNumber(ctx)
	if err != nil {
		return State{}, fmt.Errorf("read block number: %w", err)
	}
	block := new(big.Int).SetUint64(head)

	var owner common.Address
	if err := call(ctx, chain, proxy, block, "owner", &owner); err != nil {
		return State{}, err
	}
	var version string
	if err := call(ctx, chain, proxy, block, "VERSION", &version); err != nil {
		return State{}, err
	}

	impl, err := storageWord(ctx, chain, proxy, ImplementationSlot, block)
	if err != nil {
		return State{}, fmt.Errorf("read implementation slot: %w", err)
	}
	plan, err := storageWord(ctx, chain, proxy, PendingPlanSlot, block)
	if err != nil {
		return State{}, fmt.Errorf("read pending plan slot: %w", err)
	}

	return State{
		Proxy:             proxy.Hex(),
		ChainID:           chainID.String(),
		Block:             head,
		Owner:             owner.Hex(),
		Version:           version,
		Implementation:    common.BytesToAddress(impl[12:]).Hex(),
		PendingTarget:     common.BytesToAddress(plan[12:]).Hex(),
		PendingAfterEpoch: new(big.Int).SetBytes(plan[:12]).String(),
	}, nil
}

func call(ctx context.Context, chain Chain, proxy common.Address, block *big.Int, method string, out any) error {
	data, err := parsedABI.Pack(method)
	if err != nil {
		return fmt.Errorf("pack %s: %w", method, err)
	}
	raw, err := chain.CallContract(ctx, ethereum.CallMsg{To: &proxy, Data: data}, block)
	if err != nil {
		return fmt.Errorf("call %s(): %w", method, err)
	}
	if err := parsedABI.UnpackIntoInterface(out, method, raw); err != nil {
		return fmt.Errorf("decode %s(): %w", method, err)
	}
	return nil
}

// storageWord returns the slot as 32 bytes. An RPC may trim leading zeros, so
// a shorter answer is left-padded; a longer one is not a storage word.
func storageWord(ctx context.Context, chain Chain, proxy common.Address, slot common.Hash, block *big.Int) ([]byte, error) {
	raw, err := chain.StorageAt(ctx, proxy, slot, block)
	if err != nil {
		return nil, err
	}
	if len(raw) > 32 {
		return nil, fmt.Errorf("got %d bytes, want 32", len(raw))
	}
	return common.LeftPadBytes(raw, 32), nil
}

// Event is one UpgradeAnnounced or DiamondDelegateCall log from the proxy.
type Event struct {
	Name  string
	Block uint64
	Tx    string
	// Target is the announced migration for UpgradeAnnounced and the delegate
	// for DiamondDelegateCall.
	Target string
}

// LogArgs returns the event as slog key-value pairs.
func (e Event) LogArgs(proxy string) []any {
	return []any{"proxy", proxy, "event", e.Name, "block", e.Block, "tx", e.Tx, "target", e.Target}
}

// Events returns the proxy's UpgradeAnnounced and DiamondDelegateCall logs from
// the LookbackBlocks ending at head.
func Events(ctx context.Context, chain Chain, proxy common.Address, head uint64) ([]Event, error) {
	from := uint64(0)
	if head >= LookbackBlocks {
		from = head - LookbackBlocks + 1
	}
	logs, err := chain.FilterLogs(ctx, ethereum.FilterQuery{
		FromBlock: new(big.Int).SetUint64(from),
		ToBlock:   new(big.Int).SetUint64(head),
		Addresses: []common.Address{proxy},
		Topics:    [][]common.Hash{{UpgradeAnnouncedTopic, DiamondDelegateCallTopic}},
	})
	if err != nil {
		return nil, fmt.Errorf("read migration logs: %w", err)
	}
	events := make([]Event, 0, len(logs))
	for _, l := range logs {
		e := Event{Block: l.BlockNumber, Tx: l.TxHash.Hex()}
		switch {
		case len(l.Topics) == 1 && l.Topics[0] == UpgradeAnnouncedTopic && len(l.Data) >= 32:
			e.Name = "UpgradeAnnounced"
			e.Target = common.BytesToAddress(l.Data[12:32]).Hex()
		case len(l.Topics) == 2 && l.Topics[0] == DiamondDelegateCallTopic:
			e.Name = "DiamondDelegateCall"
			e.Target = common.BytesToAddress(l.Topics[1][12:]).Hex()
		default:
			return nil, fmt.Errorf("unexpected log in tx %s: topics %v", l.TxHash.Hex(), l.Topics)
		}
		events = append(events, e)
	}
	return events, nil
}
