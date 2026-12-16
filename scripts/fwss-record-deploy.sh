#!/usr/bin/env bash
# Add a proxy that upstream's script/FWSSDeploy.s.sol just deployed to Forge's
# ledger, fwss/josuke.json.
#
# Usage:
#   scripts/fwss-record-deploy.sh <proxy>
#
# Run it from the checkout's service_contracts/, in the shell that ran the
# deploy: it reads forge's record of the deploy,
# broadcast/FWSSDeploy.s.sol/<chain id>/run-latest.json, and the inputs
# scripts/fwss-deploy-env.sh exported. The calibration proxy's entry serves as
# the template: its modules, in order, are the first contracts the deploy
# created, and it says which modules take which constructor arguments and which
# record the deployer's address and nonce.
#
# It writes nothing unless every check passes:
#   - the template's current deployment was built from the checked-out commit
#   - the deploy created exactly the template's modules plus four contracts
#     (selectors, migration, initializer, proxy)
#   - the last contract it created is <proxy>
#   - the ledger has no entry for <proxy> yet
#
# Each module's codeHash is read from chain and its initcodeHash is the hash of
# its creation transaction's input. `josuke verify` and `josuke check` then
# confirm the entry, as docs/fwss-upgrade.md shows.
#
# Prerequisites:
#   - cast, jq and git on PATH
#   - ETH_RPC_URL set to an RPC for the chain. Reads only: no keys.
#   - JOSUKE_LEDGER, as scripts/fwss-checkout.sh exports it
set -euo pipefail

TEMPLATE=0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd

usage() {
  echo "usage: scripts/fwss-record-deploy.sh <proxy>" >&2
  exit 2
}

case "${1-}" in
  -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  -*) echo "unknown option: $1" >&2; exit 2 ;;
esac
[ $# -eq 1 ] || usage
[[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "ERROR: '$1' is not an address" >&2; exit 1; }

for tool in cast jq git; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool not found in PATH" >&2; exit 1; }
done
for var in ETH_RPC_URL JOSUKE_LEDGER FILECOIN_PAY_ADDRESS PDP_VERIFIER_PROXY_ADDRESS USDFC_TOKEN_ADDRESS \
  FILBEAM_BENEFICIARY_ADDRESS SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS SESSION_KEY_REGISTRY_ADDRESS; do
  [ -n "${!var-}" ] || { echo "ERROR: $var is not set; eval scripts/fwss-deploy-env.sh's output first" >&2; exit 1; }
done
[ -f "$JOSUKE_LEDGER" ] || { echo "ERROR: JOSUKE_LEDGER $JOSUKE_LEDGER does not exist" >&2; exit 1; }

PROXY="$(cast to-check-sum-address "$1")"
CHAIN="$(cast chain-id)"
BROADCAST="broadcast/FWSSDeploy.s.sol/$CHAIN/run-latest.json"
[ -f "$BROADCAST" ] || { echo "ERROR: no $BROADCAST in $PWD; run this from the checkout's service_contracts/" >&2; exit 1; }
COMMIT="$(git rev-parse HEAD)"

ARGS="$(jq -n '{_paymentsContractAddress: env.FILECOIN_PAY_ADDRESS, _pdpVerifierAddress: env.PDP_VERIFIER_PROXY_ADDRESS,
  _usdfc: env.USDFC_TOKEN_ADDRESS, _filBeamBeneficiaryAddress: env.FILBEAM_BENEFICIARY_ADDRESS,
  _serviceProviderRegistry: env.SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS, _sessionKeyRegistry: env.SESSION_KEY_REGISTRY_ADDRESS}')"
CREATES="$(jq -c '[.transactions[] | select(.transactionType == "CREATE")]' "$BROADCAST")"
[ -n "$CREATES" ] || { echo "ERROR: $BROADCAST is empty" >&2; exit 1; }
TEMPLATE_DEPLOYMENT="$(jq --arg t "$TEMPLATE" '.[] | select(.address == $t) | .deployments["314159"].current' "$JOSUKE_LEDGER")"
[ -n "$TEMPLATE_DEPLOYMENT" ] || { echo "ERROR: the ledger has no template entry $TEMPLATE" >&2; exit 1; }
TPL="$(jq '.facets' <<<"$TEMPLATE_DEPLOYMENT")"
N="$(jq length <<<"$TPL")"

checksum_at() { jq -r ".[$1].contractAddress" <<<"$CREATES" | cast to-check-sum-address; }

ok=1
[ "$(jq -r .gitCommit <<<"$TEMPLATE_DEPLOYMENT")" = "$COMMIT" ] \
  || { echo "STOP: the template was built from another commit than $COMMIT" >&2; ok=0; }
[ "$(jq length <<<"$CREATES")" -eq $((N + 4)) ] \
  || { echo "STOP: expected $((N + 4)) contract creations in $BROADCAST" >&2; ok=0; }
[ "$ok" = 0 ] || [ "$(checksum_at -1)" = "$PROXY" ] \
  || { echo "STOP: the last creation is not the proxy $PROXY" >&2; ok=0; }
jq -e --arg p "$PROXY" 'all(.[]; (.address | ascii_downcase) != ($p | ascii_downcase))' "$JOSUKE_LEDGER" >/dev/null \
  || { echo "STOP: the ledger already has an entry for $PROXY" >&2; ok=0; }
if [ "$ok" = 0 ]; then
  echo "The deploy did not produce what the template describes; build the entry by hand." >&2
  exit 1
fi

FACETS='{}'
for i in $(seq 0 $((N - 1))); do
  tx="$(jq -c ".[$i]" <<<"$CREATES")"
  addr="$(checksum_at "$i")"
  FACETS="$(jq --arg src "$(jq -r "keys_unsorted[$i]" <<<"$TPL")" --arg addr "$addr" --argjson tx "$tx" \
    --argjson tpl "$TPL" --argjson args "$ARGS" --arg code "$(cast keccak "$(cast code "$addr")")" \
    --arg init "$(cast keccak "$(jq -r .transaction.input <<<"$tx")")" \
    --arg from "$(jq -r .transaction.from <<<"$tx" | cast to-check-sum-address)" \
    --argjson nonce "$(cast to-dec "$(jq -r .transaction.nonce <<<"$tx")")" '
    .[$src] = {address: $addr, codeHash: $code, initcodeHash: $init}
      + if $tpl[$src].constructorArgs
        then {constructorArgs: ($args | with_entries(select(.key | in($tpl[$src].constructorArgs))))} else {} end
      + {createTxHash: $tx.hash}
      + if $tpl[$src].from then {from: $from, nonce: $nonce} else {} end' <<<"$FACETS")"
done

jq --indent 4 --arg chain "$CHAIN" --arg tpl "$TEMPLATE" --arg proxy "$PROXY" \
  --arg commit "$COMMIT" --argjson args "$ARGS" --argjson facets "$FACETS" \
  --arg sel "$(checksum_at "$N")" --arg mig "$(checksum_at $((N + 1)))" '
  . + [{address: $proxy, facetSrc: (.[] | select(.address == $tpl) | .facetSrc),
        deployments: {($chain): {constructorArgs: $args, current: {gitCommit: $commit, facets: $facets,
          selectors: {address: $sel}, migration: {address: $mig}}}}}]' \
  "$JOSUKE_LEDGER" >"$JOSUKE_LEDGER.new"
mv "$JOSUKE_LEDGER.new" "$JOSUKE_LEDGER"
echo "Added $PROXY on chain $CHAIN to $JOSUKE_LEDGER" >&2
