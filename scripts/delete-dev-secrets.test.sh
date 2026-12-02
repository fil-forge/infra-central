#!/usr/bin/env bash
# Tests for delete-dev-secrets.sh. Each case runs the real script with a stub
# `aws` that answers the listings from files and records every call, so nothing
# reaches AWS.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
failures=0

# new_stub <parameters> <secrets> — a directory holding a stub aws. The two
# arguments are the names the listings return, tab-separated as the CLI's text
# output is. The secret named forge-central/dev/replicated has one DR replica.
new_stub() {
  local dir
  dir="$(mktemp -d)"
  printf '%s\n' "$1" >"$dir/parameters"
  printf '%s\n' "$2" >"$dir/secrets"
  cat >"$dir/aws" <<'EOF'
#!/usr/bin/env bash
dir="$(dirname "$0")"
echo "$*" >>"$dir/calls"
case "$1 $2" in
  "sts get-caller-identity") echo 000000000000 ;;
  "ssm get-parameters-by-path") cat "$dir/parameters" ;;
  "ssm get-parameter") echo 0xADDRESS ;;
  "secretsmanager list-secrets") cat "$dir/secrets" ;;
  "secretsmanager describe-secret")
    case "$*" in
      *forge-central/dev/replicated*) echo us-west-2 ;;
      *) echo None ;;
    esac ;;
esac
EOF
  chmod +x "$dir/aws"
  : >"$dir/calls"
  echo "$dir"
}

# run <stub> [args] — sets status and output.
run() {
  local stub="$1"
  shift
  set +e
  output="$(PATH="$stub:$PATH" "$here/delete-dev-secrets.sh" "$@" 2>&1)"
  status=$?
  set -e
}

# The calls that change something, sorted, one per line.
writes() {
  grep -E '^(ssm delete-|secretsmanager (delete-|remove-))' "$1/calls" | sort || true
}

check() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    printf 'ok: %s\n' "$name"
  else
    printf 'FAIL: %s\n  want:\n%s\n  got:\n%s\n' "$name" "$want" "$got" >&2
    failures=$((failures + 1))
  fi
}

payer=/forge-central/dev/signing-service/payer-key.address
parameters="$(printf '%s\t%s' "$payer" /forge-central/dev/hilt/partner-key)"
secrets="$(printf '%s\t%s' forge-central/dev/plain forge-central/dev/replicated)"

stub="$(new_stub "$parameters" "$secrets")"
run "$stub"
check "a listing exits 0" 0 "$status"
check "a listing deletes nothing" "" "$(writes "$stub")"
check "a listing prints the payer's address" "  $payer = 0xADDRESS" "$(grep -F "$payer =" <<<"$output")"
check "a listing reads no value but the address" "ssm get-parameter --name $payer --query Parameter.Value --output text" \
  "$(grep '^ssm get-parameter ' "$stub/calls")"

stub="$(new_stub "$parameters" "$secrets")"
run "$stub" --delete
check "--delete exits 0" 0 "$status"
check "--delete removes the parameters, the replica and the secrets" \
  "secretsmanager delete-secret --secret-id forge-central/dev/plain --force-delete-without-recovery
secretsmanager delete-secret --secret-id forge-central/dev/replicated --force-delete-without-recovery
secretsmanager remove-regions-from-replication --secret-id forge-central/dev/replicated --remove-replica-regions us-west-2
ssm delete-parameters --query DeletedParameters --output text --names $payer /forge-central/dev/hilt/partner-key" \
  "$(writes "$stub")"

stub="$(new_stub "" "")"
run "$stub" --delete
check "--delete with nothing left exits 0" 0 "$status"
check "--delete with nothing left deletes nothing" "" "$(writes "$stub")"

rejected_listings=(
  "/forge-central/staging/hilt/partner-key|"
  "/forge-central/dev-2/hilt/partner-key|"
  "|forge-central/staging/plain"
)
for listing in "${rejected_listings[@]}"; do
  stub="$(new_stub "${listing%%|*}" "${listing##*|}")"
  run "$stub" --delete
  check "--delete refuses the listing '$listing'" "1 and no writes" "$status and no writes$(writes "$stub")"
done

for arguments in "--force" "--delete extra"; do
  stub="$(new_stub "$parameters" "$secrets")"
  # shellcheck disable=SC2086
  run "$stub" $arguments
  check "the arguments '$arguments' are a usage error" "2 and no writes" "$status and no writes$(writes "$stub")"
done

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
