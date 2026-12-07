// Package fund moves a payment token into the payer's FilecoinPay account so
// that proof set creation can lock up against it. The token is USDFC unless the
// stage configures another, such as a 6-decimal axlUSDC that a storage terms
// record names. FilecoinPay keeps balances and operator approvals per token, so
// each token is funded and approved on its own.
//
// It exists so the payer key never leaves AWS. smelt does the same three
// transactions with `cast` on a developer's machine, reading the key out of
// 1Password; running that against a wallet minted here would pull a funded key
// onto a laptop, which is the one property this deployment is built to avoid.
//
// Three transactions, because tokens sitting in the payer's wallet are not
// spendable by the storage service. Lockup draws only on funds deposited into
// the FilecoinPay contract, so a freshly faucet-funded wallet still fails with
// InsufficientLockupFunds(..., Available=0):
//
//	approve              let FilecoinPay pull the tokens
//	deposit              credit the payer's FilecoinPay account
//	setOperatorApproval  let warm storage lock those funds up
//
// Nothing here is called by Terraform. An apply must never move money, so the
// caller is an operator running `make fund-payer`, and Plan runs on its own to
// show what would happen before anything is signed.
package fund

import (
	"context"
	"crypto/ecdsa"
	"fmt"
	"math/big"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
)

// Only the methods this package calls. A full ABI would be a file to keep in
// step with a contract nobody here deploys.
const (
	erc20ABI = `[
		{"name":"approve","type":"function","stateMutability":"nonpayable",
		 "inputs":[{"name":"spender","type":"address"},{"name":"amount","type":"uint256"}],
		 "outputs":[{"type":"bool"}]},
		{"name":"balanceOf","type":"function","stateMutability":"view",
		 "inputs":[{"name":"account","type":"address"}],
		 "outputs":[{"type":"uint256"}]},
		{"name":"decimals","type":"function","stateMutability":"view",
		 "inputs":[],
		 "outputs":[{"type":"uint8"}]}
	]`

	filecoinPayABI = `[
		{"name":"deposit","type":"function","stateMutability":"nonpayable",
		 "inputs":[{"name":"token","type":"address"},{"name":"to","type":"address"},{"name":"amount","type":"uint256"}],
		 "outputs":[]},
		{"name":"setOperatorApproval","type":"function","stateMutability":"nonpayable",
		 "inputs":[{"name":"token","type":"address"},{"name":"operator","type":"address"},{"name":"approved","type":"bool"},
		           {"name":"rateAllowance","type":"uint256"},{"name":"lockupAllowance","type":"uint256"},
		           {"name":"maxLockupPeriod","type":"uint256"}],
		 "outputs":[]},
		{"name":"accounts","type":"function","stateMutability":"view",
		 "inputs":[{"name":"token","type":"address"},{"name":"owner","type":"address"}],
		 "outputs":[{"name":"funds","type":"uint256"},{"name":"lockupCurrent","type":"uint256"},
		            {"name":"lockupRate","type":"uint256"},{"name":"lockupLastSettledAt","type":"uint256"}]}
	]`
)

// Token is an ERC-20 the payer deposits and approves in. Decimals is the
// token's own precision: amounts typed by an operator are scaled by it.
type Token struct {
	Symbol   string `json:"symbol"`
	Address  string `json:"address"`
	Decimals uint8  `json:"decimals"`
}

// Config is the chain and contract wiring for one stage.
type Config struct {
	RPCURL      string
	ChainID     int64
	Token       Token
	FilecoinPay string
	// Operator is the address allowed to lock the deposited funds up, which is
	// the warm storage service contract.
	Operator string
}

// Request is what the operator asked for. Amounts are decimal token strings
// exactly as typed, so the value in the confirmation prompt is the value that
// gets signed.
type Request struct {
	Deposit         string
	RateAllowance   string
	LockupAllowance string
	MaxLockupPeriod uint64
	// ForceDeposit deposits even when the account already holds enough.
	ForceDeposit bool
}

