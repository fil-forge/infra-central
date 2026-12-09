package main

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"

	"github.com/ethereum/go-ethereum/common"

	"github.com/fil-forge/infra-central/internal/fund"
)

// config is the Lambda's environment, set by Terraform. Everything here is
// non-secret: endpoints, identifiers and names. The secrets this function
// touches are read from SSM and Secrets Manager at call time.
type config struct {
	Stage  string
	Region string

	// HostnameSuffix builds the did:web identities the proofs are addressed
	// to, e.g. staging.fil-forge.com.
	HostnameSuffix string
	// IngotHostnameSuffix builds region-qualified Ingot identities, e.g.
	// staging.filonecontent.com.
	IngotHostnameSuffix string

	DBHost          string
	DBPort          int
	DBAdminDatabase string
	DBMasterSecret  string // Secrets Manager ARN written by manage_master_user_password

	// Pandora is the compatibility server's cluster, separate from central's.
	// Nil in a stage without one, and the seed phase then skips it.
	Pandora *dbTarget

	OpenBaoAddr string

	// Chain configuration, used only by the fund phase. Not validated at
	// startup, because the seed and vault phases run without it; the fund phase
	// checks its own requirements.
	ChainRPCURL        string
	ChainID            int64
	USDFCAddress       string
	FilecoinPayAddress string
	FWSSAddress        string

	// PaymentTokens are the tokens the fund phase can fund besides USDFC, by
	// the name an operator passes to choose one. Empty in a stage that pays
	// in USDFC alone.
	PaymentTokens map[string]fund.Token

	// PrivateCIDRs bounds hilt's AppRole to the VPC. See the note in
	// internal/vaultinit about what this does and does not buy.
	PrivateCIDRs []string

	// BackupReplicaRegion is the region the seed phase replicates every key
	// to, so a copy survives the loss of Region. Empty in a stage that keeps no
	// replicas.
	BackupReplicaRegion string

	// BackupBucket is the stage's appliance backup bucket, and BackupUserPrefix
	// the name every region's writer user starts with. Both are empty in a stage
	// that takes no appliance backups, and the appliance-backup-key phase then
	// reports that it does not apply.
	BackupBucket     string
	BackupUserPrefix string
}

func loadConfig() (config, error) {
	cfg := config{
		Stage:               os.Getenv("FORGE_STAGE"),
		Region:              os.Getenv("AWS_REGION"),
		HostnameSuffix:      os.Getenv("FORGE_HOSTNAME_SUFFIX"),
		IngotHostnameSuffix: os.Getenv("FORGE_INGOT_HOSTNAME_SUFFIX"),
		DBHost:              os.Getenv("FORGE_DB_HOST"),
		DBAdminDatabase:     envOr("FORGE_DB_ADMIN_DATABASE", "postgres"),
		DBMasterSecret:      os.Getenv("FORGE_DB_MASTER_SECRET_ARN"),
		OpenBaoAddr:         os.Getenv("FORGE_OPENBAO_ADDR"),
		BackupReplicaRegion: os.Getenv("FORGE_BACKUP_REPLICA_REGION"),
		BackupBucket:        os.Getenv("FORGE_BACKUP_BUCKET"),
		BackupUserPrefix:    os.Getenv("FORGE_BACKUP_USER_PREFIX"),

		ChainRPCURL:        os.Getenv("FORGE_CHAIN_RPC_URL"),
		USDFCAddress:       os.Getenv("FORGE_USDFC_ADDRESS"),
		FilecoinPayAddress: os.Getenv("FORGE_FILECOIN_PAY_ADDRESS"),
		FWSSAddress:        os.Getenv("FORGE_FWSS_ADDRESS"),
	}

	port, err := strconv.Atoi(envOr("FORGE_DB_PORT", "5432"))
	if err != nil {
		return config{}, fmt.Errorf("FORGE_DB_PORT is not a number: %w", err)
	}
	cfg.DBPort = port

	cfg.Pandora, err = loadPandoraTarget(os.Getenv)
	if err != nil {
		return config{}, err
	}

	cfg.PaymentTokens, err = parsePaymentTokens(os.Getenv("FORGE_PAYMENT_TOKENS"))
	if err != nil {
		return config{}, err
	}

	if raw := os.Getenv("FORGE_CHAIN_ID"); raw != "" {
		chainID, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return config{}, fmt.Errorf("FORGE_CHAIN_ID is not a number: %w", err)
		}
		cfg.ChainID = chainID
	}

	// Terraform sets both or neither, so one without the other is a wiring
	// mistake, and a phase that guessed the missing half would mint a key for
	// the wrong user or point a node at the wrong bucket.
	if (cfg.BackupBucket == "") != (cfg.BackupUserPrefix == "") {
		return config{}, fmt.Errorf(
			"FORGE_BACKUP_BUCKET and FORGE_BACKUP_USER_PREFIX must be set together or not at all; got bucket %q and user prefix %q",
			cfg.BackupBucket, cfg.BackupUserPrefix)
	}

	if cidrs := os.Getenv("FORGE_PRIVATE_CIDRS"); cidrs != "" {
		cfg.PrivateCIDRs = strings.Split(cidrs, ",")
	}

	// Fail on the whole set at once rather than one redeploy at a time.
	var missing []string
	for name, value := range map[string]string{
		"FORGE_STAGE":                 cfg.Stage,
		"FORGE_DB_HOST":               cfg.DBHost,
		"FORGE_DB_MASTER_SECRET_ARN":  cfg.DBMasterSecret,
		"FORGE_HOSTNAME_SUFFIX":       cfg.HostnameSuffix,
		"FORGE_INGOT_HOSTNAME_SUFFIX": cfg.IngotHostnameSuffix,
	} {
		if value == "" {
			missing = append(missing, name)
		}
	}
	if len(missing) > 0 {
		return config{}, fmt.Errorf("missing required environment: %s", strings.Join(missing, ", "))
	}

	if cfg.BackupReplicaRegion != "" && cfg.BackupReplicaRegion == cfg.Region {
		return config{}, fmt.Errorf("FORGE_BACKUP_REPLICA_REGION is %s, the function's own region; a backup replica must live in another region", cfg.Region)
	}

	return cfg, nil
}

