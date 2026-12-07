package fwss

import (
	"encoding/json"
	"math/big"
	"os"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
)

// storageTerms is one record of storage-terms.json: the four fields a
// StorageTerms struct holds, the id the proxy stores them under, and the
// transaction that wrote them.
type storageTerms struct {
	ID                  string `json:"id"`
	Token               string `json:"token"`
	TokenDecimals       uint8  `json:"tokenDecimals"`
	Salt                string `json:"salt"`
	PricePerTiBPerMonth string `json:"pricePerTiBPerMonth"`
	Enabled             bool   `json:"enabled"`
	RegisteredBy        string `json:"registeredBy"`
	Tx                  string `json:"tx"`
	Block               uint64 `json:"block"`
}

type proxyTerms struct {
	Chain uint64         `json:"chain"`
	Proxy string         `json:"proxy"`
	Terms []storageTerms `json:"terms"`
}

// termsID is LibStorageTerms.getStorageTermsId at v1.7.0: keccak256 of the
// type hash and the four fields, each in its own 32-byte word.
func termsID(token common.Address, decimals uint8, salt common.Hash, price *big.Int) common.Hash {
	typeHash := crypto.Keccak256([]byte("filecoin.FWSS.StorageTerms.v1"))
	return crypto.Keccak256Hash(
		typeHash,
		common.LeftPadBytes(token.Bytes(), 32),
		common.LeftPadBytes([]byte{decimals}, 32),
		salt.Bytes(),
		common.LeftPadBytes(price.Bytes(), 32),
	)
}

// The value getStorageTermsId returned on calibration for record zero's
// fields: USDFC, 18 decimals, a zero salt and 2.5 USDFC.
func TestTermsIDMatchesTheContract(t *testing.T) {
	price, _ := new(big.Int).SetString("2500000000000000000", 10)
	got := termsID(common.HexToAddress("0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0"), 18, common.Hash{}, price)
	want := common.HexToHash("0xf28ebe190375ff8c0d48fee2e46ad413dd6f47275406ef5b945d64a86dbf4e50")
	if got != want {
		t.Fatalf("termsID = %s, want %s", got, want)
	}
}

// Every proxy in storage-terms.json is one the ledger records on that chain,
// and every record sits under the id the proxy would give it: zero for the
// record the initializer writes, the hash of its fields for a registration.
func TestStorageTermsRecord(t *testing.T) {
	var ledger []struct {
		Address     string                     `json:"address"`
		Deployments map[string]json.RawMessage `json:"deployments"`
	}
	readJSON(t, "josuke.json", &ledger)
	var record []proxyTerms
	readJSON(t, "storage-terms.json", &record)

	for _, p := range record {
		found := false
		for _, entry := range ledger {
			if strings.EqualFold(entry.Address, p.Proxy) {
				_, found = entry.Deployments[new(big.Int).SetUint64(p.Chain).String()]
			}
		}
		if !found {
			t.Errorf("storage-terms.json: proxy %s on chain %d is not in josuke.json", p.Proxy, p.Chain)
		}
		for _, terms := range p.Terms {
			price, ok := new(big.Int).SetString(terms.PricePerTiBPerMonth, 10)
			if !ok {
				t.Errorf("%s: pricePerTiBPerMonth %q is not a decimal integer", terms.ID, terms.PricePerTiBPerMonth)
				continue
			}
			var want common.Hash
			switch terms.RegisteredBy {
			case "initializer":
			case "registerStorageTerms":
				want = termsID(common.HexToAddress(terms.Token), terms.TokenDecimals, common.HexToHash(terms.Salt), price)
			default:
				t.Errorf("%s: registeredBy %q is neither initializer nor registerStorageTerms", terms.ID, terms.RegisteredBy)
				continue
			}
			if common.HexToHash(terms.ID) != want {
				t.Errorf("%s on %s: the proxy stores these terms under %s", terms.ID, p.Proxy, want)
			}
		}
	}
}

func readJSON(t *testing.T, path string, v any) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b, v); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
}
