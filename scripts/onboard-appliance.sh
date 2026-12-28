#!/usr/bin/env bash
# Register a regional appliance with Central services, and return the delegation
# its Ingot needs.
#
# Four things happen, none of which an apply can do. The appliance's Piri DID
# goes on the delegator's allow list, without which `piri init` is refused with a
# 403. Its Piri is registered with sprue and given a weight, without which
# uploads fail with CandidateUnavailable. Its Ingot is registered with hilt for
# its region, without which hilt rejects every tenant there. And hilt signs the
# S3 delegation its Ingot presents, which only Central can issue.
#
# Central also records the Piri DID under the region. The record will let region
# retirement find every Piri provider to deregister.
#
# The writes are made by the provision Lambda, in AWS, because sprue and hilt
# accept an admin call only when it is signed by their own identity key. Those
# keys stay in SSM and never reach a laptop.
#
# Two invocations, always in this order:
#   1. without confirmation, which reads all three services and prints what it
#      would change
#   2. after you approve it, with confirmation, which performs the writes
#
# Run it after the appliance has provisioned its keys, so its Piri DID exists.
# Its Ingot identity is not asked for: central derives the RFC identity
# did:web:s3.<region>.<ingot_hostname_suffix> from the stage's terraform.tfvars
# without an operator being able to mistype it.
#
# Usage:
#   scripts/onboard-appliance.sh \
#     --region eu-central-3 \
#     --piri-did did:web:piri-0.eu-central-3.staging.fil-forge.com \
#     --piri-url https://piri-0.eu-central-3.staging.fil-forge.com \
#     --piri-proof-file piri-proof.txt
#
# Options:
#   --region            appliance region label                    (required)
#   --piri-did          the Piri's DID: the did:web of --piri-url (required)
#   --piri-url          where Piri answers publicly              (required)
#   --piri-proof-file   the proof the appliance signed for sprue (required
#                       unless sprue already has the provider)
#   --proof-out         write the returned delegation here   (default: stdout)
#   --stage             stage to register with                    (default: staging)
#   --weight            sprue scheduling weight                   (default: 100)
#   --replication-weight  sprue replication weight                (default: 100)
#   --piri-path         the Piri's failure domain path, comma-separated and
#                       widest first: region,site,enclosure,disk. Recorded once
#   --level             the path index the region's stripes are spread across
#                       (2 = enclosure). Recorded once; omitted, the recorded
#                       one holds, and a region without one stores no stripes
#   --yes               skip the interactive prompt
#
# Prerequisites:
#   - AWS credentials for the account holding the stage
#   - the appliance provisioned, so its Piri DID exists
set -euo pipefail

STAGE="${STAGE:-staging}"
REGION=""
PIRI_DID=""
PIRI_URL=""
PROOF_FILE=""
PROOF_OUT=""
WEIGHT=""
REPLICATION_WEIGHT=""
PIRI_PATH=""
LEVEL=""
ASSUME_YES=false

while [ $# -gt 0 ]; do
  case "$1" in
    --region)             REGION="$2"; shift 2 ;;
    --piri-did)           PIRI_DID="$2"; shift 2 ;;
    --piri-url)           PIRI_URL="$2"; shift 2 ;;
    --piri-proof-file)    PROOF_FILE="$2"; shift 2 ;;
    --proof-out)          PROOF_OUT="$2"; shift 2 ;;
    --stage)              STAGE="$2"; shift 2 ;;
    --weight)             WEIGHT="$2"; shift 2 ;;
    --replication-weight) REPLICATION_WEIGHT="$2"; shift 2 ;;
    --piri-path)          PIRI_PATH="$2"; shift 2 ;;
    --level)              LEVEL="$2"; shift 2 ;;
    --yes|-y)             ASSUME_YES=true; shift ;;
    -h|--help)            sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                    echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

for required in REGION PIRI_DID PIRI_URL; do
  if [ -z "${!required}" ]; then
    echo "ERROR: --$(echo "$required" | tr 'A-Z_' 'a-z-') is required" >&2
    exit 2
  fi
done

command -v aws >/dev/null || { echo "ERROR: aws CLI not found in PATH" >&2; exit 1; }
command -v jq  >/dev/null || { echo "ERROR: jq not found in PATH" >&2; exit 1; }

# The proof is sent base64-encoded, whatever form the file holds. A bare
# DAG-CBOR container is binary and carries NUL bytes, which neither a shell
# variable nor a JSON string can hold, so reading such a file as text would
# corrupt it before it left the laptop. Encoding both forms means nothing here
# has to guess which one the appliance sent.
PIRI_PROOF_B64=""
if [ -n "$PROOF_FILE" ]; then
  [ -r "$PROOF_FILE" ] || { echo "ERROR: cannot read $PROOF_FILE" >&2; exit 1; }
  PIRI_PROOF_B64="$(base64 < "$PROOF_FILE" | tr -d '\n')"
