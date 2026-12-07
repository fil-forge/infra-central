package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/ethclient"

	"github.com/fil-forge/infra-central/internal/fwsswatch"
)

// fwssWatchFunction is the FORGE_FUNCTION value that makes this binary the
// fwss-watch function instead of the provision function. Both run the same
// image, so the watch ships with every `make publish` and needs no build of its
// own. The two functions share nothing else: the watch has its own role, which
// can write its log and nothing more, and its own log group, outside the trail
// that records who invokes the provision function.
const fwssWatchFunction = "fwss-watch"

// fwssStateMessage and fwssEventMessage are the messages of the lines Grafana's
// FWSS proxy rules read. Changing either silences them.
const (
	fwssStateMessage = "fwss proxy state"
	fwssEventMessage = "fwss proxy migration event"
)

// fwssWatch reads the stage's FWSS proxy and logs its state on one line, and
// each migration event of the last few runs' blocks on a line of its own.
// EventBridge invokes it on a schedule with an event it ignores. It returns an
// error when it cannot read the state or the events, and then logs neither, so
// "FWSS proxy watch is not reporting" alerts on the silence.
func fwssWatch(ctx context.Context) error {
	beginInvocation(ctx, baseLogger)

	var missing []string
	env := func(name string) string {
		v := os.Getenv(name)
		if v == "" {
			missing = append(missing, name)
		}
		return v
	}
	rpcURL := env("FORGE_CHAIN_RPC_URL")
	rawChainID := env("FORGE_CHAIN_ID")
	rawProxy := env("FORGE_FWSS_ADDRESS")
	if len(missing) > 0 {
		return fmt.Errorf("missing required environment: %s", strings.Join(missing, ", "))
	}
	chainID, err := strconv.ParseInt(rawChainID, 10, 64)
	if err != nil {
		return fmt.Errorf("FORGE_CHAIN_ID is not a number: %w", err)
	}
	if !common.IsHexAddress(rawProxy) {
		return fmt.Errorf("FORGE_FWSS_ADDRESS %q is not an address", rawProxy)
	}

	// Well inside the function's timeout, so a hung RPC ends in a logged error
	// rather than a killed invocation.
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()

	client, err := ethclient.DialContext(ctx, rpcURL)
	if err != nil {
		return fmt.Errorf("dial chain RPC: %w", err)
	}
	defer client.Close()

	proxy := common.HexToAddress(rawProxy)
	state, err := fwsswatch.Read(ctx, client, proxy, chainID)
	if err != nil {
		slog.Error("reading the fwss proxy failed", "proxy", rawProxy, "error", err)
		return err
	}
	events, err := fwsswatch.Events(ctx, client, proxy, state.Block)
	if err != nil {
		slog.Error("reading the fwss proxy failed", "proxy", rawProxy, "error", err)
		return err
	}
	for _, e := range events {
		slog.Info(fwssEventMessage, e.LogArgs(state.Proxy)...)
	}
	slog.Info(fwssStateMessage, state.LogArgs()...)
	return nil
}