// Plan is what would happen, computed without signing anything.
type Plan struct {
	Payer         string   `json:"payer"`
	ChainID       int64    `json:"chain_id"`
	Token         Token    `json:"token"`
	WalletBalance string   `json:"wallet_balance"`
	AccountFunds  string   `json:"account_funds"`
	Actions       []string `json:"actions"`
	SkipDeposit   bool     `json:"skip_deposit"`
}

// Result reports what was actually broadcast.
type Result struct {
	Plan
	Transactions []Transaction `json:"transactions"`
	FundsAfter   string        `json:"account_funds_after"`
}

// Transaction is one confirmed on-chain action.
type Transaction struct {
	Action string `json:"action"`
	Hash   string `json:"hash"`
	Block  uint64 `json:"block"`
	Status uint64 `json:"status"`
}

type session struct {
	client      *ethclient.Client
	erc20       abi.ABI
	pay         abi.ABI
	token       Token
	tokenAddr   common.Address
	filecoinPay common.Address
	operator    common.Address
	payer       common.Address
	chainID     *big.Int

	deposit         *big.Int
	rateAllowance   *big.Int
	lockupAllowance *big.Int
	forceDeposit    bool
}

// Prepare reads the chain and reports what Execute would do. It signs nothing
// and needs only the payer's address, so it is safe to run at any time.
func Prepare(ctx context.Context, cfg Config, payerKeyHex string, req Request) (*Plan, error) {
	s, err := newSession(ctx, cfg, payerKeyHex, req)
	if err != nil {
		return nil, err
	}
	defer s.client.Close()

	return s.plan(ctx)
}

// Execute broadcasts the transactions the plan describes and waits for each
// receipt before starting the next, because deposit depends on approve.
func Execute(ctx context.Context, cfg Config, payerKeyHex string, req Request) (*Result, error) {
	s, err := newSession(ctx, cfg, payerKeyHex, req)
	if err != nil {
		return nil, err
	}
	defer s.client.Close()

	plan, err := s.plan(ctx)
	if err != nil {
		return nil, err
	}

	key, err := parseKey(payerKeyHex)
	if err != nil {
		return nil, err
	}
	auth, err := bind.NewKeyedTransactorWithChainID(key, s.chainID)
	if err != nil {
		return nil, fmt.Errorf("build transactor: %w", err)
	}
	auth.Context = ctx

	token := bind.NewBoundContract(s.tokenAddr, s.erc20, s.client, s.client, s.client)
	pay := bind.NewBoundContract(s.filecoinPay, s.pay, s.client, s.client, s.client)

	result := &Result{Plan: *plan}

	send := func(action string, contract *bind.BoundContract, method string, args ...any) error {
		tx, err := contract.Transact(auth, method, args...)
		if err != nil {
			return fmt.Errorf("%s: %w", action, err)
		}
		receipt, err := bind.WaitMined(ctx, s.client, tx)
		if err != nil {
			return fmt.Errorf("%s: waiting for receipt of %s: %w", action, tx.Hash(), err)
		}
		if receipt.Status != 1 {
			return fmt.Errorf("%s: transaction %s reverted in block %d", action, tx.Hash(), receipt.BlockNumber)
		}
		result.Transactions = append(result.Transactions, Transaction{
			Action: action,
			Hash:   tx.Hash().Hex(),
			Block:  receipt.BlockNumber.Uint64(),
			Status: receipt.Status,
		})
		return nil
	}

	if err := send("approve", token, "approve", s.filecoinPay, s.deposit); err != nil {
		return nil, err
	}

	if !plan.SkipDeposit {
		if err := send("deposit", pay, "deposit", s.tokenAddr, s.payer, s.deposit); err != nil {
			return nil, err
		}
	}

	if err := send("setOperatorApproval", pay, "setOperatorApproval",
		s.tokenAddr, s.operator, true,
		s.rateAllowance, s.lockupAllowance, new(big.Int).SetUint64(req.MaxLockupPeriod),
	); err != nil {
		return nil, err
	}

	funds, err := s.accountFunds(ctx)
	if err != nil {
		return nil, err
	}
	result.FundsAfter = s.format(funds)

	return result, nil
}