// dbTarget is a cluster the seed phase connects to as its master user.
type dbTarget struct {
	Host         string
	Port         int
	MasterSecret string // Secrets Manager ARN written by manage_master_user_password
}

// centralDB is the cluster every central service's database lives on.
func (c config) centralDB() dbTarget {
	return dbTarget{Host: c.DBHost, Port: c.DBPort, MasterSecret: c.DBMasterSecret}
}

// loadPandoraTarget reads the compatibility server's cluster. Terraform sets
// all three variables or none, so a partial set is a wiring mistake and fails
// rather than being skipped.
func loadPandoraTarget(getenv func(string) string) (*dbTarget, error) {
	vars := []string{"FORGE_PANDORA_DB_HOST", "FORGE_PANDORA_DB_PORT", "FORGE_PANDORA_DB_MASTER_SECRET_ARN"}

	var set, missing []string
	for _, name := range vars {
		if getenv(name) == "" {
			missing = append(missing, name)
		} else {
			set = append(set, name)
		}
	}
	if len(set) == 0 {
		return nil, nil
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("%s set without %s; the pandora cluster needs all three",
			strings.Join(set, ", "), strings.Join(missing, ", "))
	}

	port, err := strconv.Atoi(getenv("FORGE_PANDORA_DB_PORT"))
	if err != nil {
		return nil, fmt.Errorf("FORGE_PANDORA_DB_PORT is not a number: %w", err)
	}
	return &dbTarget{
		Host:         getenv("FORGE_PANDORA_DB_HOST"),
		Port:         port,
		MasterSecret: getenv("FORGE_PANDORA_DB_MASTER_SECRET_ARN"),
	}, nil
}

func envOr(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

// usdfc names the stage's default payment token, which is always available
// and needs no entry in FORGE_PAYMENT_TOKENS.
const (
	usdfcName     = "usdfc"
	usdfcDecimals = 18
)

// parsePaymentTokens reads FORGE_PAYMENT_TOKENS, the JSON Terraform encodes
// from the stage's payment_tokens: each name mapped to an address and the
// token's decimals. Empty means USDFC alone.
func parsePaymentTokens(raw string) (map[string]fund.Token, error) {
	if raw == "" {
		return nil, nil
	}

	var entries map[string]struct {
		Address  string `json:"address"`
		Decimals *uint8 `json:"decimals"`
	}
	if err := json.Unmarshal([]byte(raw), &entries); err != nil {
		return nil, fmt.Errorf("FORGE_PAYMENT_TOKENS is not a map of tokens: %w", err)
	}

	tokens := make(map[string]fund.Token, len(entries))
	for name, entry := range entries {
		if strings.EqualFold(name, usdfcName) {
			return nil, fmt.Errorf("FORGE_PAYMENT_TOKENS names %q, which is the stage's USDFC and comes from FORGE_USDFC_ADDRESS", name)
		}
		if !common.IsHexAddress(entry.Address) {
			return nil, fmt.Errorf("FORGE_PAYMENT_TOKENS: %s has address %q, which is not an address", name, entry.Address)
		}
		// A missing decimals would read as 0 and scale every amount wrongly.
		if entry.Decimals == nil {
			return nil, fmt.Errorf("FORGE_PAYMENT_TOKENS: %s has no decimals", name)
		}
		tokens[name] = fund.Token{Symbol: name, Address: entry.Address, Decimals: *entry.Decimals}
	}
	return tokens, nil
}

// paymentToken returns the token the fund phase deposits and approves in. An
// empty name is USDFC at 18 decimals, which is what every stage paid in before
// payment tokens were configurable.
func (c config) paymentToken(name string) (fund.Token, error) {
	if name == "" || strings.EqualFold(name, usdfcName) {
		return fund.Token{Symbol: "USDFC", Address: c.USDFCAddress, Decimals: usdfcDecimals}, nil
	}
	if token, ok := c.PaymentTokens[name]; ok {
		return token, nil
	}

	known := []string{usdfcName}
	for configured := range c.PaymentTokens {
		known = append(known, configured)
	}
	sort.Strings(known)
	return fund.Token{}, fmt.Errorf("no payment token %q in this stage; it has %s", name, strings.Join(known, ", "))
}
