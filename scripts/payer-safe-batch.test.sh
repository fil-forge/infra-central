#!/usr/bin/env bash
# Tests for payer-safe-batch.sh. Each case runs the real script with a stub
# `cast` that answers from the variables in bin/state, in cast's own output
# format, so nothing reaches the chain.
#
# Reads files only: no network, no Foundry.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
failures=0
SAFE=0x1111111111111111111111111111111111111111

# new_tree <state> — a scratch directory holding a stub cast that answers with
# <state>: shell assignments for CHAIN_ID, BLOCK, BALANCE, APPROVED,
# RATE_ALLOWANCE, LOCKUP_ALLOWANCE, RATE_USAGE, LOCKUP_USAGE, FUNDS,
# LOCKUP_CURRENT, LOCKUP_RATE and SETTLED_AT.
new_tree() {
  local tree
  # The caller reads this through a command substitution, which drops errexit:
  # without the explicit exit, a failed mktemp would run the real cast.
  tree="$(mktemp -d "${TMPDIR:-/tmp}/payer-safe-batch.XXXXXX")" || exit 1
  mkdir -p "$tree/bin" || exit 1
  cat >"$tree/bin/state" <<EOF
CHAIN_ID=314 BLOCK=1000 BALANCE=999000000000 APPROVED=false
RATE_ALLOWANCE=0 LOCKUP_ALLOWANCE=0 RATE_USAGE=0 LOCKUP_USAGE=0
FUNDS=0 LOCKUP_CURRENT=0 LOCKUP_RATE=0 SETTLED_AT=1000
$1
EOF
  cat >"$tree/bin/cast" <<'EOF'
#!/usr/bin/env bash
# shellcheck disable=SC1091
. "$(dirname "$0")/state"
annotated() { for value; do echo "$value [${#value} digits]"; done; }
case "$1 ${3:-}" in
  "to-check-sum-address "*) echo "$2" ;;
  "chain-id "*) echo "$CHAIN_ID" ;;
  "block-number "*) echo "$BLOCK" ;;
  "call balanceOf"*) annotated "$BALANCE" ;;
  "call operatorApprovals"*)
    echo "$APPROVED"
    annotated "$RATE_ALLOWANCE" "$LOCKUP_ALLOWANCE" "$RATE_USAGE" "$LOCKUP_USAGE" 86400 ;;
  "call accounts"*) annotated "$FUNDS" "$LOCKUP_CURRENT" "$LOCKUP_RATE" "$SETTLED_AT" ;;
  *) echo "stub cast: unexpected call: $*" >&2; exit 1 ;;
esac
EOF
  chmod +x "$tree/bin/cast" || exit 1
  echo "$tree"
}

# run <tree> <args...> — run the script in <tree>, writing <tree>/batch.json;
# sets status and out.
run() {
  local tree="$1"
  shift
  status=0
  out="$(cd "$tree" && PATH="$tree/bin:$PATH" "$here/payer-safe-batch.sh" "$@" -o batch.json 2>&1)" || status=$?
}

