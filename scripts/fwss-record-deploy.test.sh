#!/usr/bin/env bash
# Tests for scripts/fwss-record-deploy.sh. Each case runs the real script in a
# scratch service_contracts/ holding a forge broadcast record built from the
# calibration entry of fwss/josuke.json, against a copy of that ledger, with
# stub cast and git first on PATH. Nothing reaches the network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
LEDGER="$here/../fwss/josuke.json"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fwss-record-deploy-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0

TEMPLATE=0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd
TEMPLATE_COMMIT="$(jq -r --arg t "$TEMPLATE" '.[] | select(.address == $t) | .deployments["314159"].current.gitCommit' "$LEDGER")"
MODULES="$(jq --arg t "$TEMPLATE" '.[] | select(.address == $t) | .deployments["314159"].current.facets | length' "$LEDGER")"
DEPLOYER=0x0000000000000000000000000000000000000d00
PROXY=0x0000000000000000000000000000000000000999

mkdir -p "$WORK/bin"
# The stub cast leaves addresses as they are, so the fixture's addresses are
# all digits and already in checksum form.
cat >"$WORK/bin/cast" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  chain-id) echo 314 ;;
  to-check-sum-address) if [ $# -gt 1 ]; then echo "$2"; else cat; fi ;;
  code) echo "0xc0de$2" ;;
  keccak) echo "0x$(printf '%s' "$2" | shasum -a 256 | cut -c1-64)" ;;
  to-dec) printf '%d\n' "$2" ;;
  *) echo "stub cast: unexpected $*" >&2; exit 1 ;;
esac
EOF
cat >"$WORK/bin/git" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "rev-parse HEAD" ] || { echo "stub git: unexpected $*" >&2; exit 1; }
echo "$STUB_COMMIT"
EOF
chmod +x "$WORK/bin/cast" "$WORK/bin/git"

# new_checkout <creations> — a scratch service_contracts/ whose broadcast record
# has <creations> CREATE transactions, the last at $PROXY, and a ledger copy.
new_checkout() {
  local dir
  dir="$(mktemp -d "$WORK/checkout.XXXXXX")"
  mkdir -p "$dir/broadcast/FWSSDeploy.s.sol/314"
  jq -n --argjson n "$1" --arg proxy "$PROXY" --arg from "$DEPLOYER" '{transactions: ([range($n) as $i | {
      transactionType: "CREATE", hash: ("0x" + ("\($i + 1)" | ("0" * (64 - length)) + .)),
      contractAddress: (if $i == $n - 1 then $proxy else ("0x" + ("\($i + 100)" | ("0" * (40 - length)) + .)) end),
      transaction: {from: $from, nonce: ("0x" + ($i | tostring)), input: ("0xinit\($i)")}}]
      + [{transactionType: "CALL", hash: "0xcall"}])}' \
    >"$dir/broadcast/FWSSDeploy.s.sol/314/run-latest.json"
  cp "$LEDGER" "$dir/josuke.json"
  echo "$dir"
}

# run <dir> <env assignments...> -- <args...> — run the script from <dir> with
# the deploy inputs exported, capturing stderr in $err and the exit code in $status.
run() {
  local dir="$1"
  shift
  local -a vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  status=0
  err="$(cd "$dir" && env ETH_RPC_URL=https://rpc.example JOSUKE_LEDGER="$dir/josuke.json" \
    STUB_COMMIT="$TEMPLATE_COMMIT" \
    FILECOIN_PAY_ADDRESS=0x0000000000000000000000000000000000000001 \
    PDP_VERIFIER_PROXY_ADDRESS=0x0000000000000000000000000000000000000002 \
    USDFC_TOKEN_ADDRESS=0x0000000000000000000000000000000000000003 \
    FILBEAM_BENEFICIARY_ADDRESS=0x0000000000000000000000000000000000000004 \
    SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS=0x0000000000000000000000000000000000000005 \
    SESSION_KEY_REGISTRY_ADDRESS=0x0000000000000000000000000000000000000006 \
    ${vars[@]+"${vars[@]}"} PATH="$WORK/bin:$PATH" "$here/fwss-record-deploy.sh" "$@" 2>&1 >/dev/null)" \
    || status=$?
}

