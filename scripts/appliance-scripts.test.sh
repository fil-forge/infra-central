#!/usr/bin/env bash
# Tests for the scripts that read `appliances` from the platform tfvars:
# mint-appliance-credentials.sh and check-appliance-regions.sh. Each case runs
# the real script in a scratch copy of the repo layout, with a stub `aws` that
# records its calls and fails, so nothing reaches AWS. A case that needs the
# Lambda to answer writes bin/response.json, which the stub returns as the
# payload, and bin/invoke.json, which it prints as the invoke result.
#
# Reads files only: no AWS credentials, no network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
failures=0

# new_tree — a scratch repo with the scripts under test and a stub aws.
new_tree() {
  local tree
  tree="$(mktemp -d)"
  mkdir -p "$tree/scripts/lib" "$tree/bin" "$tree/terraform/envs/grafana"
  cp "$here/mint-appliance-credentials.sh" "$here/check-appliance-regions.sh" "$tree/scripts/"
  cp "$here/lib/appliances.sh" "$tree/scripts/lib/"
  cat >"$tree/bin/aws" <<'EOF'
#!/usr/bin/env bash
bin="$(dirname "$0")"
echo "$*" >>"$bin/aws-calls"
if [ -f "$bin/response.json" ]; then
  for outfile; do :; done
  cp "$bin/response.json" "$outfile"
  cat "$bin/invoke.json"
  exit 0
fi
exit 1
EOF
  chmod +x "$tree/bin/aws"
  echo "$tree"
}

# platform_tfvars <tree> <stage> <body> — the stage's platform tfvars.
platform_tfvars() {
  mkdir -p "$1/terraform/envs/$2/platform"
  printf '%s\n' "$3" >"$1/terraform/envs/$2/platform/terraform.tfvars"
}

grafana_tfvars() {
  printf '%s\n' "$2" >"$1/terraform/envs/grafana/terraform.tfvars"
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

two_appliances='appliances = {
  any-region   = "203.0.113.7"
  other-region = "198.51.100.9"
}
retired_appliance_regions = ["retired-region"]'

# mint: the address comes from the stage's appliances map.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region other-region --yes 2>&1)" || status=$?
expect "mint binds the token to the region's address from appliances" 1 "$status" "$out" "Bound to: 198.51.100.9/32"

# mint: a region the map does not list stops before any AWS call.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region unlisted-region --yes 2>&1)" || status=$?
expect "mint refuses a region appliances does not list" 2 "$status" "$out" "unlisted-region"
if [ -e "$tree/bin/aws-calls" ]; then
  echo "FAIL: mint called aws for a region appliances does not list" >&2
  failures=$((failures + 1))
fi

# mint: --node-ip and --node-cidr still override the map.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --node-ip 192.0.2.1 --yes 2>&1)" || status=$?
expect "mint binds to --node-ip over the map" 1 "$status" "$out" "Bound to: 192.0.2.1/32"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --node-cidr 192.0.2.0/29 --yes 2>&1)" || status=$?
expect "mint binds to --node-cidr over the map" 1 "$status" "$out" "Bound to: 192.0.2.0/29"

# mint: a reissue after an address change binds the new token to the map's address.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
status=0
PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region other-region --reissue-unseal-token --yes >/dev/null 2>&1 || status=$?
expect "mint asks the Lambda to reissue the unseal token for the map's address" 1 "$status" "$(cat "$tree/bin/aws-calls")" '"reissue":true,"node_cidr":"198.51.100.9/32"'

machines='appliances = {
  any-region = {
    a = "203.0.113.7"
    b = "198.51.100.9"
  }
  other-region = { a = "192.0.2.4" }
}
retired_appliance_regions = ["retired-region"]'

# lambda_answers <tree> <invoke-result> <payload> — make the stub aws answer.
lambda_answers() {
  printf '%s\n' "$2" >"$1/bin/invoke.json"
  printf '%s\n' "$3" >"$1/bin/response.json"
}

# mint, machines: the address comes from the machine's entry.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$machines"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --machine b --yes 2>&1)" || status=$?
expect "mint binds the token to the machine's address from appliances" 1 "$status" "$out" "Bound to: 198.51.100.9/32"
expect "mint names the machine to the Lambda" 1 "$status" "$(cat "$tree/bin/aws-calls")" '"machine":"b"'

# mint, machines: the inline form of a region's machines.
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region other-region --machine a --yes 2>&1)" || status=$?
expect "mint reads a region whose machines are on one line" 1 "$status" "$out" "Bound to: 192.0.2.4/32"

