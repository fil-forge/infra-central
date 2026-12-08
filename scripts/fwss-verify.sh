#!/usr/bin/env bash
# Verify Forge's FWSS ledger, fwss/josuke.json, against the chain a stage uses.
#
# Usage:
#   scripts/fwss-verify.sh <stage> <dir>
#
# Checks out the pinned upstream release into <dir> with scripts/fwss-checkout.sh,
# reads chain.rpc_url from terraform/envs/<stage>/platform/terraform.tfvars, and
# runs `josuke verify` and `josuke check` against the ledger from the checkout's
# service_contracts/. It stops at the first command that fails.
#
# Prerequisites:
#   - everything scripts/fwss-checkout.sh needs: git, jq, forge at the pinned
#     version, network access to the pinned repository
#   - josuke at the revision the pinned release's Makefile names
#     (`make install-josuke` in the checkout)
#   - network access to the stage's RPC endpoint. Reads only: no keys.
set -euo pipefail

usage() {
  echo "usage: scripts/fwss-verify.sh <stage> <dir>" >&2
  exit 2
}

case "${1-}" in
  -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  -*) echo "unknown option: $1" >&2; exit 2 ;;
esac
[ $# -eq 2 ] || usage
STAGE="$1"
DIR="$2"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TFVARS="$ROOT/terraform/envs/$STAGE/platform/terraform.tfvars"
[ -f "$TFVARS" ] || { echo "ERROR: no such stage '$STAGE': $TFVARS does not exist" >&2; exit 1; }

# The one `rpc_url = "..."` line in the chain block, as `tofu fmt` leaves it.
rpc_urls="$(sed -n 's/^[[:space:]]*rpc_url[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$TFVARS")"
[ -n "$rpc_urls" ] || { echo "ERROR: $TFVARS sets no chain.rpc_url" >&2; exit 1; }
[ "$(wc -l <<<"$rpc_urls")" -eq 1 ] || { echo "ERROR: $TFVARS sets rpc_url more than once" >&2; exit 1; }

command -v josuke >/dev/null \
  || { echo "ERROR: josuke not found in PATH; run \`make install-josuke\` in the checkout" >&2; exit 1; }

checkout="$("$ROOT/scripts/fwss-checkout.sh" "$DIR")"
eval "$checkout"

export ETH_RPC_URL="$rpc_urls"
echo "Verifying $JOSUKE_LEDGER against the chain.rpc_url in $TFVARS" >&2
josuke verify -f "$JOSUKE_LEDGER"
josuke check -f "$JOSUKE_LEDGER"
