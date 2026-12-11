#!/usr/bin/env bash
# Prepare a Safe Transaction Builder batch for prod's mainnet payer, the file
# the Forge Eng Team attaches to its request to the payer wallet owner.
# docs/mainnet-payer.md describes both sides of the exchange.
#
# Both batches hold four transactions: approve axlUSDC for FilecoinPay, deposit
# it into the Safe's FilecoinPay account, set or raise Forge's FWSS operator
# caps, and log Forge's signing key in to SessionKeyRegistry until the expiry.
# Every transaction carries named arguments, so the Safe shows each value and
# the payer wallet owner can change an amount in the file.
#
# Usage:
#   scripts/payer-safe-batch.sh setup --deposit 35039 --monthly-cap 4352.75 \
#     --lockup-allowance 21981 [--safe 0x...] [options]
#   scripts/payer-safe-batch.sh topup --safe 0x... --deposit 4500 \
#     --rate-increase 0 --lockup-increase 1800 [options]
#
# Amounts are in axlUSDC, with up to 6 decimals. --monthly-cap and
# --rate-increase are axlUSDC per 30 days; the batch carries them as units per
# epoch, rounded up.
#
# setup, the first run, sets the operator approval with setOperatorApproval:
#   --deposit           axlUSDC to deposit
#   --monthly-cap       the most FWSS may charge per 30 days (rate allowance)
#   --lockup-allowance  the most FWSS may lock up, plus every upload fee
#   --safe              the payer Safe's address; without it the deposit holds
#                       PASTE_THE_SAFE_ADDRESS_HERE and the chain is not read
#
# topup, every run after that, raises the caps with increaseOperatorApproval:
#   --safe              the payer Safe's address (required)
#   --deposit           axlUSDC to deposit
#   --rate-increase     axlUSDC per 30 days to add to the rate allowance
#   --lockup-increase   axlUSDC to add to the lockup allowance
#
# Both:
#   --expiry-days       days the session key stays valid      (default: 90)
#   --from              YYYY-MM-DD the expiry counts from     (default: now)
#   -o, --output        the batch file  (default: forge-prod-<command>.json)
#
# With --safe, the script reads the Safe's state over ETH_RPC_URL (default: the
# public Glif endpoint) with read-only `cast call`, and refuses a batch that
# cannot work: setup when the Safe already approved FWSS or holds less axlUSDC
# than the deposit, topup when FWSS is not approved yet or the unused lockup
# allowance would exceed the funds not locked.
#
# Prerequisites: jq; with --safe also cast (https://getfoundry.sh).
set -euo pipefail

AXLUSDC=0xEB466342C4d449BC9f53A865D5Cb90586f405215
FILECOIN_PAY=0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa
SESSION_KEY_REGISTRY=0x74FD50525A958aF5d484601E252271f9625231aB
FWSS=0xE1Ee0a4c050db89882Feabffd421085084BbDe4e
SIGNING_KEY=0xEe6ca2269beD33c6BFb8234E683C9C3abe910CE6
# CreateDataSet, AddPieces and SchedulePieceRemovals in FWSS 1.7.0.
PERMISSIONS='[0x25ebf20299107c91b4624d5bac3a16d32cabf0db23b450ee09ab7732983b1dc9,0x954bdc254591a7eab1b73f03842464d9283a08352772737094d710a4428fd183,0x5415701e313bb627e755b16924727217bb356574fe20e7061442c200b0822b22]'
FILECOIN_MAINNET_CHAIN_ID=314
EPOCHS_PER_30_DAYS=86400
SAFE_PLACEHOLDER=PASTE_THE_SAFE_ADDRESS_HERE
export ETH_RPC_URL="${ETH_RPC_URL:-https://api.node.glif.io/rpc/v1}"

