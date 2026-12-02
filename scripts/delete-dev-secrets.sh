#!/usr/bin/env bash
# Delete what the dev stage leaves in SSM and Secrets Manager once CI has
# destroyed it.
#
# The provision Lambda wrote the parameters under /forge-central/dev and the
# secrets under forge-central/dev/. They are in no Terraform state, so
# destroy-dev-apps and destroy-dev-platform leave them behind, and the CI role
# may not delete them. Run this once, by hand, after both jobs have passed.
#
# Usage:
#   scripts/delete-dev-secrets.sh             list what would be deleted
#   scripts/delete-dev-secrets.sh --delete    delete it
#
# The parameters include the payer's and the transactor's private keys. Without
# them the funds in the two wallets are lost, so the listing prints both
# addresses: check their balances before running with --delete. Nothing here
# can be undone. Secrets are deleted without a recovery window.
#
# Names and the two addresses are printed. No value of a secret or of any other
# parameter is read.
#
# Prerequisites:
#   - AWS credentials for the nonprod account, with the stage's region set
#   - the aws CLI
set -euo pipefail

PARAMETER_PATH=/forge-central/dev
SECRET_PREFIX=forge-central/dev/
ADDRESS_PARAMETERS=(
  "$PARAMETER_PATH/signing-service/payer-key.address"
  "$PARAMETER_PATH/delegator/transactor-key.address"
)

usage() {
  echo "usage: scripts/delete-dev-secrets.sh [--delete]" >&2
  exit 2
}

delete=false
case "${1-}" in
  "") ;;
  --delete) delete=true ;;
  *) usage ;;
esac
[ $# -le 1 ] || usage

main() {
  local parameters secrets
  parameters=$(list_parameters)
  secrets=$(list_secrets)

  check_names "$PARAMETER_PATH/" "$parameters"
  check_names "$SECRET_PREFIX" "$secrets"

  echo "Account: $(aws sts get-caller-identity --query Account --output text)"
  print_addresses "$parameters"
  print_list "Parameters under $PARAMETER_PATH" "$parameters"
  print_list "Secrets under $SECRET_PREFIX" "$secrets"

  if [ "$delete" != true ]; then
    echo
    echo "Nothing was deleted. Check the wallets' balances, then run with --delete."
    return
  fi

  delete_parameters "$parameters"
  delete_secrets "$secrets"
  echo
  echo "Deleted $(count "$parameters") parameter(s) and $(count "$secrets") secret(s)."
}

# One name per line. The CLI follows the pagination itself.
list_parameters() {
  aws ssm get-parameters-by-path --path "$PARAMETER_PATH" --recursive \
    --query 'Parameters[].Name' --output text | tr '\t' '\n' | sed '/^$/d'
}

list_secrets() {
  aws secretsmanager list-secrets --filters "Key=name,Values=$SECRET_PREFIX" \
    --query 'SecretList[].Name' --output text | tr '\t' '\n' | sed '/^$/d'
}

# Fail before anything is deleted if a listing returned a name outside dev.
check_names() {
  local prefix="$1" names="$2" name
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    case "$name" in
      "$prefix"*) ;;
      *) echo "ERROR: '$name' is outside $prefix; refusing to continue" >&2; exit 1 ;;
    esac
  done <<<"$names"
}

print_addresses() {
  local parameters="$1" name
  echo
  echo "Wallet addresses:"
  for name in "${ADDRESS_PARAMETERS[@]}"; do
    if grep -qxF "$name" <<<"$parameters"; then
      echo "  $name = $(aws ssm get-parameter --name "$name" --query Parameter.Value --output text)"
    else
      echo "  $name is not set"
    fi
  done
}

print_list() {
  local title="$1" names="$2"
  echo
  echo "$title: $(count "$names")"
  local name
  while IFS= read -r name; do
    [ -z "$name" ] || echo "  $name"
  done <<<"$names"
}

count() {
  if [ -z "$1" ]; then echo 0; else wc -l <<<"$1" | tr -d ' '; fi
}

# DeleteParameters takes at most ten names per call.
delete_parameters() {
  local names="$1"
  [ -n "$names" ] || return 0
  xargs -n 10 aws ssm delete-parameters --query 'DeletedParameters' --output text --names <<<"$names" >/dev/null
}

# A secret with a DR replica cannot be deleted until the replica is removed,
# and list-secrets does not report replicas, so each secret is asked.
delete_secrets() {
  local names="$1" name regions
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    regions=$(aws secretsmanager describe-secret --secret-id "$name" \
      --query 'ReplicationStatus[].Region' --output text)
    if [ -n "$regions" ] && [ "$regions" != None ]; then
      # Unquoted on purpose: one argument per region.
      # shellcheck disable=SC2086
      aws secretsmanager remove-regions-from-replication --secret-id "$name" \
        --remove-replica-regions $regions >/dev/null
    fi
    aws secretsmanager delete-secret --secret-id "$name" \
      --force-delete-without-recovery >/dev/null
  done <<<"$names"
}

main