fi

FUNCTION="fc-${STAGE}-provision"

# invoke <confirm> — call the onboard phase and print its JSON response. A Lambda
# error is reported as a successful invocation with FunctionError set, so that is
# checked separately.
#
# Every failure has to become an explicit return: bash drops errexit inside
# command substitution, and the callers read this function through one.
invoke() {
  local confirm="$1" payload response out
  payload="$(jq -nc \
    --argjson confirm "$confirm" \
    --arg region "$REGION" \
    --arg piri "$PIRI_DID" \
    --arg url "$PIRI_URL" \
    --arg proof "$PIRI_PROOF_B64" \
    --arg weight "$WEIGHT" \
    --arg replication "$REPLICATION_WEIGHT" \
    --arg path "$PIRI_PATH" \
    --arg level "$LEVEL" \
    '{phase:"onboard", confirm:$confirm, region:$region, piri_did:$piri,
      piri_url:$url}
     + (if $proof       == "" then {} else {piri_proof_b64:$proof} end)
     + (if $weight      == "" then {} else {weight:($weight|tonumber)} end)
     + (if $replication == "" then {} else {replication_weight:($replication|tonumber)} end)
     + (if $path        == "" then {} else {piri_path:($path|split(","))} end)
     + (if $level       == "" then {} else {level:($level|tonumber)} end)')"

  out="$(mktemp)" || return 1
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
    echo "ERROR: the onboard phase failed:" >&2
    jq -r '.errorMessage // .' "$out" >&2
    return 1
  fi

  cat "$out"
}

echo "=== Onboard the ${REGION} appliance with ${STAGE} ==="
echo "  Lambda: $FUNCTION"
echo "  Piri:   $PIRI_DID at $PIRI_URL"
[ -z "$PIRI_PATH" ] || echo "  Path:   $PIRI_PATH"
[ -z "$LEVEL" ]     || echo "  Level:  $LEVEL"
echo

echo "Reading sprue, hilt and the delegator (nothing is written yet)…"
plan="$(invoke false)"

jq -r '
  .onboard_plan as $p |
  "Current state:",
  "  Delegator allow list:  \(if $p.allow_listed then "listed" else "absent" end)",
  (if $p.sprue == null then
     "  sprue provider:        absent"
   else
     "  sprue provider:        \($p.sprue.endpoint), weights \($p.sprue.weight)/\($p.sprue.replication_weight)"
   end),
  "  hilt region:           \(if $p.hilt_region == "" then "absent" else $p.hilt_region end)",
  "  hilt routing policy:   \(if $p.hilt_policy == "" then "none" else $p.hilt_policy end)",
  "  recorded Piri DIDs:    \(if ($p.recorded_piris | length) == 0 then "none" else ($p.recorded_piris | join(", ")) end)",
  "  recorded paths:        \(if ($p.recorded_paths // {} | length) == 0 then "none" else ($p.recorded_paths | to_entries | map("\(.key) at \(.value | join(","))") | join("; ")) end)",
  "  recorded level:        \($p.recorded_level // "none")",
  "",
  (if (($p.blockers // []) | length) > 0 then
     empty
   elif ($p.actions | length) == 0 then
     "Already registered. The run would return the existing delegation and change nothing else."
   else
     "Writes to perform:", ($p.actions[] | "  - \(.)")
   end)
' <<<"$plan"

blockers="$(jq -r '.onboard_plan.blockers // [] | length' <<<"$plan")"
if [ "$blockers" != "0" ]; then
  echo "Cannot proceed:" >&2
  jq -r '.onboard_plan.blockers[] | "  - \(.)"' <<<"$plan" >&2
  echo >&2
  echo "Each of these would have to destroy something to resolve, so nothing is" >&2
  echo "written. Decide what the right state is and correct it deliberately." >&2
  exit 1
fi

if [ "$ASSUME_YES" != true ]; then
  read -r -p "Type 'onboard' to proceed: " reply
  [ "$reply" = "onboard" ] || { echo "Aborted; nothing was written."; exit 1; }
  echo
fi

result="$(invoke true)"

jq -r '.onboard_result.performed[] | "  ✓ \(.)"' <<<"$result"
echo

proof="$(jq -r '.onboard_result.hilt_ingot_s3_proof' <<<"$result")"

if [ -n "$PROOF_OUT" ]; then
  printf '%s' "$proof" > "$PROOF_OUT"
  echo "Wrote hilt's S3 delegation to $PROOF_OUT."
else
  echo "hilt's S3 delegation for this appliance's Ingot:"
  echo
  printf '%s\n' "$proof"
  echo
fi

echo "Give it to the appliance as the proof its Ingot presents to hilt. It is not"
echo "a secret: a delegation is useless without the audience's own key. A rerun"
echo "returns the stored one unless hilt's key was rotated or Ingot invokes a"
echo "command it lacks, when it issues a new one, so store whatever comes back."
