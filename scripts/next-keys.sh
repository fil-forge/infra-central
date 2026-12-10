#!/usr/bin/env bash
# Replace a stage's two wallets, signing-service/signing-key and
# delegator/transactor-key, with keys minted in advance. docs/next-keys.md
# describes when and why.
#
#   mint     creates <key>-next beside each live key and publishes only its
#            address, at <key>-next.address in SSM
#   promote  writes each <key>-next onto its live key, overwrites the live
#            <key>.address, and deletes the -next secrets and parameters, then
#            redeploys signing-service and delegator and waits for them
#
# Both run inside the provision Lambda, so no key leaves AWS. This script only
# invokes it, twice: first without confirmation, which reads the stores and
# prints the plan, then after you approve it, with confirmation.
#
# promote redeploys the two services itself: ECS reads a secret only when a
# task starts, and the secret's ARN does not change, so no apply would.
#
# Usage:
#   scripts/next-keys.sh mint|promote [--stage staging] [--yes]
#
# Options:
#   --stage  stage whose keys to replace   (default: staging)
#   --yes    skip the interactive prompt
#
# Prerequisites:
#   - AWS credentials for the account holding the stage
#   - aws and jq
set -euo pipefail

STAGE="${STAGE:-staging}"
ASSUME_YES=false
ACTION="${1:-}"
case "$ACTION" in
  mint|promote) shift ;;
  -h|--help)    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *)            echo "usage: $0 mint|promote [--stage staging] [--yes]" >&2; exit 2 ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)  STAGE="$2"; shift 2 ;;
    --yes|-y) ASSUME_YES=true; shift ;;
    *)        echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

command -v aws >/dev/null || { echo "ERROR: aws CLI not found in PATH" >&2; exit 1; }
command -v jq  >/dev/null || { echo "ERROR: jq not found in PATH" >&2; exit 1; }

FUNCTION="fc-${STAGE}-provision"
CLUSTER="fc-${STAGE}"
REDEPLOY=(signing-service delegator)
PHASE="${ACTION}-next"

# invoke <confirm> — call the phase and print its JSON response. A Lambda error
# is reported as a successful invocation with FunctionError set, so that is
# checked separately.
#
# Every failure has to become an explicit return: bash drops errexit inside
# command substitution, and the callers read this function through one.
invoke() {
  local confirm="$1" payload response out
  payload="$(jq -nc --arg phase "$PHASE" --argjson confirm "$confirm" '{phase:$phase, confirm:$confirm}')"

  out="$(mktemp "${TMPDIR:-/tmp}/next-keys.XXXXXX")" || return 1
  trap 'rm -f "$out"' RETURN

  if ! response="$(aws lambda invoke \
    --function-name "$FUNCTION" \
    --cli-binary-format raw-in-base64-out \
    --payload "$payload" \
    --cli-read-timeout 900 \
    "$out")"; then
    echo "ERROR: aws lambda invoke failed" >&2
    return 1
  fi

  if [ "$(jq -r '.FunctionError // empty' <<<"$response")" != "" ]; then
    echo "ERROR: the $PHASE phase failed:" >&2
    jq -r '.errorMessage // .' "$out" >&2
    return 1
  fi

  cat "$out"
}

echo "=== ${PHASE} for ${STAGE} ==="
echo "  Lambda: $FUNCTION"
echo

echo "Reading the keys (nothing is written yet)…"
plan="$(invoke false)"

# An image that predates these phases rejects them as unknown, which invoke
# reports. One that answers without a plan is refused here rather than trusted.
if [ "$(jq -r '.next_keys_plan.keys | length' <<<"$plan")" = 0 ]; then
  echo "ERROR: the $FUNCTION Lambda returned no plan for $PHASE; nothing was written." >&2
  exit 1
fi

if [ "$ACTION" = mint ]; then
  jq -r '
    "Keys to mint:",
    (.next_keys_plan.keys[] |
      "  \(.secret)",
      "    replaces the key at \(.current_address // "(none)")")
  ' <<<"$plan"
  word=mint
  warning="The new keys are not used until promote-next. Their addresses can then be granted."
else
  jq -r '
    "Keys to promote:",
    (.next_keys_plan.keys[] |
      if .action == "promote" then
        "  \(.secret)",
        "    \(.current_address) -> \(.next_address)"
      elif .action == "finish" then
        "  \(.secret) (promoted already; deletes \(.address_parameter))"
      else
        "  \(.secret) (none; left alone)"
      end)
  ' <<<"$plan"
  word=promote
  warning="The live keys are overwritten, then ${REDEPLOY[*]} redeploy. Each old key stays readable as its secret's AWSPREVIOUS version."
fi
echo

if [ "$ASSUME_YES" != true ]; then
  echo "$warning"
  read -r -p "Type '$word' to proceed: " reply
  [ "$reply" = "$word" ] || { echo "Aborted; nothing was written."; exit 1; }
  echo
fi

result="$(invoke true)"

if [ "$ACTION" = mint ]; then
  jq -r '
    "Minted:",
    (.next_keys_result.keys[] | "  \(.address_parameter) = \(.next_address)")
  ' <<<"$result"
else
  jq -r '
    "Promoted:",
    (.next_keys_result.keys[] | select(.action != "none") |
      "  \(.secret): \(.current_address) -> \(.next_address)")
  ' <<<"$result"
  echo

  # The keys are swapped from here on, so a failed redeploy says what is left
  # to run rather than leaving the services on the old keys unannounced.
  for service in "${REDEPLOY[@]}"; do
    echo "Redeploying ${CLUSTER}-${service}…"
    if ! aws ecs update-service --region us-east-2 --cluster "$CLUSTER" \
      --service "${CLUSTER}-${service}" --force-new-deployment >/dev/null; then
      echo "ERROR: the keys are promoted, but ${CLUSTER}-${service} did not redeploy and still signs with the old key." >&2
      echo "Redeploy ${REDEPLOY[*]} with aws ecs update-service --force-new-deployment, as docs/next-keys.md shows." >&2
      exit 1
    fi
  done

  echo "Waiting for ${CLUSTER} to settle…"
  AWS_REGION=us-east-2 "$(dirname "$0")/wait-services-stable.sh" "$CLUSTER"
  echo "${REDEPLOY[*]} now run on the promoted keys."
fi