func newSession(ctx context.Context, cfg Config, payerKeyHex string, req Request) (*session, error) {
	for name, value := range map[string]string{
		"RPC URL":             cfg.RPCURL,
		"token address":       cfg.Token.Address,
		"FilecoinPay address": cfg.FilecoinPay,
		"operator address":    cfg.Operator,
	} {
		if value == "" {
			return nil, fmt.Errorf("%s is not configured", name)
		}
	}

	if !common.IsHexAddress(cfg.Token.Address) {
		return nil, fmt.Errorf("token address %q is not an address", cfg.Token.Address)
	}
	decimals := cfg.Token.Decimals

	deposit, err := ParseAmount(req.Deposit, decimals)
	if err != nil {
		return nil, fmt.Errorf("deposit: %w", err)
	}
	rate, err := ParseAmount(req.RateAllowance, decimals)
	if err != nil {
		return nil, fmt.Errorf("rate allowance: %w", err)
	}
	lockup, err := ParseAmount(req.LockupAllowance, decimals)
	if err != nil {
		return nil, fmt.Errorf("lockup allowance: %w", err)
	}
	if deposit.Sign() == 0 {
		return nil, fmt.Errorf("deposit is zero; nothing to fund")
	}

	key, err := parseKey(payerKeyHex)
	if err != nil {
		return nil, err
	}

	client, err := ethclient.DialContext(ctx, cfg.RPCURL)
	if err != nil {
		return nil, fmt.Errorf("dial %s: %w", cfg.RPCURL, err)
	}

	// Guard against a stale or misconfigured RPC pointing at another network,
	// where these transactions would be signed against the wrong chain.
	chainID, err := client.ChainID(ctx)
	if err != nil {
		client.Close()
		return nil, fmt.Errorf("read chain id: %w", err)
	}
	if chainID.Int64() != cfg.ChainID {
		client.Close()
		return nil, fmt.Errorf("RPC reports chain %d, expected %d: refusing to sign", chainID, cfg.ChainID)
	}

	erc20, err := abi.JSON(strings.NewReader(erc20ABI))
	if err != nil {
		client.Close()
		return nil, fmt.Errorf("parse ERC20 ABI: %w", err)
	}
	pay, err := abi.JSON(strings.NewReader(filecoinPayABI))
	if err != nil {
		client.Close()
		return nil, fmt.Errorf("parse FilecoinPay ABI: %w", err)
	}

	// Every amount is scaled by the configured decimals, so a value that
	// differs from the token's own would sign amounts other than the ones the
	// operator confirmed.
	tokenAddr := common.HexToAddress(cfg.Token.Address)
	var out []any
	if err := bind.NewBoundContract(tokenAddr, erc20, client, client, client).
		Call(&bind.CallOpts{Context: ctx}, &out, "decimals"); err != nil {
		client.Close()
		return nil, fmt.Errorf("read %s decimals: %w", cfg.Token.Symbol, err)
	}
	if onChain := out[0].(uint8); onChain != decimals {
		client.Close()
		return nil, fmt.Errorf("%s is configured with %d decimals and the token at %s has %d: refusing to sign",
			cfg.Token.Symbol, decimals, cfg.Token.Address, onChain)
	}

	return &session{
		client:          client,
		erc20:           erc20,
		pay:             pay,
		token:           cfg.Token,
		tokenAddr:       tokenAddr,
		filecoinPay:     common.HexToAddress(cfg.FilecoinPay),
		operator:        common.HexToAddress(cfg.Operator),
		payer:           crypto.PubkeyToAddress(key.PublicKey),
		chainID:         chainID,
		deposit:         deposit,
		rateAllowance:   rate,
		lockupAllowance: lockup,
		forceDeposit:    req.ForceDeposit,
	}, nil
}