main() {
  [ $# -gt 0 ] || usage_error "name a command: setup or topup"
  local command="$1"
  shift
  case "$command" in
    setup | topup) ;;
    -h | --help) print_help; exit 0 ;;
    *) usage_error "unknown command: $command" ;;
  esac

  local safe="" deposit="" monthly_cap="" lockup_allowance="" rate_increase="" lockup_increase=""
  local expiry_days=90 from="" output="forge-prod-$command.json"
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || [ "$1" = -h ] || [ "$1" = --help ] || usage_error "$1 needs a value"
    case "$1" in
      --safe) safe="$2" ;;
      --deposit) deposit="$2" ;;
      --monthly-cap) monthly_cap="$2" ;;
      --lockup-allowance) lockup_allowance="$2" ;;
      --rate-increase) rate_increase="$2" ;;
      --lockup-increase) lockup_increase="$2" ;;
      --expiry-days) expiry_days="$2" ;;
      --from) from="$2" ;;
      -o | --output) output="$2" ;;
      -h | --help) print_help; exit 0 ;;
      *) usage_error "unknown option: $1" ;;
    esac
    shift 2
  done

  command -v jq >/dev/null || fail "jq not found in PATH"
  [[ "$expiry_days" =~ ^[1-9][0-9]*$ ]] || fail "--expiry-days must be a whole number of days, got '$expiry_days'"
  local expiry
  expiry="$(expiry_time "$from" "$expiry_days")"

  if [ -n "$safe" ]; then
    command -v cast >/dev/null || fail "cast not found in PATH; it reads the Safe's state (https://getfoundry.sh)"
    [[ "$safe" =~ ^0x[0-9a-fA-F]{40}$ ]] || fail "--safe must be an address, got '$safe'"
    safe="$(cast to-check-sum-address "$safe")"
    check_chain
  fi

  if [ "$command" = setup ]; then
    prepare_setup "$safe" "$deposit" "$monthly_cap" "$lockup_allowance" "$expiry" "$output"
  else
    [ -n "$safe" ] || fail "topup needs --safe: the top-up reads and credits the Safe's FilecoinPay account"
    prepare_topup "$safe" "$deposit" "$rate_increase" "$lockup_increase" "$expiry" "$output"
  fi
}

prepare_setup() {
  local safe="$1" deposit="$2" monthly_cap="$3" lockup_allowance="$4" expiry="$5" output="$6"
  local deposit_units cap_units rate_units lockup_units
  deposit_units="$(positive_units --deposit "$deposit")"
  cap_units="$(positive_units --monthly-cap "$monthly_cap")"
  rate_units="$(per_epoch "$cap_units")"
  lockup_units="$(positive_units --lockup-allowance "$lockup_allowance")"
  [ "$deposit_units" -ge "$lockup_units" ] ||
    fail "the deposit ($deposit axlUSDC) is less than the lockup allowance ($lockup_allowance axlUSDC) it has to back"

  if [ -n "$safe" ]; then
    local approval balance
    approval="$(read_call "$FILECOIN_PAY" \
      'operatorApprovals(address,address,address)(bool,uint256,uint256,uint256,uint256,uint256)' \
      "$AXLUSDC" "$safe" "$FWSS")"
    [ "$(line 1 "$approval")" = false ] ||
      fail "$safe already approved FWSS; setOperatorApproval would overwrite its caps and usage, so prepare a topup instead"
    balance="$(read_call "$AXLUSDC" 'balanceOf(address)(uint256)' "$safe")"
    balance="$(checked_number "$balance")"
    [ "$balance" -ge "$deposit_units" ] ||
      fail "$safe holds $(axlusdc "$balance") axlUSDC, less than the $deposit axlUSDC deposit"
    echo "Safe $safe holds $(axlusdc "$balance") axlUSDC and has no FWSS approval yet." >&2
  else
    safe="$SAFE_PLACEHOLDER"
    echo "WARNING: no --safe, so the deposit holds $SAFE_PLACEHOLDER and the Safe's state was not checked." >&2
  fi

  local approval_tx
  approval_tx="$(jq -n --arg token "$AXLUSDC" --arg operator "$FWSS" \
    --arg rate "$rate_units" --arg lockup "$lockup_units" --arg period "$EPOCHS_PER_30_DAYS" \
    '{name: "setOperatorApproval",
      inputs: [["contract IERC20", "token", "address"], ["address", "operator", "address"],
        ["bool", "approved", "bool"], ["uint256", "rateAllowance", "uint256"],
        ["uint256", "lockupAllowance", "uint256"], ["uint256", "maxLockupPeriod", "uint256"]],
      values: {token: $token, operator: $operator, approved: "true", rateAllowance: $rate,
        lockupAllowance: $lockup, maxLockupPeriod: $period}}')"
  write_batch "Forge prod payer setup" "$safe" "$deposit_units" "$approval_tx" "$expiry" "$output"

  cat >&2 <<EOF