# mint, machines: refusals before any AWS call.
for case in \
  "no machine|--region any-region|--machine is required" \
  "a machine appliances does not list|--region any-region --machine c|lists no machine c in any-region" \
  "a machine named by two letters|--region any-region --machine ab|one lowercase letter"; do
  IFS='|' read -r desc args want <<<"$case"
  tree="$(new_tree)"
  platform_tfvars "$tree" any-stage "$machines"
  status=0
  # shellcheck disable=SC2086
  out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage $args --yes 2>&1)" || status=$?
  expect "mint refuses $desc" 2 "$status" "$out" "$want"
  if [ -e "$tree/bin/aws-calls" ]; then
    echo "FAIL: mint called aws for $desc" >&2
    failures=$((failures + 1))
  fi
done

# mint, one address per region: --machine does not apply.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --machine a --yes 2>&1)" || status=$?
expect "mint refuses --machine where appliances lists one address per region" 2 "$status" "$out" "does not apply"

# mint, machines: a Lambda that plans without a machine predates machines.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$machines"
lambda_answers "$tree" '{"StatusCode":200}' '{"phase":"appliance-token","dry_run":true,"token_plan":{"region":"any-region","action":"mint"},"backup_key_plan":{"action":"skip"}}'
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --machine a --yes 2>&1)" || status=$?
expect "mint stops when the Lambda predates machines" 1 "$status" "$out" "image predates machines"
if grep -q '"confirm":true' "$tree/bin/aws-calls"; then
  echo "FAIL: mint confirmed a mint with a Lambda that predates machines" >&2
  failures=$((failures + 1))
fi

# mint, machines: the Lambda's refusal while the region's single token is live
# reaches the operator with the command that takes it over.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$machines"
lambda_answers "$tree" '{"StatusCode":200,"FunctionError":"Unhandled"}' '{"errorMessage":"take it over from the machine running it, normally a: make mint-appliance-credentials STAGE=any-stage REGION=any-region MACHINE=a MINT_ARGS=--reissue-unseal-token"}'
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --machine b --yes 2>&1)" || status=$?
expect "mint prints the Lambda's takeover command" 1 "$status" "$out" "MACHINE=a MINT_ARGS=--reissue-unseal-token"

# mint, machines: the dry run says a takeover revokes the region's single token.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$machines"
lambda_answers "$tree" '{"StatusCode":200}' '{"phase":"appliance-token","dry_run":true,"token_plan":{"region":"any-region","machine":"b","action":"take-over","legacy_step":"revoke","legacy_accessor":"acc-legacy","legacy_token_live":true,"token_live":false,"period":"72h","wrap_ttl":"24h","key_latest_version":1,"key_min_decryption_version":1},"backup_key_plan":{"action":"skip"}}'
status=0
out="$(PATH="$tree/bin:$PATH" "$tree/scripts/mint-appliance-credentials.sh" --stage any-stage --region any-region --machine b --reissue-unseal-token </dev/null 2>&1)" || status=$?
expect "mint warns that a takeover revokes the region's single token" 1 "$status" "$out" "accessor acc-legacy, which this run REVOKES"

# check-appliance-regions: a region with machines is one appliance.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$machines"
grafana_tfvars "$tree" 'alert_stages = ["any-stage"]
live_appliances = ["any-stage-any-region", "any-stage-other-region"]'
status=0
out="$(cd "$tree" && scripts/check-appliance-regions.sh 2>&1)" || status=$?
expect "region check counts a region with machines once" 0 "$status" "$out" ""

# check-appliance-regions: live_appliances matches every stage's map keys.
tree="$(new_tree)"
platform_tfvars "$tree" any-stage "$two_appliances"
platform_tfvars "$tree" other-stage 'appliances = {}'
grafana_tfvars "$tree" 'alert_stages = ["any-stage", "other-stage"]
live_appliances = ["any-stage-any-region", "any-stage-other-region"]'
status=0
out="$(cd "$tree" && scripts/check-appliance-regions.sh 2>&1)" || status=$?
expect "region check passes when live_appliances names every appliance" 0 "$status" "$out" ""

# check-appliance-regions: an appliance missing from live_appliances fails.
grafana_tfvars "$tree" 'alert_stages = ["any-stage", "other-stage"]
live_appliances = ["any-stage-any-region"]'
status=0
out="$(cd "$tree" && scripts/check-appliance-regions.sh 2>&1)" || status=$?
expect "region check fails when live_appliances misses an appliance" 1 "$status" "$out" "any-stage-other-region"

[ "$failures" -eq 0 ] || { echo "$failures failed" >&2; exit 1; }
