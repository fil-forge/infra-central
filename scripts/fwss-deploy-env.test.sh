#!/usr/bin/env bash
# Tests for scripts/fwss-deploy-env.sh. Each case runs the real script with a
# stub cast first on PATH that answers from environment variables and records
# its arguments. Nothing reaches the network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fwss-deploy-env-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0

SAFE=0x5afe00000000000000000000000000000000a11e
mkdir -p "$WORK/bin"
cat >"$WORK/bin/cast" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/cast-calls"
case "$1" in
  chain-id) echo "${STUB_CHAIN_ID:-314159}" ;;
  implementation) echo 0xd15e000000000000000000000000000000000001 ;;
  code) echo "${STUB_SAFE_CODE-0x6080}" ;;
  call)
    case "$3" in
      'paymentsContractAddress()(address)') echo 0xfa10000000000000000000000000000000000001 ;;
      'pdpVerifierAddress()(address)') echo "${STUB_PDP_VERIFIER-0xbd00000000000000000000000000000000000001}" ;;
      'serviceProviderRegistry()(address)') echo 0x5e60000000000000000000000000000000000001 ;;
      'sessionKeyRegistry()(address)') echo 0x5e55000000000000000000000000000000000001 ;;
      'usdfcTokenAddress()(address)') echo 0x05df000000000000000000000000000000000001 ;;
      'VERSION()(string)') echo '"1.0.0"' ;;
      'getOwners()(address[])') echo '[0x0000000000000000000000000000000000000001]' ;;
      'getThreshold()(uint256)') echo 2 ;;
      *) echo "stub cast: unexpected call $*" >&2; exit 1 ;;
    esac ;;
  *) echo "stub cast: unexpected $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/cast"

# run <env assignments...> -- <args...> — run the script with the stub cast,
# capturing stdout in $out, stderr in $err and the exit code in $status.
run() {
  local -a vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  rm -f "$WORK/bin/cast-calls"
  status=0
  out="$(env ETH_RPC_URL=https://rpc.example ${vars[@]+"${vars[@]}"} PATH="$WORK/bin:$PATH" \
    "$here/fwss-deploy-env.sh" "$@" 2>"$WORK/stderr")" || status=$?
  err="$(cat "$WORK/stderr")"
}

# expect <name> <want-status> <got-status> <output> <want-substring>
expect() {
  if [ "$2" != "$3" ] || ! grep -qF -- "$5" <<<"$4"; then
    printf 'FAIL: %s\n  want exit %s and output containing %q\n  got exit %s:\n%s\n' "$1" "$2" "$5" "$3" "$4" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

run -- "$SAFE"
expect "calibration reads upstream's calibration proxy" 0 "$status" "$(cat "$WORK/bin/cast-calls")" \
  "call 0x02925630df557F957f70E112bA06e50965417CA0 paymentsContractAddress()(address)"
expect "calibration uses a 20-epoch proving period" 0 "$status" "$out" "export MAX_PROVING_PERIOD=20"
expect "calibration uses a 5-epoch challenge window" 0 "$status" "$out" "export CHALLENGE_WINDOW_SIZE=5"
expect "the Safe is the FilBeam controller" 0 "$status" "$out" "export FILBEAM_CONTROLLER_ADDRESS=$SAFE"
expect "the Safe is the FilBeam beneficiary" 0 "$status" "$out" "export FILBEAM_BENEFICIARY_ADDRESS=$SAFE"
expect "the dispatcher is upstream's implementation" 0 "$status" "$out" \
  "export FWSS_DISPATCHER_ADDRESS=0xd15e000000000000000000000000000000000001"
expect "the deploy leaves deployments.json alone" 0 "$status" "$out" "export SKIP_UPDATE_DEPLOYMENTS=true"
expect "the Safe's threshold goes to stderr" 0 "$status" "$err" "Safe $SAFE threshold: 2"

out_lines="$(grep -cv '^export [A-Z_]*=[0-9a-zA-Z]*$' <<<"$out" || true)"
expect "stdout holds export lines only" 0 "$status" "$out_lines" "0"

run STUB_CHAIN_ID=314 -- "$SAFE"
expect "mainnet reads upstream's mainnet proxy" 0 "$status" "$(cat "$WORK/bin/cast-calls")" \
  "call 0x8408502033C418E1bbC97cE9ac48E5528F371A9f paymentsContractAddress()(address)"
expect "mainnet uses a 2880-epoch proving period" 0 "$status" "$out" "export MAX_PROVING_PERIOD=2880"
expect "mainnet uses a 60-epoch challenge window" 0 "$status" "$out" "export CHALLENGE_WINDOW_SIZE=60"

run STUB_CHAIN_ID=1 -- "$SAFE"
expect "another chain fails" 1 "$status" "$err" "serves chain 1; only 314 and 314159"

run STUB_SAFE_CODE=0x -- "$SAFE"
expect "a Safe address without code fails" 1 "$status" "$err" "has no contract code"
expect "a Safe address without code prints no exports" 1 "$status" "${out:-(empty)}" "(empty)"

run STUB_PDP_VERIFIER=0x0000000000000000000000000000000000000000 -- "$SAFE"
expect "a zero dependency address fails" 1 "$status" "$err" "PDP_VERIFIER_PROXY_ADDRESS from upstream's proxy"

run -- 0x1234
expect "a malformed Safe address fails" 1 "$status" "$err" "'0x1234' is not an address"

status=0
err="$(env -u ETH_RPC_URL PATH="$WORK/bin:$PATH" "$here/fwss-deploy-env.sh" "$SAFE" 2>&1 >/dev/null)" || status=$?
expect "a missing ETH_RPC_URL fails" 1 "$status" "$err" "ETH_RPC_URL is not set"

run --
expect "a missing Safe prints the usage" 2 "$status" "$err" "usage: scripts/fwss-deploy-env.sh <owner safe>"

if [ "$failures" -ne 0 ]; then
  echo "$failures case(s) failed" >&2
  exit 1
fi
