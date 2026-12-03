#!/usr/bin/env bash
# Mint the credentials a regional appliance needs from central, and print each
# one once for delivery to whoever operates that node:
#
#   - the unseal token one machine's OpenBao authenticates with to central's
#     transit key
#   - the access key the region writes its backups with, in stages that take
#     backups
#
# The minting happens inside the provision Lambda, in AWS. What comes back is
# not either credential: it is a single-use wrapping token with a short TTL per
# credential, which the node exchanges against central OpenBao. So the
# credentials never transit the channel that carries the hand-off, and an
# interception makes the node's own exchange fail rather than passing
# unnoticed. See docs/appliance-onboarding.md for the delivery rules, which
# matter.
#
# Safe to re-run. A credential the machine or region already holds is skipped,
# so running this for an appliance that is already set up mints only what it
# lacks, and a second run mints nothing. In a stage that takes no backups, the
# backup key is reported as not applicable.
#
# A stage whose appliances list machines mints one machine's unseal token per
# run, named by --machine. The backup key is the region's, so it is minted once
# and skipped for the region's other machines. A stage that lists one address
# per region takes no --machine and mints the region's single token. While a
# region still holds that single token, minting for a machine is refused unless
# --reissue-unseal-token takes it over; see docs/appliance-onboarding.md.
#
# After a run that failed while minting, re-run with the reissue flag the
# failure names. The failed call may have created a credential before its
# response was lost, and a plain re-run would skip a credential nobody received.
# Each reissue flag mints as usual when the region holds nothing.
#
# Two rounds of invocations, always in this order:
#   1. without confirmation, which reads OpenBao and IAM and prints the plan
#   2. after you approve it, with confirmation, which mints
#
# The region's transit key and backup writer user must already exist. Both are
# created by the apply from appliances in the stage's terraform.tfvars, so a
# region that has not been committed and merged fails here rather than being
# created on the spot. The token is bound to the machine's address in that map.
#
# Usage:
#   scripts/mint-appliance-credentials.sh --stage staging --region eu-central-3 --machine a
#
# Options:
#   --region                appliance region label                  (required)
#   --machine               the machine's one-letter suffix in appliances
#                           (required where the stage lists machines)
#   --node-ip               bind to this address instead of the one in appliances
#   --node-cidr             bind to this CIDR instead
#   --stage                 stage holding the transit key            (default: staging)
#   --period                renewal tolerance                        (default: 72h)
#   --wrap-ttl              how long the hand-off may sit unclaimed  (default: 24h)
#   --reissue-unseal-token  replace the machine's live unseal token, or take over
#                           the region's single token
#   --reissue-backup-key    delete the region's backup key and mint another
#   --yes                   skip the interactive prompt
#
# Prerequisites:
#   - AWS credentials for the account holding the stage
#   - the region and its machines' egress addresses in appliances, merged and applied
set -euo pipefail

STAGE="${STAGE:-staging}"
REGION=""
MACHINE=""
NODE_IP=""
NODE_CIDR=""
PERIOD=""
WRAP_TTL=""
REISSUE_UNSEAL_TOKEN=false
REISSUE_BACKUP_KEY=false
ASSUME_YES=false

while [ $# -gt 0 ]; do
  case "$1" in
    --region)               REGION="$2"; shift 2 ;;
    --machine)              MACHINE="$2"; shift 2 ;;
    --node-ip)              NODE_IP="$2"; shift 2 ;;
    --node-cidr)            NODE_CIDR="$2"; shift 2 ;;
    --stage)                STAGE="$2"; shift 2 ;;
    --period)               PERIOD="$2"; shift 2 ;;
    --wrap-ttl)             WRAP_TTL="$2"; shift 2 ;;
    --reissue-unseal-token) REISSUE_UNSEAL_TOKEN=true; shift ;;
    --reissue-backup-key)   REISSUE_BACKUP_KEY=true; shift ;;
    --yes|-y)               ASSUME_YES=true; shift ;;
    # Named for what it reissues now that the script mints more than one
    # credential. Refused rather than mapped, so an old runbook command stops
    # and says which credential it means.
    --reissue)
      echo "--reissue is now --reissue-unseal-token; use --reissue-backup-key for the backup key" >&2
      exit 2 ;;
    -h|--help)
      # The comment block at the top of this file, up to the first code line.
      awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

[ -n "$REGION" ] || { echo "ERROR: --region is required" >&2; exit 2; }

