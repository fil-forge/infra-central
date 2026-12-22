#!/usr/bin/env bash
# Read the balances of a stage's two wallets, and the Filecoin Pay account of
# the signing key, which is the payer unless the stage pays from a separate
# wallet such as a hardware wallet. A separate payer is not checked here.
#
# The chain endpoint and the contracts come from the stage's platform outputs.
# The addresses come from SSM, where the seed phase publishes them and
# promote-next overwrites them; the platform's wallet_addresses output keeps the
# old ones after a promotion until the seed phase runs again. The payment
# token's symbol and decimals come from the token contract: USDFC has 18,
# axlUSDC has 6.
#
# Usage:
#   scripts/check-prod-wallet-balances.sh [stage]   (default: prod)
#
# Prerequisites:
#   - Foundry's cast, jq, bc, tofu and aws
#   - AWS credentials that can read the stage's Terraform state and its SSM
#     parameters, and
#     terraform/envs/<stage>/platform initialised with `tofu init`
set -euo pipefail

STAGE=${1:-prod}

for tool in cast jq bc tofu aws; do
  command -v "$tool" >/dev/null || { echo "$tool is required." >&2; exit 1; }
done

ROOT=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
PLATFORM="$ROOT/terraform/envs/$STAGE/platform"
[[ -d "$PLATFORM" ]] || { echo "No platform root for stage '$STAGE' at $PLATFORM." >&2; exit 1; }

outputs=$(tofu -chdir="$PLATFORM" output -json)

output() {
  local value
  value=$(jq -r "$1 // empty" <<<"$outputs")
  [[ -n "$value" ]] || { echo "The $STAGE platform outputs have no $1." >&2; exit 1; }
  printf '%s\n' "$value"
}

RPC_URL=$(output .platform.value.chain.rpc_url)
FILECOIN_PAY=$(output .platform.value.chain.contracts.filecoin_pay)
TOKEN=$(output .platform.value.chain.contracts.usdfc_token)
# address <service>/<key> — the address the stage publishes for a wallet.
# Every stage runs in us-east-2.
address() {
  local value
  value=$(aws ssm get-parameter --region us-east-2 \
    --name "/forge-central/$STAGE/$1.address" \
    --query Parameter.Value --output text)
  [[ "$value" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "/forge-central/$STAGE/$1.address holds '$value', not an address." >&2; exit 1; }
  printf '%s\n' "$value"
}

SIGNING_KEY=$(address signing-service/signing-key)
DELEGATOR=$(address delegator/transactor-key)

main() {
  SYMBOL=$(cast call "$TOKEN" 'symbol()(string)' --rpc-url "$RPC_URL" | tr -d '"')
  DECIMALS=$(cast call "$TOKEN" 'decimals()(uint8)' --rpc-url "$RPC_URL")
  DECIMALS=$(strip "$DECIMALS")
  [[ "$DECIMALS" =~ ^[0-9]+$ ]] || { echo "Token $TOKEN reports decimals '$DECIMALS'." >&2; exit 1; }

  printf 'Stage %s, payment token %s (%s, %s decimals)\n' "$STAGE" "$SYMBOL" "$TOKEN" "$DECIMALS"

  wallet "signing key" "$SIGNING_KEY"
  filecoin_pay_account "$SIGNING_KEY"

  wallet "delegator transactor" "$DELEGATOR"
}

wallet() {
  local role=$1 address=$2 fil raw_balance balance
  # Each query is its own assignment: inside printf's arguments a failed cast
  # would print an empty balance and the script would still succeed.
  fil=$(cast balance "$address" --ether --rpc-url "$RPC_URL")
  raw_balance=$(cast call "$TOKEN" 'balanceOf(address)(uint256)' "$address" --rpc-url "$RPC_URL")
  balance=$(token_amount "$raw_balance")

  printf '\n%s: %s\n' "$role" "$address"
  printf '  FIL:    %s\n' "$fil"
  printf '  %s: %s\n' "$SYMBOL" "$balance"
}

# FilecoinPay.accounts(token, owner) returns funds, lockupCurrent, lockupRate and
# lockupLastSettledAt. Lockup grows with the rate between settlements, so the
# free balance printed here can overstate what a withdrawal would get.
filecoin_pay_account() {
  local account funds lockup settled_at free funds_amount lockup_amount free_amount
  account=$(cast call "$FILECOIN_PAY" \
    'accounts(address,address)(uint256,uint256,uint256,uint256)' \
    "$TOKEN" "$1" --rpc-url "$RPC_URL")
  funds=$(strip "$(sed -n 1p <<<"$account")")
  lockup=$(strip "$(sed -n 2p <<<"$account")")
  settled_at=$(strip "$(sed -n 4p <<<"$account")")

  free=$(bc <<<"$funds - $lockup")
  funds_amount=$(token_amount "$funds")
  lockup_amount=$(token_amount "$lockup")
  free_amount=$(token_amount "$free")

  printf '  Filecoin Pay account (%s):\n' "$FILECOIN_PAY"
  printf '    funds:          %s\n' "$funds_amount"
  printf '    lockup:         %s, settled at epoch %s\n' "$lockup_amount" "$settled_at"
  printf '    funds - lockup: %s\n' "$free_amount"
}

# cast appends a scientific-notation annotation to large numbers, "123 [1.23e2]".
strip() {
  printf '%s\n' "${1%% *}"
}

token_amount() {
  local raw
  raw=$(strip "$1")
  if [[ "$raw" == -* ]]; then
    printf -- '-%s\n' "$(cast format-units "${raw#-}" "$DECIMALS")"
  else
    cast format-units "$raw" "$DECIMALS"
  fi
}

main
