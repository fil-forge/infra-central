#!/usr/bin/env bash
# Tests for fund-payer.sh. Each case runs the real script with a stub `aws`
# that records its calls and answers every invoke with bin/response.json, so
# nothing reaches AWS.
#
# Reads files only: no AWS credentials, no network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
failures=0

# new_tree <plan> — a scratch directory with the script and a stub aws whose
# Lambda answers every invoke with <plan>.
new_tree() {
  local tree
  tree="$(mktemp -d)"
  mkdir -p "$tree/scripts" "$tree/bin"
  cp "$here/fund-payer.sh" "$tree/scripts/"
  printf '%s\n' "$1" >"$tree/bin/response.json"
  cat >"$tree/bin/aws" <<'EOF'
#!/usr/bin/env bash
bin="$(dirname "$0")"
echo "$*" >>"$bin/aws-calls"
for outfile; do :; done
cp "$bin/response.json" "$outfile"
echo '{"StatusCode":200}'
EOF
  chmod +x "$tree/bin/aws"
  echo "$tree"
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

# A Lambda image from before payment tokens plans USDFC under the old field
# names and never echoes a token.
tree="$(new_tree '{"phase":"fund","fund_plan":{"payer":"0x01","chain_id":314159,"wallet_balance_usdfc":"5","account_funds_usdfc":"0","actions":["deposit 3 USDFC"]}}')"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/fund-payer.sh" --stage any-stage --token ausdc --yes 2>&1)" || status=$?
expect "fund stops when the Lambda predates payment tokens" 1 "$status" "$out" "image predates payment tokens"
if grep -q '"confirm":true' "$tree/bin/aws-calls"; then
  echo "FAIL: fund confirmed with a Lambda that predates payment tokens" >&2
  failures=$((failures + 1))
fi

# The same image still funds USDFC, the token it plans for: the default run
# goes through and prints the balances from the old field names.
tree="$(new_tree '{"phase":"fund","fund_plan":{"payer":"0x01","chain_id":314159,"wallet_balance_usdfc":"5","account_funds_usdfc":"0","actions":["deposit 3 USDFC"]},"fund_result":{"transactions":[],"account_funds_after_usdfc":"3"}}')"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/fund-payer.sh" --stage any-stage --yes 2>&1)" || status=$?
expect "USDFC funding works with a Lambda that predates payment tokens" 0 "$status" "$out" "Wallet balance: 5 USDFC"
expect "USDFC funding reports the old result field" 0 "$status" "$out" "FilecoinPay account funds now: 3 USDFC"
if ! grep -q '"confirm":true' "$tree/bin/aws-calls"; then
  echo "FAIL: USDFC funding did not confirm with a Lambda that predates payment tokens" >&2
  failures=$((failures + 1))
fi

[ "$failures" -eq 0 ] || { echo "$failures failed" >&2; exit 1; }
