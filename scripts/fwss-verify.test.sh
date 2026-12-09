#!/usr/bin/env bash
# Tests for scripts/fwss-verify.sh. Each case runs the real script in a scratch
# copy of the repo layout, with a stub fwss-checkout.sh beside it and a stub
# josuke first on PATH that records its arguments and ETH_RPC_URL. Nothing
# reaches the network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fwss-verify-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd)"
trap 'rm -rf "$WORK"' EXIT
failures=0

# new_tree <stage tfvars body> — a scratch repo with the script under test, a
# stub checkout script that fails when STUB_CHECKOUT_FAILS is set, and a stub
# josuke that fails the subcommand named in STUB_JOSUKE_FAILS.
new_tree() {
  local tree
  tree="$(mktemp -d "$WORK/tree.XXXXXX")"
  mkdir -p "$tree/scripts" "$tree/bin" "$tree/fwss" "$tree/checkout/service_contracts" \
    "$tree/terraform/envs/any-stage/platform"
  cp "$here/fwss-verify.sh" "$tree/scripts/"
  cat >"$tree/scripts/fwss-checkout.sh" <<EOF
#!/usr/bin/env bash
[ -z "\${STUB_CHECKOUT_FAILS-}" ] || { echo "ERROR: stub checkout failed" >&2; exit 1; }
echo "cd $tree/checkout/service_contracts"
echo "export JOSUKE_LEDGER=$tree/fwss/josuke.json"
EOF
  cat >"$tree/bin/josuke" <<'EOF'
#!/usr/bin/env bash
echo "$* ETH_RPC_URL=$ETH_RPC_URL cwd=$PWD" >>"$(dirname "$0")/josuke-calls"
[ "${STUB_JOSUKE_FAILS-}" != "$1" ] || exit 1
EOF
  chmod +x "$tree/scripts/fwss-checkout.sh" "$tree/bin/josuke"
  printf '%s\n' "$1" >"$tree/terraform/envs/any-stage/platform/terraform.tfvars"
  echo "$tree"
}

# run <tree> <args...> — run the script with the tree's stubs first on PATH,
# capturing stdout and stderr in $out and the exit code in $status.
run() {
  local tree="$1"
  shift
  status=0
  out="$(PATH="$tree/bin:$PATH" "$tree/scripts/fwss-verify.sh" "$@" 2>&1)" || status=$?
}

calls() { cat "$1/bin/josuke-calls" 2>/dev/null || true; }

# expect <name> <want-status> <got-status> <output> <want-substring>
expect() {
  if [ "$2" != "$3" ] || ! grep -qF -- "$5" <<<"$4"; then
    printf 'FAIL: %s\n  want exit %s and output containing %q\n  got exit %s:\n%s\n' "$1" "$2" "$5" "$3" "$4" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

chain='chain = {
  rpc_url  = "https://rpc.example/v1"
  chain_id = 314159
}'

tree="$(new_tree "$chain")"
run "$tree" any-stage "$WORK/clone"
expect "josuke verify runs with the stage's rpc_url from service_contracts" 0 "$status" "$(calls "$tree")" \
  "verify -f $tree/fwss/josuke.json ETH_RPC_URL=https://rpc.example/v1 cwd=$tree/checkout/service_contracts"
expect "josuke check runs after verify" 0 "$status" "$(calls "$tree" | sed -n 2p)" \
  "check -f $tree/fwss/josuke.json ETH_RPC_URL=https://rpc.example/v1"

tree="$(new_tree "$chain")"
run "$tree" other-stage "$WORK/clone"
expect "an unknown stage fails" 1 "$status" "$out" "no such stage 'other-stage'"

tree="$(new_tree 'chain = { chain_id = 314159 }')"
run "$tree" any-stage "$WORK/clone"
expect "a tfvars without rpc_url fails" 1 "$status" "$out" "sets no chain.rpc_url"

tree="$(new_tree "$chain
rpc_url = \"https://other.example\"")"
run "$tree" any-stage "$WORK/clone"
expect "a tfvars with two rpc_url lines fails" 1 "$status" "$out" "more than once"

tree="$(new_tree "$chain")"
status=0
out="$(STUB_CHECKOUT_FAILS=1 PATH="$tree/bin:$PATH" "$tree/scripts/fwss-verify.sh" any-stage "$WORK/clone" 2>&1)" \
  || status=$?
expect "a failed checkout fails" 1 "$status" "$out" "stub checkout failed"
expect "a failed checkout runs no josuke" 0 "$(calls "$tree" | wc -l | tr -d ' ')" "" ""

tree="$(new_tree "$chain")"
status=0
out="$(STUB_JOSUKE_FAILS=verify PATH="$tree/bin:$PATH" "$tree/scripts/fwss-verify.sh" any-stage "$WORK/clone" 2>&1)" \
  || status=$?
expect "a failed josuke verify fails" 1 "$status" "" ""
expect "a failed josuke verify skips josuke check" 1 "$(calls "$tree" | wc -l | tr -d ' ')" "" ""

tree="$(new_tree "$chain")"
run "$tree" any-stage
expect "a missing <dir> prints the usage" 2 "$status" "$out" "usage: scripts/fwss-verify.sh <stage> <dir>"

if [ "$failures" -ne 0 ]; then
  echo "$failures case(s) failed" >&2
  exit 1
fi
