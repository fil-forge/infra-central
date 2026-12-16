#!/usr/bin/env bash
# Read the inputs upstream's script/FWSSDeploy.s.sol needs for a Safe-owned
# Forge proxy, from upstream's own FWSS proxy on the same chain.
#
# Usage:
#   scripts/fwss-deploy-env.sh <owner safe>
#
# Reads the chain id from ETH_RPC_URL and refuses any chain but Filecoin mainnet
# (314) and calibration (314159). For the chain it picks upstream's FWSS proxy
# and Forge's proving period and challenge window, reads every dependency from
# upstream's proxy, and checks the Safe has contract code. It prints to stderr
# what a person compares by eye: the provider registry's and PDPVerifier's
# versions, and the Safe's signers and threshold.
#
# On success it prints `export` lines on stdout, so
#
#   out=$(scripts/fwss-deploy-env.sh 0x...) && eval "$out"
#
# leaves the shell ready for `forge script script/FWSSDeploy.s.sol` and then
# scripts/fwss-record-deploy.sh. A bare `eval "$(...)"` returns 0 when the
# script fails. The Safe becomes the FilBeam controller and beneficiary.
#
# Prerequisites:
#   - cast on PATH
#   - ETH_RPC_URL set to an RPC for the chain. Reads only: no keys.
set -euo pipefail

usage() {
  echo "usage: scripts/fwss-deploy-env.sh <owner safe>" >&2
  exit 2
}

case "${1-}" in
  -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  -*) echo "unknown option: $1" >&2; exit 2 ;;
esac
[ $# -eq 1 ] || usage
SAFE="$1"
[[ "$SAFE" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "ERROR: '$SAFE' is not an address" >&2; exit 1; }
[ -n "${ETH_RPC_URL-}" ] || { echo "ERROR: ETH_RPC_URL is not set" >&2; exit 1; }
command -v cast >/dev/null || { echo "ERROR: cast not found in PATH" >&2; exit 1; }

chain_id="$(cast chain-id)"
case "$chain_id" in
  314)
    upstream=0x8408502033C418E1bbC97cE9ac48E5528F371A9f
    max_proving_period=2880
    challenge_window_size=60
    ;;
  314159)
    upstream=0x02925630df557F957f70E112bA06e50965417CA0
    max_proving_period=20
    challenge_window_size=5
    ;;
  *) echo "ERROR: ETH_RPC_URL serves chain $chain_id; only 314 and 314159 are supported" >&2; exit 1 ;;
esac

# read_address <name> <command...> — run a cast read and stop unless it
# returns a non-zero address.
read_address() {
  local name="$1" value
  shift
  value="$("$@")"
  [[ "$value" =~ ^0x[0-9a-fA-F]{40}$ ]] && [[ ! "$value" =~ ^0x0{40}$ ]] \
    || { echo "ERROR: $name from upstream's proxy $upstream is '$value', not an address" >&2; exit 1; }
  echo "$value"
}

filecoin_pay="$(read_address FILECOIN_PAY_ADDRESS cast call "$upstream" 'paymentsContractAddress()(address)')"
pdp_verifier="$(read_address PDP_VERIFIER_PROXY_ADDRESS cast call "$upstream" 'pdpVerifierAddress()(address)')"
registry="$(read_address SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS cast call "$upstream" 'serviceProviderRegistry()(address)')"
session_keys="$(read_address SESSION_KEY_REGISTRY_ADDRESS cast call "$upstream" 'sessionKeyRegistry()(address)')"
usdfc="$(read_address USDFC_TOKEN_ADDRESS cast call "$upstream" 'usdfcTokenAddress()(address)')"
dispatcher="$(read_address FWSS_DISPATCHER_ADDRESS cast implementation "$upstream")"

safe_code="$(cast code "$SAFE")"
[ -n "$safe_code" ] && [ "$safe_code" != 0x ] \
  || { echo "ERROR: $SAFE has no contract code on chain $chain_id" >&2; exit 1; }

{
  echo "Chain $chain_id, upstream's FWSS proxy $upstream"
  echo "Provider registry version: $(cast call "$registry" 'VERSION()(string)')"
  echo "PDPVerifier version:       $(cast call "$pdp_verifier" 'VERSION()(string)')"
  echo "Safe $SAFE signers:   $(cast call "$SAFE" 'getOwners()(address[])')"
  echo "Safe $SAFE threshold: $(cast call "$SAFE" 'getThreshold()(uint256)')"
} >&2

cat <<EOF
export FILECOIN_PAY_ADDRESS=$filecoin_pay
export PDP_VERIFIER_PROXY_ADDRESS=$pdp_verifier
export SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS=$registry
export SESSION_KEY_REGISTRY_ADDRESS=$session_keys
export USDFC_TOKEN_ADDRESS=$usdfc
export FWSS_DISPATCHER_ADDRESS=$dispatcher
export SAFE=$SAFE
export FILBEAM_BENEFICIARY_ADDRESS=$SAFE
export FILBEAM_CONTROLLER_ADDRESS=$SAFE
export MAX_PROVING_PERIOD=$max_proving_period
export CHALLENGE_WINDOW_SIZE=$challenge_window_size
export SKIP_UPDATE_DEPLOYMENTS=true
EOF
