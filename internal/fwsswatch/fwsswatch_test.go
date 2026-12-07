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
)

// fakeChain answers like an RPC serving one proxy at one head. It records the
// blocks it was asked about, so a test can see every read used the same one.
type fakeChain struct {
	chainID int64
	head    uint64
	owner   common.Address
	version string
	storage map[common.Hash][]byte
	blocks  []string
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
					ImplementationSlot: common.LeftPadBytes(impl.Bytes(), 32),
					PendingPlanSlot:    tc.plan,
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