# shellcheck source=/dev/null
. "$(dirname "$0")/lib/appliances.sh"
TFVARS="$(dirname "$0")/../terraform/envs/${STAGE}/platform/terraform.tfvars"
[ -f "$TFVARS" ] || { echo "ERROR: no $TFVARS for stage $STAGE" >&2; exit 2; }

# The stage's map decides which provision image it runs, so it decides the
# request too: a stage listing machines runs an image that needs one, and a
# stage listing one address per region runs one that would ignore it.
SHAPE="$(appliances_shape "$TFVARS")"
if [ "$SHAPE" = machines ]; then
  [ -n "$MACHINE" ] || {
    echo "ERROR: appliances in $TFVARS lists machines, so --machine is required (MACHINE=a in make)." >&2
    exit 2
  }
  [[ "$MACHINE" =~ ^[a-z]$ ]] || { echo "ERROR: --machine is one lowercase letter, such as a or b" >&2; exit 2; }
elif [ -n "$MACHINE" ]; then
  echo "ERROR: appliances in $TFVARS lists one address per region, so --machine does not apply until the stage lists machines." >&2
  exit 2
fi

if [ -z "$NODE_CIDR" ]; then
  if [ -z "$NODE_IP" ]; then
    if [ "$SHAPE" = machines ]; then
      NODE_IP="$(read_appliances "$TFVARS" | awk -v region="$REGION" -v machine="$MACHINE" '$1 == region && $2 == machine { print $3 }')"
      [ -n "$NODE_IP" ] || {
        echo "ERROR: appliances in $TFVARS lists no machine $MACHINE in $REGION. Add it with the machine's egress address and merge, or pass --node-ip." >&2
        exit 2
      }
    else
      NODE_IP="$(read_appliances "$TFVARS" | awk -v region="$REGION" '$1 == region { print $2 }')"
      [ -n "$NODE_IP" ] || {
        echo "ERROR: appliances in $TFVARS lists no $REGION. Add it with the node's egress address and merge, or pass --node-ip." >&2
        exit 2
      }
    fi
  fi
  NODE_CIDR="${NODE_IP}/32"
fi

command -v aws >/dev/null || { echo "ERROR: aws CLI not found in PATH" >&2; exit 1; }
command -v jq  >/dev/null || { echo "ERROR: jq not found in PATH" >&2; exit 1; }

FUNCTION="fc-${STAGE}-provision"

# The one file the Lambda's response is written to, created with a private umask
# and removed however this script ends. On a confirming call it holds a
# wrapping token, and this is the only place on an operator's disk one ever
# exists. The signals are trapped so an interrupted script still cleans up:
# bash runs no EXIT trap when an untrapped signal kills it, and the file would
# be left holding a live wrapping token for the rest of its 24 hours. The
# signal handler exits, which runs the EXIT trap; a handler that only removed
# the file would let the script carry on minting.
RESPONSE="$(umask 077; mktemp)"
trap 'rm -f "$RESPONSE"' EXIT
trap 'exit 130' INT TERM HUP

# invoke <phase> <confirm> — call a phase and print its JSON response. A Lambda
# error is reported as a successful invocation with FunctionError set, so that
# is checked separately.
#
# Every failure has to become an explicit return: bash drops errexit inside
# command substitution, and the callers read this function through one.
invoke() {
  local phase="$1" confirm="$2" reissue payload response
  case "$phase" in
    appliance-token)      reissue="$REISSUE_UNSEAL_TOKEN" ;;
    appliance-backup-key) reissue="$REISSUE_BACKUP_KEY" ;;
    *) echo "ERROR: invoke: unknown phase $phase" >&2; return 1 ;;
  esac

  payload="$(jq -nc \
    --arg phase "$phase" \
    --argjson confirm "$confirm" \
    --arg region "$REGION" \
    --arg machine "$MACHINE" \
    --arg cidr "$NODE_CIDR" \
    --arg period "$PERIOD" \
    --arg wrap "$WRAP_TTL" \
    --argjson reissue "$reissue" \
    '{phase:$phase, confirm:$confirm, region:$region, reissue:$reissue}
     + (if $phase  == "appliance-token" then {node_cidr:$cidr} else {} end)
     + (if $machine == "" or $phase != "appliance-token" then {} else {machine:$machine} end)
     + (if $period == "" or $phase != "appliance-token" then {} else {period:$period} end)
     + (if $wrap   == "" then {} else {wrap_ttl:$wrap} end)')"

  if ! response="$(aws lambda invoke \
    --function-name "$FUNCTION" \
    --cli-binary-format raw-in-base64-out \
    --payload "$payload" \
    --cli-read-timeout 900 \
    "$RESPONSE")"; then
    echo "ERROR: aws lambda invoke failed for the $phase phase" >&2
    return 1
  fi

  if [ "$(jq -r '.FunctionError // empty' <<<"$response")" != "" ]; then
    echo "ERROR: the $phase phase failed:" >&2
    jq -r '.errorMessage // .' "$RESPONSE" >&2
    return 1
  fi

  cat "$RESPONSE"
  : >"$RESPONSE"
}

