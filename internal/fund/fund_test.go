package fund

import (
	"context"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
)

func TestFundPhaseReadsTheChainWhenTheSigningKeyIsThePayer(t *testing.T) {
	signer := newTestSigner(t)

	payerCases := map[string]string{
		"no payer is configured":                          "",
		"the payer is the signing key's address":          signer.address.Hex(),
		"the payer is the signing key's address in lower": strings.ToLower(signer.address.Hex()),
	}
	for desc, payer := range payerCases {
		t.Run(desc, func(t *testing.T) {
			rpc := newCountingRPC(t)

			_, _ = Prepare(context.Background(), testConfig(rpc.URL, payer), signer.keyHex, testRequest())

			if rpc.requests.Load() == 0 {
				t.Errorf("Prepare sent no RPC request; want it to pass the payer check and read the chain")
			}
		})
	}
}

func TestFundPhaseRefusesASeparatePayerWithoutTouchingTheChain(t *testing.T) {
	signer := newTestSigner(t)
	separatePayer := newTestSigner(t).address.Hex()

	type phase func(context.Context, Config, string, Request) error
	phases := map[string]phase{
		"Prepare": func(ctx context.Context, cfg Config, key string, req Request) error {
			_, err := Prepare(ctx, cfg, key, req)
			return err
		},
		"Execute": func(ctx context.Context, cfg Config, key string, req Request) error {
			_, err := Execute(ctx, cfg, key, req)
			return err
		},
	}
	for name, run := range phases {
		t.Run(name, func(t *testing.T) {
			rpc := newCountingRPC(t)

			_ = run(context.Background(), testConfig(rpc.URL, separatePayer), signer.keyHex, testRequest())

			if got := rpc.requests.Load(); got != 0 {
				t.Errorf("%s sent %d RPC requests for a separate payer; want none", name, got)
			}
		})
	}
}

func TestFundPhaseRejectsPayerConfiguration(t *testing.T) {
	signer := newTestSigner(t)
	separatePayer := newTestSigner(t).address

	cases := []struct {
		desc  string
		payer string
		want  string
	}{
		{
			desc:  "a separate payer, naming both wallets and the docs",
			payer: separatePayer.Hex(),
			want: "payer " + separatePayer.Hex() + " is a separate wallet from the signing key " + signer.address.Hex() +
				", and this phase can sign only with the signing key; nothing was read or signed. " +
				"Fund the payer and approve the operator from the payer's own wallet, " +
				"as README.md, \"Funding the wallets\", describes",
		},
		{
			desc:  "a payer that is not a hex address",
			payer: "not-an-address",
			want:  `configured payer address "not-an-address" is not a hex address`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.desc, func(t *testing.T) {
			rpc := newCountingRPC(t)

			_, err := Prepare(context.Background(), testConfig(rpc.URL, tc.payer), signer.keyHex, testRequest())

			if err == nil || err.Error() != tc.want {
				t.Errorf("Prepare() error = %v\nwant %s", err, tc.want)
			}
		})
	}
}

// A separate payer must be refused even where the chain is not configured, so
// the operator sees the real reason rather than a missing contract address.
func TestFundPhaseRefusesASeparatePayerBeforeCheckingTheChainConfig(t *testing.T) {
	signer := newTestSigner(t)
	separatePayer := newTestSigner(t).address.Hex()

	_, err := Prepare(context.Background(), Config{Payer: separatePayer}, signer.keyHex, testRequest())

	if err == nil || !strings.Contains(err.Error(), "is a separate wallet from the signing key") {
		t.Errorf("Prepare() error = %v, want the separate-payer refusal", err)
	}
}

type testSigner struct {
	keyHex  string
	address common.Address
}

// newTestSigner generates a throwaway key, so no key material lives in the
// repository.
func newTestSigner(t *testing.T) testSigner {
	t.Helper()
	key, err := crypto.GenerateKey()
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	return testSigner{
		keyHex:  hex.EncodeToString(crypto.FromECDSA(key)),
		address: crypto.PubkeyToAddress(key.PublicKey),
	}
}

type countingRPC struct {
	*httptest.Server
	requests atomic.Int64
}

// newCountingRPC answers every JSON-RPC call with an error and counts the
// calls, which is how a test tells whether the fund phase reached the chain.
func newCountingRPC(t *testing.T) *countingRPC {
	t.Helper()
	rpc := &countingRPC{}
	rpc.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rpc.requests.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"test RPC"}}`))
	}))
	t.Cleanup(rpc.Close)
	return rpc
}

func testConfig(rpcURL, payer string) Config {
	return Config{
		RPCURL:      rpcURL,
		ChainID:     314159,
		USDFC:       "0x0000000000000000000000000000000000000001",
		FilecoinPay: "0x0000000000000000000000000000000000000002",
		Operator:    "0x0000000000000000000000000000000000000003",
		Payer:       payer,
	}
}

func testRequest() Request {
	return Request{
		Deposit:         "3",
		RateAllowance:   "0.1",
		LockupAllowance: "3",
		MaxLockupPeriod: 86400,
	}
}