Wrote $output: the first setup of the prod payer.
  Safe:              $safe
  Deposit:           $(axlusdc "$deposit_units") axlUSDC ($deposit_units units)
  Rate allowance:    $rate_units units per epoch, $(axlusdc $((rate_units * EPOCHS_PER_30_DAYS))) axlUSDC per 30 days
  Lockup allowance:  $(axlusdc "$lockup_units") axlUSDC ($lockup_units units)
  Max lockup period: $EPOCHS_PER_30_DAYS epochs (30 days)
  Session key:       $SIGNING_KEY until $(utc_date "$expiry") ($expiry)
EOF
}

prepare_topup() {
  local safe="$1" deposit="$2" rate_increase="$3" lockup_increase="$4" expiry="$5" output="$6"
  local deposit_units increase_units rate_units lockup_units
  deposit_units="$(positive_units --deposit "$deposit")"
  increase_units="$(units --rate-increase "$rate_increase")"
  rate_units="$(per_epoch "$increase_units")"
  lockup_units="$(units --lockup-increase "$lockup_increase")"

  local approval account epoch balance
  approval="$(read_call "$FILECOIN_PAY" \
    'operatorApprovals(address,address,address)(bool,uint256,uint256,uint256,uint256,uint256)' \
    "$AXLUSDC" "$safe" "$FWSS")"
  [ "$(line 1 "$approval")" = true ] ||
    fail "$safe has not approved FWSS; increaseOperatorApproval would revert, so prepare a setup first"
  account="$(read_call "$FILECOIN_PAY" 'accounts(address,address)(uint256,uint256,uint256,uint256)' "$AXLUSDC" "$safe")"
  epoch="$(cast block-number)" || fail "cannot read the block number from $ETH_RPC_URL"
  epoch="$(checked_number "$epoch")"
  balance="$(read_call "$AXLUSDC" 'balanceOf(address)(uint256)' "$safe")"
  balance="$(checked_number "$balance")"

  local rate_allowance lockup_allowance rate_usage lockup_usage
  rate_allowance="$(line 2 "$approval")"
  rate_allowance="$(checked_number "$rate_allowance")"
  lockup_allowance="$(line 3 "$approval")"
  lockup_allowance="$(checked_number "$lockup_allowance")"
  rate_usage="$(line 4 "$approval")"
  rate_usage="$(checked_number "$rate_usage")"
  lockup_usage="$(line 5 "$approval")"
  lockup_usage="$(checked_number "$lockup_usage")"
  local funds lockup_current lockup_rate settled_at locked
  funds="$(line 1 "$account")"
  funds="$(checked_number "$funds")"
  lockup_current="$(line 2 "$account")"
  lockup_current="$(checked_number "$lockup_current")"
  lockup_rate="$(line 3 "$account")"
  lockup_rate="$(checked_number "$lockup_rate")"
  settled_at="$(line 4 "$account")"
  settled_at="$(checked_number "$settled_at")"
  # FilecoinPay settles lockup lazily: the rate keeps locking funds every epoch
  # since the last settlement.
  locked=$((lockup_current + lockup_rate * (epoch > settled_at ? epoch - settled_at : 0)))

  local funds_after unlocked_after rate_after lockup_after unused_after
  funds_after=$((funds + deposit_units))
  unlocked_after=$((funds_after - locked))
  rate_after=$((rate_allowance + rate_units))
  lockup_after=$((lockup_allowance + lockup_units))
  unused_after=$((lockup_after - lockup_usage))

  cat >&2 <<EOF
FilecoinPay state of $safe at epoch $epoch, now and after the top-up:
  Wallet axlUSDC:    $(axlusdc "$balance")
  Account funds:     $(axlusdc "$funds") -> $(axlusdc "$funds_after")
  Locked:            $(axlusdc "$locked")
  Rate allowance:    $rate_allowance -> $rate_after units per epoch ($rate_usage in use)
  Lockup allowance:  $(axlusdc "$lockup_allowance") -> $(axlusdc "$lockup_after") ($(axlusdc "$lockup_usage") in use)
EOF
  [ "$balance" -ge "$deposit_units" ] ||
    echo "WARNING: the Safe holds less axlUSDC than the deposit; the batch reverts unless it is funded before signing." >&2
  [ "$unused_after" -le "$unlocked_after" ] ||
    fail "after the top-up FWSS could lock $(axlusdc "$unused_after") axlUSDC more, but only $(axlusdc "$unlocked_after") would be unlocked; deposit more or raise the lockup allowance less"

  local increase_tx
  increase_tx="$(jq -n --arg token "$AXLUSDC" --arg operator "$FWSS" \
    --arg rate "$rate_units" --arg lockup "$lockup_units" \
    '{name: "increaseOperatorApproval",
      inputs: [["contract IERC20", "token", "address"], ["address", "operator", "address"],
        ["uint256", "rateAllowanceIncrease", "uint256"], ["uint256", "lockupAllowanceIncrease", "uint256"]],
      values: {token: $token, operator: $operator, rateAllowanceIncrease: $rate,
        lockupAllowanceIncrease: $lockup}}')"
  write_batch "Forge prod payer top-up" "$safe" "$deposit_units" "$increase_tx" "$expiry" "$output"

  cat >&2 <<EOF