echo "=== Mint the ${REGION} appliance credentials ==="
echo "  Lambda:   $FUNCTION"
echo "  Region:   $REGION"
[ -z "$MACHINE" ] || echo "  Machine:  $MACHINE"
echo "  Bound to: $NODE_CIDR"
echo

echo "Reading OpenBao and IAM (nothing is minted yet)…"
token_plan="$(invoke appliance-token false)"
backup_plan="$(invoke appliance-backup-key false)"

# An image that predates machines would mint the region's single token and
# ignore the machine. The stage's map and its image change together, so this is
# a stage whose image was not bumped with its map.
if [ "$SHAPE" = machines ] && [ "$(jq -r '.token_plan.machine // empty' <<<"$token_plan")" != "$MACHINE" ]; then
  echo "ERROR: the $FUNCTION Lambda did not plan for machine $MACHINE, so its image predates machines." >&2
  echo "Set a newer provision image for $STAGE in the change that lists its machines; nothing was minted." >&2
  exit 1
fi

echo "Unseal token:"
jq -r '
  "  Transit key:  appliance-unseal-\(.token_plan.region)",
  "  Key versions: latest \(.token_plan.key_latest_version), decrypts from \(.token_plan.key_min_decryption_version)",
  (if .token_plan.key_min_decryption_version > 1 then
    "  WARNING:      the key no longer decrypts versions below \(.token_plan.key_min_decryption_version), so appliance OpenBao snapshots wrapped by those versions do not restore"
  else empty end),
  "  Period:       \(.token_plan.period)",
  "  Wrap TTL:     \(.token_plan.wrap_ttl)",
  "  Action:       \(.token_plan.action)",
  (if .token_plan.accessor == null then empty else
    "  On record:    accessor \(.token_plan.accessor), live: \(.token_plan.token_live)"
  end),
  (if .token_plan.legacy_step == "revoke" then
    "  Takes over:   the region'"'"'s single token, accessor \(.token_plan.legacy_accessor), which this run REVOKES"
  elif .token_plan.legacy_step == "remove" then
    "  Clears:       the region'"'"'s lapsed single token, accessor \(.token_plan.legacy_accessor)"
  else empty end)