# entry <dir> <jq filter> — read the new entry for $PROXY in <dir>'s ledger.
entry() { jq -c --arg p "$PROXY" ".[] | select(.address == \$p) | $2" "$1/josuke.json"; }

# expect <name> <want-status> <got-status> <output> <want-substring>
expect() {
  if [ "$2" != "$3" ] || ! grep -qF -- "$5" <<<"$4"; then
    printf 'FAIL: %s\n  want exit %s and output containing %q\n  got exit %s:\n%s\n' "$1" "$2" "$5" "$3" "$4" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

dir="$(new_checkout $((MODULES + 4)))"
run "$dir" -- "$PROXY"
expect "a matching deploy is added" 0 "$status" "$err" "Added $PROXY on chain 314"
expect "the entry takes the template's module sources in order" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.facets | keys_unsorted')" \
  "$(jq -c --arg t "$TEMPLATE" '.[] | select(.address == $t) | .deployments["314159"].current.facets | keys_unsorted' "$LEDGER")"
expect "the first module is the first creation" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.facets | to_entries[0].value | {address, createTxHash}')" \
  '{"address":"0x0000000000000000000000000000000000000100","createTxHash":"0x0000000000000000000000000000000000000000000000000000000000000001"}'
expect "the selectors contract follows the modules" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.selectors.address')" \
  "\"0x$(printf '%040d' $((MODULES + 100)))\""
expect "the migration follows the selectors contract" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.migration.address')" \
  "\"0x$(printf '%040d' $((MODULES + 101)))\""
expect "a module the template records a nonce for gets the deployer and nonce" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.facets["src/modules/FWSSConfigModule.sol:FWSSConfigModule"] | {from, nonce}')" \
  "{\"from\":\"$DEPLOYER\",\"nonce\":"
expect "constructor args come from the deploy inputs" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].constructorArgs._usdfc')" '"0x0000000000000000000000000000000000000003"'
expect "the entry records the checked-out commit" 0 "$status" \
  "$(entry "$dir" '.deployments["314"].current.gitCommit')" "\"$TEMPLATE_COMMIT\""
expect "the existing entries stay" 0 "$status" "$(jq length "$dir/josuke.json")" "$(($(jq length "$LEDGER") + 1))"

run "$dir" -- "$PROXY"
expect "a proxy already in the ledger stops" 1 "$status" "$err" "already has an entry for $PROXY"

dir="$(new_checkout $((MODULES + 3)))"
run "$dir" -- "$PROXY"
expect "a deploy with a missing contract stops" 1 "$status" "$err" "expected $((MODULES + 4)) contract creations"
expect "a stopped deploy leaves the ledger alone" 1 "$status" "$(cmp "$LEDGER" "$dir/josuke.json" && echo same)" "same"

dir="$(new_checkout $((MODULES + 4)))"
run "$dir" STUB_COMMIT=0000000000000000000000000000000000000000 -- "$PROXY"
expect "a checkout at another commit stops" 1 "$status" "$err" "template was built from another commit"

dir="$(new_checkout $((MODULES + 4)))"
run "$dir" -- 0x0000000000000000000000000000000000000998
expect "a proxy that is not the last creation stops" 1 "$status" "$err" "last creation is not the proxy"

dir="$(new_checkout $((MODULES + 4)))"
run "$dir" USDFC_TOKEN_ADDRESS= -- "$PROXY"
expect "a missing deploy input fails" 1 "$status" "$err" "USDFC_TOKEN_ADDRESS is not set"

dir="$(new_checkout $((MODULES + 4)))"
rm -r "$dir/broadcast"
run "$dir" -- "$PROXY"
expect "a directory without the broadcast record fails" 1 "$status" "$err" "run this from the checkout's service_contracts/"

run "$dir" --
expect "a missing proxy prints the usage" 2 "$status" "$err" "usage: scripts/fwss-record-deploy.sh <proxy>"

if [ "$failures" -ne 0 ]; then
  echo "$failures case(s) failed" >&2
  exit 1
fi