Wrote $output: a top-up of the prod payer.
  Safe:              $safe
  Deposit:           $(axlusdc "$deposit_units") axlUSDC ($deposit_units units)
  Rate increase:     $rate_units units per epoch, $(axlusdc $((rate_units * EPOCHS_PER_30_DAYS))) axlUSDC per 30 days
  Lockup increase:   $(axlusdc "$lockup_units") axlUSDC ($lockup_units units)
  Session key:       $SIGNING_KEY until $(utc_date "$expiry") ($expiry)
EOF
}

# write_batch <name> <safe> <deposit units> <operator tx> <expiry> <file> —
# the four transactions, with the operator call (setOperatorApproval or
# increaseOperatorApproval) third. The Transaction Builder encodes each one
# from contractMethod and contractInputsValues when it imports the file.
write_batch() {
  local name="$1" safe="$2" deposit_units="$3" operator_tx="$4" expiry="$5" output="$6"
  jq -n --arg name "$name" --arg safe "$safe" --arg deposit "$deposit_units" \
    --argjson operator "$operator_tx" --arg expiry "$expiry" \
    --arg axlusdc "$AXLUSDC" --arg pay "$FILECOIN_PAY" --arg registry "$SESSION_KEY_REGISTRY" \
    --arg signer "$SIGNING_KEY" --arg permissions "$PERMISSIONS" '
    def method($name; $payable; $inputs):
      {name: $name, payable: $payable,
        inputs: [$inputs[] | {internalType: .[0], name: .[1], type: .[2]}]};
    def call($to; $name; $payable; $inputs; $values):
      {to: $to, value: "0", data: null,
        contractMethod: method($name; $payable; $inputs), contractInputsValues: $values};
    {version: "1.0", chainId: "314", createdAt: (now * 1000 | floor),
      meta: {name: $name,
        description: ("Session key valid until " + ($expiry | tonumber | todate))},
      transactions: [
        call($axlusdc; "approve"; false;
          [["address", "spender", "address"], ["uint256", "amount", "uint256"]];
          {spender: $pay, amount: $deposit}),
        call($pay; "deposit"; true;
          [["contract IERC20", "token", "address"], ["address", "to", "address"],
            ["uint256", "amount", "uint256"]];
          {token: $axlusdc, to: $safe, amount: $deposit}),
        call($pay; $operator.name; false; $operator.inputs; $operator.values),
        call($registry; "login"; false;
          [["address", "signer", "address"], ["uint256", "expiry", "uint256"],
            ["bytes32[]", "permissions", "bytes32[]"], ["string", "origin", "string"]];
          {signer: $signer, expiry: $expiry, permissions: $permissions, origin: "prod"})]}' >"$output"
}

