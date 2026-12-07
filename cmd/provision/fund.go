package main

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/fil-forge/infra-central/internal/fund"
)

// Default amounts, in whole tokens of whichever token is funded, matching
// smelt's. They stay well under the Calibration USDFC faucet's 10-per-day cap so
// one grant covers a top-up with headroom. They also cover what creating a data
// set checks in any token: 0.62 available, a lockup allowance of 0.62 above
// current usage, a rate allowance of the per-epoch fee, and a maximum lockup
// period of 86,400 epochs.
const (
	defaultDeposit         = "3"
	defaultLockupAllowance = "3"
	defaultRateAllowance   = "0.1"
	defaultMaxLockupPeriod = 86400 // epochs, roughly 30 days at 30s each
)

// fundPhase moves a payment token into the Filecoin Pay account of
// signing-service/signing-key and approves warm storage as its operator in that
// token. The token is USDFC unless the request names one of the stage's
// payment_tokens.
//
// Unlike seed and vault, Terraform never calls this. An apply must not move
// money, so the caller is an operator running `make fund-payer`, which shows the
// plan and asks before it lets this sign anything.
//
// The signing key is the payer only on a stage that pays from it. Where the
// payer is a separate wallet, such as a hardware wallet that grants the signing
// service a session key, this would fund an account that pays for nothing, and
// the payer's own wallet sends these transactions instead.
//
// The key is read from Secrets Manager into this function's memory and handed
// straight to the signer. It is never returned, never logged, and never leaves
// AWS, which is the whole reason this is a Lambda phase rather than a script
// with a `cast` invocation.
func (d *deps) fund(ctx context.Context, req Request) (*Response, error) {
	token, err := d.cfg.paymentToken(req.Token)
	if err != nil {
		return nil, err
	}

	cfg := fund.Config{
		RPCURL:      d.cfg.ChainRPCURL,
		ChainID:     d.cfg.ChainID,
		Token:       token,
		FilecoinPay: d.cfg.FilecoinPayAddress,
		Operator:    d.cfg.FWSSAddress,
	}

	fundReq := fund.Request{
		Deposit:         valueOr(req.Deposit, defaultDeposit),
		LockupAllowance: valueOr(req.LockupAllowance, defaultLockupAllowance),
		RateAllowance:   valueOr(req.RateAllowance, defaultRateAllowance),
		MaxLockupPeriod: uint64OrDefault(req.MaxLockupPeriod, defaultMaxLockupPeriod),
		ForceDeposit:    req.ForceDeposit,
	}

	payer, err := d.keys.Get(ctx, "signing-service", "signing-key")
	if err != nil {
		return nil, fmt.Errorf("read the payer key: %w", err)
	}
	payerKey := payer.Value

	// Without an explicit confirmation this reports what it would do and signs
	// nothing. The operator sees the plan first, every time.
	if !req.Confirm {
		plan, err := fund.Prepare(ctx, cfg, payerKey, fundReq)
		if err != nil {
			return nil, err
		}
		slog.Info("fund plan prepared", "payer", plan.Payer, "chain", plan.ChainID, "token", token.Symbol)
		return &Response{Phase: "fund", DryRun: true, FundPlan: plan}, nil
	}

	slog.Info("broadcasting funding transactions", "chain", cfg.ChainID, "token", token.Symbol)
	result, err := fund.Execute(ctx, cfg, payerKey, fundReq)
	if err != nil {
		return nil, err
	}

	slog.Info("funding complete",
		"transactions", len(result.Transactions),
		"account_funds", result.FundsAfter)

	return &Response{Phase: "fund", FundResult: result}, nil
}

func valueOr(value, fallback string) string {
	if value == "" {
		return fallback
	}
	return value
}

func uint64OrDefault(value, fallback uint64) uint64 {
	if value == 0 {
		return fallback
	}
	return value
}