# expect <name> <want-status> <want-substring> — check the last run.
expect() {
  if [ "$status" != "$2" ] || ! grep -qF -- "$3" <<<"$out"; then
    printf 'FAIL: %s\n  want exit %s and output containing %q\n  got exit %s:\n%s\n' "$1" "$2" "$3" "$status" "$out" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

# expect_batch <name> <tree> <jq filter> <want> — check a value in the batch.
expect_batch() {
  local got
  got="$(jq -c "$3" "$2/batch.json" 2>&1)" || true
  if [ "$got" != "$4" ]; then
    printf 'FAIL: %s\n  want %s\n  got  %s\n' "$1" "$4" "$got" >&2
    failures=$((failures + 1))
  else
    printf 'ok: %s\n' "$1"
  fi
}

SETUP=(setup --deposit 35039 --monthly-cap 4352.74157 --lockup-allowance 21981.5 --from 2027-01-04)

tree="$(new_tree '')"
run "$tree" "${SETUP[@]}"
expect "setup without --safe succeeds" 0 "Wrote batch.json"
expect_batch "setup lists approve, deposit, setOperatorApproval and login" "$tree" \
  '[.transactions[].contractMethod.name]' '["approve","deposit","setOperatorApproval","login"]'
expect_batch "setup without --safe leaves the placeholder in the deposit" "$tree" \
  '.transactions[1].contractInputsValues' \
  '{"token":"0xEB466342C4d449BC9f53A865D5Cb90586f405215","to":"PASTE_THE_SAFE_ADDRESS_HERE","amount":"35039000000"}'
expect_batch "setup approves the deposit in units" "$tree" \
  '.transactions[0].contractInputsValues.amount' '"35039000000"'
expect_batch "setup converts the monthly cap to units per epoch, rounded up" "$tree" \
  '.transactions[2].contractInputsValues' \
  '{"token":"0xEB466342C4d449BC9f53A865D5Cb90586f405215","operator":"0xE1Ee0a4c050db89882Feabffd421085084BbDe4e","approved":"true","rateAllowance":"50379","lockupAllowance":"21981500000","maxLockupPeriod":"86400"}'
expect_batch "setup logs the signing key in for 90 days from --from" "$tree" \
  '.transactions[3].contractInputsValues | [.signer, .expiry, .origin]' \
  '["0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6","1806796800","prod"]'
expect_batch "every transaction leaves the encoding to the Transaction Builder" "$tree" \
  '[.transactions[] | .data, .value] | unique' '[null,"0"]'

run "$tree" setup --deposit 1 --monthly-cap 1 --lockup-allowance 2
expect "setup refuses a deposit below the lockup allowance" 1 "less than the lockup allowance"

invalid_amounts=(0 -1 1.1234567 abc "")
for amount in "${invalid_amounts[@]}"; do
  run "$tree" setup --deposit 5 --monthly-cap "$amount" --lockup-allowance 1
  expect "setup refuses a monthly cap of '$amount'" 1 "--monthly-cap"
done

run "$tree" "${SETUP[@]}" --from 2027-02-30
expect "setup refuses a date that does not exist" 1 "not a valid date"

run "$tree" "${SETUP[@]}" --safe 0x1234
expect "setup refuses a malformed Safe address" 1 "--safe must be an address"

tree="$(new_tree '')"
run "$tree" "${SETUP[@]}" --safe "$SAFE"
expect "setup with --safe succeeds when the Safe is new and funded" 0 "has no FWSS approval yet"
expect_batch "setup with --safe credits the deposit to the Safe" "$tree" \
  '.transactions[1].contractInputsValues.to' "\"$SAFE\""

tree="$(new_tree 'APPROVED=true')"
run "$tree" "${SETUP[@]}" --safe "$SAFE"
expect "setup refuses a Safe that already approved FWSS" 1 "prepare a topup instead"

tree="$(new_tree 'BALANCE=35038999999')"
run "$tree" "${SETUP[@]}" --safe "$SAFE"
expect "setup refuses a Safe holding less than the deposit" 1 "less than the 35039 axlUSDC deposit"

tree="$(new_tree 'CHAIN_ID=314159')"
run "$tree" "${SETUP[@]}" --safe "$SAFE"
expect "setup refuses to read another chain" 1 "not Filecoin mainnet"

# A Safe a month into prod: 30 days of storage at the cap are locked, the
# rate has run 100 epochs since the last settlement, and uploads used 5,000
# axlUSDC of the lockup allowance.
RUNNING='APPROVED=true RATE_ALLOWANCE=50379 LOCKUP_ALLOWANCE=21981000000 RATE_USAGE=50379
LOCKUP_USAGE=4352745600 FUNDS=20000000000 LOCKUP_CURRENT=4352745600 LOCKUP_RATE=50379 SETTLED_AT=900'
TOPUP=(topup --safe "$SAFE" --deposit 5000 --rate-increase 100 --lockup-increase 2000 --from 2027-02-01)

tree="$(new_tree "$RUNNING")"
run "$tree" "${TOPUP[@]}"
expect "topup succeeds on a funded Safe" 0 "Wrote batch.json"
expect "topup counts the lockup accrued since the last settlement" 0 "Locked:            4357.783500"
expect "topup prints the lockup allowance after the increase" 0 "21981.000000 -> 23981.000000"
expect_batch "topup lists approve, deposit, increaseOperatorApproval and login" "$tree" \
  '[.transactions[].contractMethod.name]' '["approve","deposit","increaseOperatorApproval","login"]'
expect_batch "topup converts the increases to units" "$tree" \
  '.transactions[2].contractInputsValues' \
  '{"token":"0xEB466342C4d449BC9f53A865D5Cb90586f405215","operator":"0xE1Ee0a4c050db89882Feabffd421085084BbDe4e","rateAllowanceIncrease":"1158","lockupAllowanceIncrease":"2000000000"}'
expect_batch "topup renews the session key" "$tree" \
  '.transactions[3].contractInputsValues.expiry' '"1809216000"'

run "$tree" topup --deposit 5000 --rate-increase 0 --lockup-increase 0
expect "topup requires --safe" 1 "topup needs --safe"

run "$tree" topup --safe "$SAFE" --deposit 5000 --rate-increase 0 --lockup-increase 0
expect "topup accepts zero increases" 0 "Wrote batch.json"

# Unused allowance after: 21,981 + 10,000 - 4,352.7456 = 27,628.2544. Unlocked
# after: 20,000 + 100 - 4,357.7835 = 15,742.2165.
run "$tree" topup --safe "$SAFE" --deposit 100 --rate-increase 0 --lockup-increase 10000
expect "topup refuses an allowance the funds cannot back" 1 "deposit more or raise the lockup allowance less"

tree="$(new_tree '')"
run "$tree" "${TOPUP[@]}"
expect "topup refuses a Safe that has not approved FWSS" 1 "prepare a setup first"

tree="$(new_tree "$RUNNING
LOCKUP_ALLOWANCE=115792089237316195423570985008687907853269984665640564039457584007913129639935")"
run "$tree" "${TOPUP[@]}"
expect "topup refuses an allowance too large to check" 1 "unexpected on-chain value"

[ "$failures" -eq 0 ] || { echo "$failures failed" >&2; exit 1; }
