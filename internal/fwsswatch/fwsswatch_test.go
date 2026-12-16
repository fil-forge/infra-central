package fwsswatch

import (
	"bytes"
	"context"
	"fmt"
	"math/big"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
)

// fakeChain answers like an RPC serving one proxy at one head. It records the
// blocks it was asked about, so a test can see every read used the same one.
type fakeChain struct {
	chainID int64
	head    uint64
	owner   common.Address
	version string
	storage map[common.Hash][]byte
	logs    []types.Log
	blocks  []string
	queries []ethereum.FilterQuery
}

func (f *fakeChain) ChainID(context.Context) (*big.Int, error) { return big.NewInt(f.chainID), nil }

func (f *fakeChain) BlockNumber(context.Context) (uint64, error) { return f.head, nil }

func (f *fakeChain) CallContract(_ context.Context, msg ethereum.CallMsg, block *big.Int) ([]byte, error) {
	f.blocks = append(f.blocks, block.String())
	for name, result := range map[string]any{"owner": f.owner, "VERSION": f.version} {
		method := parsedABI.Methods[name]
		if bytes.Equal(msg.Data, method.ID) {
			return method.Outputs.Pack(result)
		}
	}
	return nil, fmt.Errorf("unexpected call data %x", msg.Data)
}

func (f *fakeChain) StorageAt(_ context.Context, _ common.Address, key common.Hash, block *big.Int) ([]byte, error) {
	f.blocks = append(f.blocks, block.String())
	return f.storage[key], nil
}

func (f *fakeChain) FilterLogs(_ context.Context, q ethereum.FilterQuery) ([]types.Log, error) {
	f.queries = append(f.queries, q)
	return f.logs, nil
}

// The slots and topics as upstream v1.7.0 defines them, written out so that a
// wrong constant in the package fails these tests.
var (
	erc1967Slot      = common.HexToHash("0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc")
	nextUpgradeSlot  = common.BigToHash(big.NewInt(19))
	upgradeAnnounced = common.HexToHash("0xbcf8666408d712c75c2cbd790925afbec6495ca9e04186b1182902260a1d53cd")
	delegateCall     = common.HexToHash("0xfb4514022f0c20335bef459c51d3b7d7ec4a30ac3ab8ccc1b3f83422c51ff3fc")
)

var (
	proxy  = common.HexToAddress("0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd")
	owner  = common.HexToAddress("0xDb3b19d1917107A5D2D2fadBa609C9Ac20902D52")
	impl   = common.HexToAddress("0x50d271127b3beaef4b72b5cdd329b2ba3e698df8")
	target = common.HexToAddress("0x00000000000000000000000000000000000000aa")
)

func TestReadDecodesEachValue(t *testing.T) {
	// afterEpoch 4310200 (0x41c4b8) in the high 96 bits, target in the low 160.
	pending := common.FromHex("0x000000000000000000" + "41c4b8" + "00000000000000000000000000000000000000aa")
	zero := "0x0000000000000000000000000000000000000000"

	for _, tc := range []struct {
		name       string
		plan       []byte
		wantTarget string
		wantEpoch  string
	}{
		{"no plan announced", make([]byte, 32), zero, "0"},
		// Lotus trims leading zeros from a storage word.
		{"plan announced", bytes.TrimLeft(pending, "\x00"), target.Hex(), "4310200"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			chain := &fakeChain{
				chainID: 314159,
				head:    4310114,
				owner:   owner,
				version: "1.7.0",
				storage: map[common.Hash][]byte{
					erc1967Slot:     common.LeftPadBytes(impl.Bytes(), 32),
					nextUpgradeSlot: tc.plan,
				},
			}

			got, err := Read(context.Background(), chain, proxy, 314159)
			if err != nil {
				t.Fatal(err)
			}

			want := State{
				Proxy:             proxy.Hex(),
				ChainID:           "314159",
				Block:             4310114,
				Owner:             owner.Hex(),
				Version:           "1.7.0",
				Implementation:    impl.Hex(),
				PendingTarget:     tc.wantTarget,
				PendingAfterEpoch: tc.wantEpoch,
			}
			if got != want {
				t.Errorf("Read() = %+v\nwant     %+v", got, want)
			}
			for _, b := range chain.blocks {
				if b != "4310114" {
					t.Errorf("read at block %s, want every read at the head 4310114", b)
				}
			}
		})
	}
}

func TestReadRefusesAnotherChain(t *testing.T) {
	chain := &fakeChain{chainID: 314}

	_, err := Read(context.Background(), chain, proxy, 314159)
	if err == nil || !strings.Contains(err.Error(), "RPC serves chain 314, configured for chain 314159") {
		t.Fatalf("Read() error = %v, want a chain mismatch", err)
	}
}

func TestEventsReadsAnnouncementsAndMigrations(t *testing.T) {
	announceTx := common.HexToHash("0x01")
	migrateTx := common.HexToHash("0x02")
	// The plan as announceMigration emits it: target, then afterEpoch.
	planData := append(common.LeftPadBytes(target.Bytes(), 32), common.LeftPadBytes(big.NewInt(4310101).Bytes(), 32)...)
	chain := &fakeChain{logs: []types.Log{
		{Topics: []common.Hash{upgradeAnnounced}, Data: planData, BlockNumber: 4310100, TxHash: announceTx},
		{Topics: []common.Hash{delegateCall, common.BytesToHash(target.Bytes())}, BlockNumber: 4310101, TxHash: migrateTx},
	}}

	got, err := Events(context.Background(), chain, proxy, 4310114)
	if err != nil {
		t.Fatal(err)
	}

	want := []Event{
		{Name: "UpgradeAnnounced", Block: 4310100, Tx: announceTx.Hex(), Target: target.Hex()},
		{Name: "DiamondDelegateCall", Block: 4310101, Tx: migrateTx.Hex(), Target: target.Hex()},
	}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("Events() = %+v\nwant       %+v", got, want)
	}
	if len(chain.queries) != 1 {
		t.Fatalf("got %d log queries, want 1", len(chain.queries))
	}
	q := chain.queries[0]
	if q.FromBlock.Uint64() != 4310075 || q.ToBlock.Uint64() != 4310114 {
		t.Errorf("queried blocks %s to %s, want the 40 blocks 4310075 to 4310114", q.FromBlock, q.ToBlock)
	}
	if fmt.Sprint(q.Addresses) != fmt.Sprint([]common.Address{proxy}) ||
		fmt.Sprint(q.Topics) != fmt.Sprint([][]common.Hash{{upgradeAnnounced, delegateCall}}) {
		t.Errorf("queried addresses %v topics %v, want the proxy and both events", q.Addresses, q.Topics)
	}
}