' <<<"$token_plan"
echo
echo "Backup key:"
jq -r '
  "  Action:       \(.backup_key_plan.action)",
  (if .backup_key_plan.action == "not-applicable" then
    "  This stage takes no appliance backups."
  else
    "  User:         \(.backup_key_plan.user)",
    "  Bucket:       \(.backup_key_plan.bucket)",
    "  Key prefix:   \(.backup_key_plan.key_prefix)",
    (if (.backup_key_plan.existing_key_ids // []) == [] then empty else
      "  On record:    access key \(.backup_key_plan.existing_key_ids | join(", "))"
    end)
  end)
' <<<"$backup_plan"
echo

token_action="$(jq -r '.token_plan.action' <<<"$token_plan")"
legacy_step="$(jq -r '.token_plan.legacy_step // empty' <<<"$token_plan")"
backup_action="$(jq -r '.backup_key_plan.action' <<<"$backup_plan")"

mints() { [ "$1" = mint ] || [ "$1" = reissue ] || [ "$1" = take-over ]; }

# A machine whose own token is live can still find the region's lapsed single
# token on record, which only a confirmed run clears.
if ! mints "$token_action" && ! mints "$backup_action" && [ -z "$legacy_step" ]; then
  echo "Nothing to mint: the region holds every credential it needs."
  echo
  echo "If a credential leaked or never reached the node, re-run with"
  echo "--reissue-unseal-token for the unseal token or --reissue-backup-key for the backup key."
  exit 0
fi

if [ "$ASSUME_YES" != true ]; then
  if [ "$token_action" = reissue ]; then
    echo "The machine's current unseal token will be REVOKED once its replacement is"
    echo "minted. A machine still using it stops being able to unseal at its next restart."
  fi
  if [ "$token_action" = take-over ]; then
    echo "The region's single unseal token will be REVOKED once machine $MACHINE's own is"
    echo "minted. Whichever machine runs on the single token stops being able to unseal"
    echo "at its next restart, so take it over from that machine."
  fi
  if [ "$backup_action" = reissue ]; then
    echo "The region's backup key will be DELETED before its replacement is minted."
    echo "The node's uploads fail until it stores the new key."
  fi
  read -r -p "Type 'mint' to proceed: " reply
  [ "$reply" = "mint" ] || { echo "Aborted; nothing was minted."; exit 1; }
  echo
fi

# Each credential is minted and then printed straight away, so a failure in the
# second phase cannot swallow a wrapping token the first one already issued.
failed=false

if mints "$token_action"; then
  if token_result="$(invoke appliance-token true)"; then
    jq -r '
      "Minted the unseal token\(if .token_result.machine then " for machine \(.token_result.machine)" else "" end). Accessor \(.token_result.accessor) is recorded in SSM;",
      "the token itself is stored nowhere and cannot be printed again.",
      "",
      "Give the node operator this unseal-token wrapping token:",
      "",
      "    \(.token_result.wrapping_token)",
      "",
      "It can be exchanged once, within \(.token_result.wrap_ttl), and only for this",
      "node'"'"'s credential. On the node, scripts/host/provision-platform.sh asks for it,",
      "or scripts/host/restore-openbao.sh when the node restores OpenBao from a",
      "snapshot. Either exchanges it at central and stores what comes back 0400 root.",
      ""
    ' <<<"$token_result"
    unset token_result
  else
    failed=true
    echo "The unseal token was not delivered; see the error above. The phase may" >&2
    echo "have minted it before failing, so re-run with --reissue-unseal-token: it" >&2
    echo "revokes a token nobody received, and mints as usual if there is none." >&2
    echo >&2
  fi
elif [ -n "$legacy_step" ]; then
  if invoke appliance-token true >/dev/null; then
    echo "Unseal token skipped: the machine already holds a live one. Cleared the"
    echo "region's lapsed single token."
  else
    failed=true
    echo "Clearing the region's lapsed single token failed; see the error above." >&2
  fi
  echo
else
  echo "Unseal token skipped: the ${MACHINE:+machine}${MACHINE:-region} already holds a live one."
  echo
fi

if mints "$backup_action"; then
  if backup_result="$(invoke appliance-backup-key true)"; then
    jq -r '
      "Minted the backup key. Only its ID is kept; the secret exists only inside",
      "the wrapping token below and cannot be printed again.",
      "",
      "Give the node operator this backup-key wrapping token:",
      "",
      "    \(.backup_key_result.wrapping_token)",
      "",
      "It can be exchanged once, within \(.backup_key_result.wrap_ttl). On the node,",
      "scripts/host/provision-backups.sh asks for it and stores the key in the",
      "node'"'"'s own OpenBao.",
      "",
      "For your record (not secret):",
      "  Bucket:         \(.backup_key_result.bucket)",
      "  Key prefix:     \(.backup_key_result.key_prefix)",
      "  AWS region:     \(.backup_key_result.aws_region)",
      "  Access key ID:  \(.backup_key_result.access_key_id)",
      (if (.backup_key_result.deleted_key_ids // []) == [] then empty else
        "  Deleted keys:   \(.backup_key_result.deleted_key_ids | join(", "))"
      end),
      ""
    ' <<<"$backup_result"
    unset backup_result
  else
    failed=true
    echo "The backup key was not delivered; see the error above. The phase may have" >&2
    echo "created it before failing, so re-run with --reissue-backup-key: it deletes" >&2
    echo "a key nobody received, and mints as usual if there is none." >&2
    echo >&2
  fi
elif [ "$backup_action" = not-applicable ]; then
  echo "Backup key not applicable: this stage takes no appliance backups."
  echo
else
  echo "Backup key skipped: the region's writer already has one."
  echo
fi

cat <<'EOF'
Chat is an acceptable channel for a wrapping token; a view-once 1Password link
is better. There is nothing for the operator to unwrap or write by hand.

If an exchange on the node fails, treat it as a compromise rather than a
hiccup: someone else spent the token. Re-run this script with --reissue-unseal-token
for the unseal token or --reissue-backup-key for the backup key, and find out who
read the channel.
EOF

[ "$failed" = false ] || exit 1