# check_chain — refuse to read state from anything but Filecoin mainnet.
check_chain() {
  local chain
  chain="$(cast chain-id)" || fail "cannot reach $ETH_RPC_URL"
  [ "$chain" = "$FILECOIN_MAINNET_CHAIN_ID" ] ||
    fail "$ETH_RPC_URL serves chain $chain, not Filecoin mainnet ($FILECOIN_MAINNET_CHAIN_ID)"
}

# read_call <to> <signature> <args...> — a read-only call, one value per line
# with cast's "[3.5e10]" annotations removed.
read_call() {
  local out
  out="$(cast call "$@")" || fail "cast call $2 on $1 failed"
  awk '{print $1}' <<<"$out"
}

# line <n> <text> — the nth line of text.
line() {
  sed -n "$1p" <<<"$2"
}

# checked_number <value> — a whole number small enough for shell arithmetic.
# Allowances set to "unlimited" are far larger; such a Safe needs a human look.
checked_number() {
  [[ "$1" =~ ^[0-9]{1,18}$ ]] || fail "unexpected on-chain value '$1': not a whole number below 10^18"
  echo "$((10#$1))"
}

# units <flag> <axlUSDC> — the amount in units of 0.000001 axlUSDC.
units() {
  local flag="$1" amount="$2"
  [ -n "$amount" ] || fail "$flag is required"
  [[ "$amount" =~ ^([0-9]{1,12})(\.([0-9]{1,6}))?$ ]] ||
    fail "$flag must be an axlUSDC amount with up to 6 decimals, got '$amount'"
  local whole="${BASH_REMATCH[1]}" fraction="${BASH_REMATCH[3]}000000"
  echo $((10#$whole * 1000000 + 10#${fraction:0:6}))
}

# positive_units <flag> <axlUSDC> — units, refusing zero.
positive_units() {
  local value
  # Bash does not carry errexit into command substitutions, so a failed units
  # call has to stop this one explicitly.
  value="$(units "$1" "$2")" || exit 1
  [ "$value" -gt 0 ] || fail "$1 must be more than 0"
  echo "$value"
}

# per_epoch <units per 30 days> — units per epoch, rounded up so the cap is
# never below the amount asked for.
per_epoch() {
  echo $((($1 + EPOCHS_PER_30_DAYS - 1) / EPOCHS_PER_30_DAYS))
}

# axlusdc <units> — the amount in axlUSDC with all 6 decimals.
axlusdc() {
  printf '%d.%06d' $(($1 / 1000000)) $(($1 % 1000000))
}

# expiry_time <YYYY-MM-DD or empty> <days> — Unix time <days> after midnight UTC
# on the date, or after now. jq does the date arithmetic the same way on macOS
# and Linux.
expiry_time() {
  local from="$1" days="$2"
  if [ -z "$from" ]; then
    jq -n --argjson days "$days" 'now + $days * 86400 | floor'
  else
    [[ "$from" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || fail "--from must be YYYY-MM-DD, got '$from'"
    # fromdateiso8601 rolls 2027-02-30 over into March; the round trip catches it.
    jq -n --arg from "$from" --argjson days "$days" \
      '($from + "T00:00:00Z" | fromdateiso8601) as $start
       | if ($start | todate | .[0:10]) == $from then $start + $days * 86400 else error end' 2>/dev/null ||
      fail "--from is not a valid date: '$from'"
  fi
}

utc_date() {
  jq -nr --argjson t "$1" '$t | todate'
}

print_help() {
  sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

usage_error() {
  echo "ERROR: $1 (see --help)" >&2
  exit 2
}

fail() {
  echo "ERROR: $1" >&2
  exit 1
}

main "$@"
