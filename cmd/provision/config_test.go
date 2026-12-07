package main

import (
	"strings"
	"testing"

	"github.com/fil-forge/infra-central/internal/fund"
)

// setRequiredEnv sets every variable loadConfig requires, in us-east-2.
func setRequiredEnv(t *testing.T) {
	t.Helper()
	for name, value := range map[string]string{
		"AWS_REGION":                  "us-east-2",
		"FORGE_STAGE":                 "any-stage",
		"FORGE_DB_HOST":               "any-host",
		"FORGE_DB_MASTER_SECRET_ARN":  "any-arn",
		"FORGE_HOSTNAME_SUFFIX":       "any.example",
		"FORGE_INGOT_HOSTNAME_SUFFIX": "any.example",
	} {
		t.Setenv(name, value)
	}
}

func TestLoadConfigRefusesABackupReplicaInTheFunctionsOwnRegion(t *testing.T) {
	setRequiredEnv(t)
	t.Setenv("FORGE_BACKUP_REPLICA_REGION", "us-east-2") // the same as AWS_REGION

	_, err := loadConfig()
	if err == nil || !strings.Contains(err.Error(), "FORGE_BACKUP_REPLICA_REGION is us-east-2, the function's own region") {
		t.Errorf("loadConfig() error = %v, want one naming the shared region", err)
	}
}

func TestLoadConfigAcceptsABackupReplicaInAnotherRegion(t *testing.T) {
	setRequiredEnv(t)
	t.Setenv("FORGE_BACKUP_REPLICA_REGION", "eu-central-1")

	cfg, err := loadConfig()
	if err != nil {
		t.Fatalf("loadConfig() error = %v", err)
	}
	if cfg.BackupReplicaRegion != "eu-central-1" {
		t.Errorf("BackupReplicaRegion = %q, want eu-central-1", cfg.BackupReplicaRegion)
	}
}

// A stage that configures no payment tokens funds USDFC at 18 decimals, as
// every stage did before tokens were configurable.
func TestFundDefaultsToUSDFCAt18Decimals(t *testing.T) {
	setRequiredEnv(t)
	t.Setenv("FORGE_USDFC_ADDRESS", "0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0")

	cfg, err := loadConfig()
	if err != nil {
		t.Fatalf("loadConfig() error = %v", err)
	}
	token, err := cfg.paymentToken("")
	if err != nil {
		t.Fatalf("paymentToken(\"\") error = %v", err)
	}
	want := fund.Token{Symbol: "USDFC", Address: "0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0", Decimals: 18}
	if token != want {
		t.Errorf("paymentToken(\"\") = %+v, want %+v", token, want)
	}
	if _, err := cfg.paymentToken("ausdc"); err == nil {
		t.Error("paymentToken(\"ausdc\") succeeded in a stage that configures no such token")
	}
}

func TestFundReadsAConfiguredPaymentToken(t *testing.T) {
	setRequiredEnv(t)
	t.Setenv("FORGE_PAYMENT_TOKENS", `{"ausdc":{"address":"0xCb7996d51Ff923b2C6076d42C065a6ca000D32A1","decimals":6}}`)

	cfg, err := loadConfig()
	if err != nil {
		t.Fatalf("loadConfig() error = %v", err)
	}
	token, err := cfg.paymentToken("ausdc")
	if err != nil {
		t.Fatalf("paymentToken(\"ausdc\") error = %v", err)
	}
	want := fund.Token{Symbol: "ausdc", Address: "0xCb7996d51Ff923b2C6076d42C065a6ca000D32A1", Decimals: 6}
	if token != want {
		t.Errorf("paymentToken(\"ausdc\") = %+v, want %+v", token, want)
	}
}

func TestLoadConfigRefusesAPaymentTokenWithoutDecimals(t *testing.T) {
	setRequiredEnv(t)
	t.Setenv("FORGE_PAYMENT_TOKENS", `{"ausdc":{"address":"0xCb7996d51Ff923b2C6076d42C065a6ca000D32A1"}}`)

	if _, err := loadConfig(); err == nil || !strings.Contains(err.Error(), "ausdc has no decimals") {
		t.Errorf("loadConfig() error = %v, want one naming the missing decimals", err)
	}
}
