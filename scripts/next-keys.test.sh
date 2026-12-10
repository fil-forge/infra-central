#!/usr/bin/env bash
# Tests for next-keys.sh. Each case runs the real script with a stub `aws` that
# records its calls and answers every invoke with bin/response.json, so nothing
# reaches AWS. A bin/function-error file makes the stub report a Lambda error.
#
# Reads files only: no AWS credentials, no network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
failures=0

# new_tree <response> — a scratch directory with the script and a stub aws
# whose Lambda answers every invoke with <response>.
new_tree() {
  local tree
  tree="$(mktemp -d "${TMPDIR:-/tmp}/next-keys-test.XXXXXX")"
  mkdir -p "$tree/scripts" "$tree/bin"
  cp "$here/next-keys.sh" "$tree/scripts/"
  printf '%s\n' "$1" >"$tree/bin/response.json"
  cat >"$tree/scripts/wait-services-stable.sh" <<'EOF'
#!/usr/bin/env bash
echo "wait $*" >>"$(dirname "$0")/../bin/aws-calls"
EOF
  chmod +x "$tree/scripts/wait-services-stable.sh"
  cat >"$tree/bin/aws" <<'EOF'
#!/usr/bin/env bash
bin="$(dirname "$0")"
echo "$*" >>"$bin/aws-calls"
if [ "$1" = ecs ]; then
  [ ! -f "$bin/ecs-error" ] || exit 254
  echo '{}'
  exit 0
fi
for outfile; do :; done
cp "$bin/response.json" "$outfile"
if [ -f "$bin/function-error" ]; then
  echo '{"StatusCode":200,"FunctionError":"Unhandled"}'
else
  echo '{"StatusCode":200}'
fi
EOF
  chmod +x "$tree/bin/aws"
  echo "$tree"
}

# called <name> <tree> <want-substring> — whether a recorded aws or wait call
# contains <want-substring>.
called() {
  if grep -qF -- "$3" "$2/bin/aws-calls" 2>/dev/null; then
    printf 'ok: %s\n' "$1"
  else
    printf 'FAIL: %s\n  no call containing %q in:\n%s\n' "$1" "$3" "$(cat "$2/bin/aws-calls" 2>/dev/null)" >&2
    failures=$((failures + 1))
  fi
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

# confirmed <name> <tree> <want: yes|no> — whether the script sent a confirmed
# invocation.
confirmed() {
  local got=no
  if grep -q '"confirm":true' "$2/bin/aws-calls" 2>/dev/null; then got=yes; fi
  if [ "$got" != "$3" ]; then
    printf 'FAIL: %s\n  want a confirmed invocation: %s, got: %s\n' "$1" "$3" "$got" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

mint_response='{"phase":"mint-next",
  "next_keys_plan":{"stage":"prod","keys":[
    {"secret":"forge-central/prod/signing-service/signing-key-next","address_parameter":"/forge-central/prod/signing-service/signing-key-next.address","current_address":"0xOLD1"}]},
  "next_keys_result":{"stage":"prod","keys":[
    {"secret":"forge-central/prod/signing-service/signing-key-next","address_parameter":"/forge-central/prod/signing-service/signing-key-next.address","current_address":"0xOLD1","next_address":"0xNEW1"}]}}'

promote_response='{"phase":"promote-next",
  "next_keys_plan":{"stage":"prod","keys":[
    {"secret":"forge-central/prod/signing-service/signing-key-next","address_parameter":"/forge-central/prod/signing-service/signing-key-next.address","current_address":"0xOLD1","next_address":"0xNEW1","action":"promote"},
    {"secret":"forge-central/prod/delegator/transactor-key-next","address_parameter":"/forge-central/prod/delegator/transactor-key-next.address","current_address":"0xOLD2","action":"none"}]},
  "next_keys_result":{"stage":"prod","keys":[
    {"secret":"forge-central/prod/signing-service/signing-key-next","address_parameter":"/forge-central/prod/signing-service/signing-key-next.address","current_address":"0xOLD1","next_address":"0xNEW1","action":"promote"},
    {"secret":"forge-central/prod/delegator/transactor-key-next","address_parameter":"/forge-central/prod/delegator/transactor-key-next.address","current_address":"0xOLD2","action":"none"}]}}'

tree="$(new_tree "$mint_response")"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" mint --stage prod --yes 2>&1)" || status=$?
expect "mint invokes the prod Lambda" 0 "$status" "$out" "Lambda: fc-prod-provision"
expect "mint prints each published address" 0 "$status" "$out" "/forge-central/prod/signing-service/signing-key-next.address = 0xNEW1"
confirmed "mint confirms with --yes" "$tree" yes
if ! grep -q '"phase":"mint-next"' "$tree/bin/aws-calls"; then
  echo "FAIL: mint did not invoke the mint-next phase" >&2
  failures=$((failures + 1))
fi

tree="$(new_tree "$mint_response")"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" mint --stage prod 2>&1 <<<"no")" || status=$?
expect "mint stops without the typed word" 1 "$status" "$out" "Aborted; nothing was written."
confirmed "mint does not confirm without the typed word" "$tree" no

tree="$(new_tree "$promote_response")"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" promote --stage prod 2>&1 <<<"promote")" || status=$?
expect "promote shows the plan's addresses" 0 "$status" "$out" "0xOLD1 -> 0xNEW1"
expect "promote marks a wallet with nothing to promote" 0 "$status" "$out" "transactor-key-next (none; left alone)"
confirmed "promote confirms after the typed word" "$tree" yes
called "promote redeploys the signing service" "$tree" "--cluster fc-prod --service fc-prod-signing-service --force-new-deployment"
called "promote redeploys the delegator" "$tree" "--cluster fc-prod --service fc-prod-delegator --force-new-deployment"
called "promote waits for the cluster to settle" "$tree" "wait fc-prod"

tree="$(new_tree "$mint_response")"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" mint --stage prod --yes 2>&1)" || status=$?
if grep -q '^ecs\|^wait' "$tree/bin/aws-calls"; then
  echo "FAIL: mint redeployed services" >&2
  failures=$((failures + 1))
else
  echo "ok: mint redeploys nothing"
fi

tree="$(new_tree "$promote_response")"
touch "$tree/bin/ecs-error"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" promote --stage prod --yes 2>&1)" || status=$?
expect "a failed redeploy says the keys are promoted" 1 "$status" "$out" "the keys are promoted, but fc-prod-signing-service did not redeploy"

tree="$(new_tree '{"errorMessage":"stage prod has no -next keys to promote; mint them with mint-next first"}')"
touch "$tree/bin/function-error"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" promote --stage prod --yes 2>&1)" || status=$?
expect "a Lambda error stops the script with its message" 1 "$status" "$out" "has no -next keys to promote"
confirmed "a Lambda error stops before confirming" "$tree" no

tree="$(new_tree '{"phase":"seed","created":[]}')"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/next-keys.sh" mint --stage prod --yes 2>&1)" || status=$?
expect "a response without a plan is refused" 1 "$status" "$out" "returned no plan for mint-next"
confirmed "a response without a plan stops before confirming" "$tree" no

status=0
out="$("$here/next-keys.sh" rotate 2>&1)" || status=$?
expect "an unknown action is refused" 2 "$status" "$out" "usage:"

[ "$failures" -eq 0 ] || { echo "$failures failed" >&2; exit 1; }
