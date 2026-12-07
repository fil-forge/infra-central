#!/usr/bin/env bash
# Prepare a checkout of upstream filecoin-services at the release fwss/upstream.env
# pins, for running upstream's deploy scripts and josuke against Forge's ledger,
# fwss/josuke.json.
#
# Usage:
#   scripts/fwss-checkout.sh <dir>
#
# Clones the pinned repository into <dir> with its full history, or fetches into
# a clone already there, checks out the pinned tag with every submodule, and
# then checks four things before it prints anything for the shell:
#   - the tag still names the pinned commit
#   - every commit the ledger records is in the clone, since josuke rebuilds
#     each one in a worktree of the repository it runs in
#   - the tag's Makefile pins the josuke revision fwss/josuke.schema.json came from
#   - forge on PATH is the pinned Foundry version
#
# On success it prints two lines on stdout, a `cd` into the checkout's
# service_contracts/ and an `export JOSUKE_LEDGER=<ledger>`, so
#
#   out=$(scripts/fwss-checkout.sh ~/src/fwss-upstream) && eval "$out"
#   josuke verify -f "$JOSUKE_LEDGER"
#
# runs josuke against Forge's ledger. A bare `eval "$(...)"` returns 0 when the
# script fails and leaves the shell where it was. Upstream's helper scripts read
# JOSUKE_LEDGER; josuke itself needs `-f`, and without it reads upstream's own
# josuke.json in the checkout. Everything a person reads goes to stderr.
#
# Prerequisites:
#   - git and jq
#   - forge at the pinned version on PATH
#   - network access to the pinned repository, and nothing else: no keys, no RPC
set -euo pipefail

usage() {
  echo "usage: scripts/fwss-checkout.sh <dir>" >&2
  exit 2
}

case "${1-}" in
  -h|--help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") usage ;;
  -*) echo "unknown option: $1" >&2; exit 2 ;;
esac
[ $# -eq 1 ] || usage
DIR="$1"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="$ROOT/fwss/upstream.env"
LEDGER="$ROOT/fwss/josuke.json"

# shellcheck source=/dev/null
. "$PIN"
for name in FWSS_UPSTREAM_REPO FWSS_UPSTREAM_TAG FWSS_UPSTREAM_COMMIT FOUNDRY_VERSION JOSUKE_REVISION; do
  [ -n "${!name-}" ] || { echo "ERROR: $PIN does not set $name" >&2; exit 1; }
done

if [ -e "$DIR" ]; then
  git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "ERROR: $DIR exists and is not a git checkout" >&2; exit 1; }
  origin="$(git -C "$DIR" remote get-url origin 2>/dev/null || true)"
  [ "$origin" = "$FWSS_UPSTREAM_REPO" ] \
    || { echo "ERROR: $DIR has origin '$origin', expected $FWSS_UPSTREAM_REPO" >&2; exit 1; }
  [ "$(git -C "$DIR" rev-parse --is-shallow-repository)" = false ] \
    || { echo "ERROR: $DIR is a shallow clone; josuke needs every commit the ledger records" >&2; exit 1; }
  [ -z "$(git -C "$DIR" status --porcelain)" ] \
    || { echo "ERROR: $DIR has uncommitted changes" >&2; exit 1; }
  echo "Fetching $FWSS_UPSTREAM_REPO into $DIR" >&2
  git -C "$DIR" fetch --quiet --tags origin >&2
else
  echo "Cloning $FWSS_UPSTREAM_REPO into $DIR" >&2
  git clone --quiet --no-checkout "$FWSS_UPSTREAM_REPO" "$DIR" >&2
fi

tagged="$(git -C "$DIR" rev-parse --verify --quiet "refs/tags/$FWSS_UPSTREAM_TAG^{commit}" || true)"
[ "$tagged" = "$FWSS_UPSTREAM_COMMIT" ] || {
  echo "ERROR: tag $FWSS_UPSTREAM_TAG names '${tagged:-nothing}', the pin says $FWSS_UPSTREAM_COMMIT" >&2
  exit 1
}

git -C "$DIR" -c advice.detachedHead=false checkout --quiet --detach "$FWSS_UPSTREAM_COMMIT" >&2
git -C "$DIR" submodule update --quiet --init --recursive >&2

missing=0
while read -r commit; do
  git -C "$DIR" cat-file -e "$commit^{commit}" 2>/dev/null || {
    echo "ERROR: the ledger records commit $commit, which $FWSS_UPSTREAM_REPO does not have" >&2
    missing=1
  }
done < <(jq -r '[.. | .gitCommit? // empty] | unique | .[]' "$LEDGER")
[ "$missing" -eq 0 ] || exit 1

pinned_josuke="$(sed -n 's/^JOSUKE_REVISION *:= *\([^[:space:]]*\).*/\1/p' "$DIR/service_contracts/Makefile")"
[ "$pinned_josuke" = "$JOSUKE_REVISION" ] || {
  echo "ERROR: $FWSS_UPSTREAM_TAG pins josuke at '${pinned_josuke:-nothing}', fwss/josuke.schema.json is from $JOSUKE_REVISION." >&2
  echo "Copy josuke.schema.json from the new revision and update JOSUKE_REVISION in $PIN." >&2
  exit 1
}

# `forge --version` starts "forge Version: 1.7.1", and older releases add a
# "-v1.7.1" suffix.
forge_version="$(forge --version 2>/dev/null | head -n 1 || true)"
case "$forge_version" in
  "forge Version: ${FOUNDRY_VERSION#v}" | "forge Version: ${FOUNDRY_VERSION#v}-$FOUNDRY_VERSION") ;;
  *)
    echo "ERROR: forge on PATH reports '${forge_version:-nothing}', the pin is Foundry $FOUNDRY_VERSION." >&2
    echo "Install it with: foundryup --install $FOUNDRY_VERSION" >&2
    exit 1
    ;;
esac

echo "Ready: $DIR at $FWSS_UPSTREAM_TAG ($FWSS_UPSTREAM_COMMIT), ledger $LEDGER" >&2
printf 'cd %q\n' "$(cd "$DIR/service_contracts" && pwd)"
printf 'export JOSUKE_LEDGER=%q\n' "$LEDGER"
