package fund

import (
	"fmt"
	"math/big"
	"strings"
	"testing"
)

// These values are signed into transactions that move money, so the conversion
// has to be exact. 0.1 is the case a float64 gets wrong. USDFC has 18 decimals
// and axlUSDC has 6, and the same typed amount is a different integer in each.
func TestParseAmount(t *testing.T) {
	cases := []struct {
		input    string
		decimals uint8
		want     string
	}{
		{"3", 18, "3000000000000000000"},
		{"0.1", 18, "100000000000000000"},
		{"0.000000000000000001", 18, "1"},
		{"10", 18, "10000000000000000000"},
		{"0", 18, "0"},
		{".5", 18, "500000000000000000"},
		{"1.230", 18, "1230000000000000000"},

		{"3", 6, "3000000"},
		{"0.1", 6, "100000"},
		{"0.62", 6, "620000"},
		{"0.000001", 6, "1"},
		{"2.5", 6, "2500000"},
	}

	for _, c := range cases {
		t.Run(fmt.Sprintf("%s@%d", c.input, c.decimals), func(t *testing.T) {
			got, err := ParseAmount(c.input, c.decimals)
			if err != nil {
				t.Fatalf("ParseAmount(%q, %d): %v", c.input, c.decimals, err)
			}
			if got.String() != c.want {
				t.Errorf("ParseAmount(%q, %d) = %s, want %s", c.input, c.decimals, got, c.want)
			}
		})
	}
}

func TestParseAmountRejectsBadInput(t *testing.T) {
	rejected := []struct {
		name     string
		input    string
		decimals uint8
	}{
		{"a negative amount", "-1", 18},
		{"more precision than an 18-decimal token has", "0.0000000000000000001", 18},
		{"more precision than a 6-decimal token has", "0.0000001", 6},
		{"a non-number", "three", 18},
		{"an empty string", "", 18},
		{"hex", "0x10", 18},
		{"more than a uint256 holds", "2" + strings.Repeat("0", 59), 18},
	}

	for _, c := range rejected {
		t.Run(c.name, func(t *testing.T) {
			if _, err := ParseAmount(c.input, c.decimals); err == nil {
				t.Errorf("ParseAmount(%q, %d) was accepted", c.input, c.decimals)
			}
		})
	}
}

func TestFormatAmount(t *testing.T) {
	cases := []struct {
		input    string
		decimals uint8
		want     string
	}{
		{"3000000000000000000", 18, "3"},
		{"100000000000000000", 18, "0.1"},
		{"1", 18, "0.000000000000000001"},
		{"0", 18, "0"},
		{"1230000000000000000", 18, "1.23"},
		{"10000000000000000000", 18, "10"},

		{"3000000", 6, "3"},
		{"620000", 6, "0.62"},
		{"1", 6, "0.000001"},
	}

	for _, c := range cases {
		t.Run(fmt.Sprintf("%s@%d", c.input, c.decimals), func(t *testing.T) {
			value, _ := new(big.Int).SetString(c.input, 10)
			if got := FormatAmount(value, c.decimals); got != c.want {
				t.Errorf("FormatAmount(%s, %d) = %q, want %q", c.input, c.decimals, got, c.want)
			}
		})
	}
}

func TestAmountRoundTrips(t *testing.T) {
	amounts := map[uint8][]string{
		18: {"3", "0.1", "1.23", "10", "0.000000000000000001"},
		6:  {"3", "0.1", "0.62", "0.000001"},
	}

	for decimals, list := range amounts {
		for _, amount := range list {
			t.Run(fmt.Sprintf("%s@%d", amount, decimals), func(t *testing.T) {
				parsed, err := ParseAmount(amount, decimals)
				if err != nil {
					t.Fatalf("ParseAmount: %v", err)
				}
				if got := FormatAmount(parsed, decimals); got != amount {
					t.Errorf("round trip of %q at %d decimals gave %q", amount, decimals, got)
				}
			})
		}
	}
}
