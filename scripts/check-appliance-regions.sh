#!/usr/bin/env bash
# Fail if live_appliances or live_machines in the grafana root disagrees
# with the appliances of the alert stages' platform roots.
#
# The rules that read absence need to know which appliances should be alive:
# from metrics alone a retired appliance and a dead one look the same, because
# both stop reporting. The platform roots say which regions are live, but the
# grafana root reads no other root's state, and prod's platform state is in
# another account. So it keeps its own list of <stage>-<region> labels, and CI
# compares the two. A live region missing from the list goes unwatched; a
# retired one left on it pages as a node that stopped reporting.
#
# live_machines, the <stage>-<region>/<machine> entries "Appliance has stopped
# reporting" watches, must name every machine of those maps, for the same
# reason: a machine left off goes unwatched, and one the map no longer lists
# pages as dead.
#
# Reads files only: no AWS or Grafana credentials, no network.
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "$0")/lib/appliances.sh"

grafana_tfvars="terraform/envs/grafana/terraform.tfvars"

# The single-line list form the grafana tfvars uses.
read_list() {
  sed -n "s/^$1 *= *\[\(.*\)\]/\1/p" "$2" | tr -d ' "' | tr ',' '\n' | sed '/^$/d'
}

alert_stages="$(read_list alert_stages "$grafana_tfvars")"
if [ -z "$alert_stages" ]; then
  echo "could not read alert_stages from $grafana_tfvars" >&2
  exit 1
fi
if ! grep -q '^live_appliances *= *\[' "$grafana_tfvars"; then
  echo "could not read live_appliances from $grafana_tfvars" >&2
  exit 1
fi
listed="$(read_list live_appliances "$grafana_tfvars" | sort)"
if ! grep -q '^live_machines *= *\[' "$grafana_tfvars"; then
  echo "could not read live_machines from $grafana_tfvars" >&2
  exit 1
fi
listed_machines="$(read_list live_machines "$grafana_tfvars" | sort)"

live=""
machines=""
for stage in $alert_stages; do
  tfvars="terraform/envs/$stage/platform/terraform.tfvars"
  if [ ! -f "$tfvars" ]; then
    echo "alert_stages names $stage, but $tfvars does not exist" >&2
    exit 1
  fi
  # Read before the loop, so a map the reader refuses stops the check.
  regions="$(read_appliance_regions "$tfvars")"
  for region in $regions; do
    live+="$stage-$region"$'\n'
  done
  stage_machines="$(read_appliances "$tfvars")"
  while read -r region machine _; do
    [ -n "$region" ] && machines+="$stage-$region/$machine"$'\n'
  done <<<"$stage_machines"
done
live="$(printf '%s' "$live" | sed '/^$/d' | sort)"
machines="$(printf '%s' "$machines" | sed '/^$/d' | sort)"

if [ "$listed_machines" != "$machines" ]; then
  printf 'live_machines in %s: %s\n' "$grafana_tfvars" "$(paste -sd' ' - <<<"$listed_machines")" >&2
  printf 'machines of the alert stages: %s\n' "$(paste -sd' ' - <<<"$machines")" >&2
  printf '\nEdit live_machines to match.\n' >&2
  exit 1
fi

if [ "$listed" != "$live" ]; then
  printf 'live_appliances in %s: %s\n' "$grafana_tfvars" "$(paste -sd' ' - <<<"$listed")" >&2
  printf 'appliances of the alert stages: %s\n' "$(paste -sd' ' - <<<"$live")" >&2
  printf '\nEdit live_appliances to match.\n' >&2
  exit 1
fi
