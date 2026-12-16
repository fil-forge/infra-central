package fund

import (
	"fmt"
	"math/big"
	"strings"
)

// maxDecimals bounds a token's precision. ERC-20 decimals is a uint8, and a
// uint256 holds under 78 decimal digits, so no real token comes near this.
const maxDecimals = 77

// ParseAmount converts a decimal token amount to its on-chain integer value for
// a token with the given number of decimals. Amounts are quoted to operators in
// whole tokens ("3", "0.1"): at 18 decimals "0.1" is 1e17, and at 6 it is 1e5.
//
// Deliberately string arithmetic rather than big.Float. A float64 cannot hold
// 0.1 exactly, and the rounding error would land in a value that moves money.
// Splitting on the decimal point and padding is exact by construction.
func ParseAmount(amount string, decimals uint8) (*big.Int, error) {
	if decimals > maxDecimals {
		return nil, fmt.Errorf("a token with %d decimals is not supported", decimals)
	}
	trimmed := strings.TrimSpace(amount)
	if trimmed == "" {
		return nil, fmt.Errorf("amount is empty")
	}
	if strings.HasPrefix(trimmed, "-") {
		return nil, fmt.Errorf("amount %q is negative", amount)
	}

	places := int(decimals)
	whole, frac, hasFrac := strings.Cut(trimmed, ".")
	if whole == "" {
		whole = "0"
	}
	if hasFrac && len(frac) > places {
		return nil, fmt.Errorf("amount %q has more than %d decimal places", amount, places)
	}

	digits := whole + frac + strings.Repeat("0", places-len(frac))

	value, ok := new(big.Int).SetString(digits, 10)
	if !ok {
		return nil, fmt.Errorf("amount %q is not a decimal number", amount)
	}
	// ABI packing reduces a uint256 modulo 2^256 without an error, so a larger
	// value would sign an amount other than the one typed.
	if value.BitLen() > 256 {
		return nil, fmt.Errorf("amount %q is more than a uint256 holds at %d decimals", amount, decimals)
	}
	return value, nil
}

// FormatAmount renders an on-chain integer as a decimal token amount, for
// operator-facing output. Trailing zeros are trimmed so 3000000000000000000 at
// 18 decimals reads as "3" rather than "3.000000000000000000".
func FormatAmount(value *big.Int, decimals uint8) string {
	if value == nil {
		return "0"
	}

	places := int(decimals)
	unit := new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(places)), nil)
	whole, frac := new(big.Int).QuoRem(value, unit, new(big.Int))

	if frac.Sign() == 0 {
		return whole.String()
	}

	padded := fmt.Sprintf("%0*s", places, frac.String())
	return whole.String() + "." + strings.TrimRight(padded, "0")
}