func (s *session) plan(ctx context.Context) (*Plan, error) {
	balance, err := s.walletBalance(ctx)
	if err != nil {
		return nil, err
	}
	funds, err := s.accountFunds(ctx)
	if err != nil {
		return nil, err
	}

	// The wallet must already hold the tokens; this package moves funds it
	// cannot create.
	sym := s.token.Symbol
	if balance.Cmp(s.deposit) < 0 {
		return nil, fmt.Errorf("payer %s holds %s %s, less than the %s %s deposit; %s",
			s.payer, s.format(balance), sym, s.format(s.deposit), sym, s.topUpHint())
	}

	skipDeposit := funds.Cmp(s.deposit) >= 0 && !s.forceDeposit

	actions := []string{
		fmt.Sprintf("approve: let FilecoinPay pull %s %s from %s", s.format(s.deposit), sym, s.payer),
	}
	if skipDeposit {
		actions = append(actions, fmt.Sprintf(
			"deposit: SKIPPED, account already holds %s %s", s.format(funds), sym))
	} else {
		actions = append(actions, fmt.Sprintf(
			"deposit: credit %s %s to the payer's FilecoinPay account", s.format(s.deposit), sym))
	}
	actions = append(actions, fmt.Sprintf(
		"setOperatorApproval: let %s lock up to %s %s at %s %s/epoch",
		s.operator, s.format(s.lockupAllowance), sym, s.format(s.rateAllowance), sym))

	return &Plan{
		Payer:         s.payer.Hex(),
		ChainID:       s.chainID.Int64(),
		Token:         s.token,
		WalletBalance: s.format(balance),
		AccountFunds:  s.format(funds),
		Actions:       actions,
		SkipDeposit:   skipDeposit,
	}, nil
}

// format renders an on-chain amount of the session's token.
func (s *session) format(value *big.Int) string {
	return FormatAmount(value, s.token.Decimals)
}

// topUpHint says where to get more of the token. Only USDFC on Calibration has
// a public faucet.
func (s *session) topUpHint() string {
	if strings.EqualFold(s.token.Symbol, "USDFC") && s.chainID.Int64() == calibrationChainID {
		return "faucet it first at https://forest-explorer.chainsafe.dev/faucet/calibnet_usdfc"
	}
	return "transfer " + s.token.Symbol + " to it first"
}

const calibrationChainID = 314159

func (s *session) walletBalance(ctx context.Context) (*big.Int, error) {
	contract := bind.NewBoundContract(s.tokenAddr, s.erc20, s.client, s.client, s.client)

	var out []any
	if err := contract.Call(&bind.CallOpts{Context: ctx}, &out, "balanceOf", s.payer); err != nil {
		return nil, fmt.Errorf("read %s balance: %w", s.token.Symbol, err)
	}
	return out[0].(*big.Int), nil
}

// accountFunds reads the first field of the payer's FilecoinPay account, which
// is the balance lockup can actually draw on.
func (s *session) accountFunds(ctx context.Context) (*big.Int, error) {
	contract := bind.NewBoundContract(s.filecoinPay, s.pay, s.client, s.client, s.client)

	var out []any
	if err := contract.Call(&bind.CallOpts{Context: ctx}, &out, "accounts", s.tokenAddr, s.payer); err != nil {
		return nil, fmt.Errorf("read FilecoinPay account: %w", err)
	}
	return out[0].(*big.Int), nil
}

func parseKey(hexKey string) (*ecdsa.PrivateKey, error) {
	key, err := crypto.HexToECDSA(strings.TrimPrefix(strings.TrimSpace(hexKey), "0x"))
	if err != nil {
		// Deliberately does not wrap: the underlying error can quote the input,
		// and the input is a private key.
		return nil, fmt.Errorf("payer key is not a valid secp256k1 private key")
	}
	return key, nil
}

// Waiting for a receipt on Filecoin means waiting out a ~30 second block, so
// callers get a budget rather than a hang.
const ReceiptBudget = 10 * time.Minute
