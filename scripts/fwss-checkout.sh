#!/usr/bin/env bash
# Prepare a checkout of filecoin-services at the build fwss/upstream.env pins,
# for running upstream's deploy scripts and josuke against Forge's ledger,
# fwss/josuke.json. That build is the pinned upstream release, or the Forge
# build of it that FWSS_FORGE_BUILD names in fwss/forge-builds.json.
#
# Usage:
#   scripts/fwss-checkout.sh <dir>
#
# Clones the pinned upstream repository into <dir> with its full history, or
# fetches into a clone already there. It also fetches each Forge build the pin
# selects or the ledger names, from the repository and ref its record gives,
# and keeps its commit under refs/forge-builds/<id>/commit. It checks out the
# selected build with every submodule, and checks these before it prints
# anything for the shell:
#   - the upstream tag still names the pinned commit
#   - a selected Forge build is recorded, active, built on the pinned release
#     and not past its reviewBy date
#   - each Forge build's ref names exactly its commit, the commit descends
#     from its base, and it changes no build input beyond the record's
#     sources; everything outside service_contracts/test/, docs/, .github/ and
#     Markdown files outside service_contracts/src/ is a build input
#   - each listed source imports the same paths at the build as at its base;
#     a new one imports only .sol files outside test/, docs/ and .github/
#   - every commit the ledger records is in the clone, since josuke rebuilds
#     each one in a worktree of the repository it runs in, and is in upstream's
#     history or is a recorded Forge build. Upstream's history is what this run
#     fetched from the pinned repository into refs/fwss-upstream/, so a stray
#     local tag or a branch upstream deleted does not count
#   - the checkout's Makefile pins the josuke revision fwss/josuke.schema.json
#     came from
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
# FWSS_TODAY=<YYYY-MM-DD> replaces today's UTC date in the reviewBy check.
#
# Prerequisites:
#   - git and jq
#   - forge at the pinned version on PATH
#   - network access to the pinned repositories, and nothing else: no keys, no RPC
set -euo pipefail

usage() {
  echo "usage: scripts/fwss-checkout.sh <dir>" >&2
  exit 2
}

case "${1-}" in
  -h|--help) sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") usage ;;
  -*) echo "unknown option: $1" >&2; exit 2 ;;
esac
[ $# -eq 1 ] || usage
DIR="$1"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="$ROOT/fwss/upstream.env"
LEDGER="$ROOT/fwss/josuke.json"
BUILDS="$ROOT/fwss/forge-builds.json"
TODAY="${FWSS_TODAY:-$(date -u +%F)}"

# shellcheck source=/dev/null
. "$PIN"
for name in FWSS_UPSTREAM_REPO FWSS_UPSTREAM_TAG FWSS_UPSTREAM_COMMIT FOUNDRY_VERSION JOSUKE_REVISION; do
  [ -n "${!name-}" ] || { echo "ERROR: $PIN does not set $name" >&2; exit 1; }
done
FWSS_FORGE_BUILD="${FWSS_FORGE_BUILD-}"

# The selected Forge build's record, checked before anything touches the
# network. ISO dates compare as strings.
target="$FWSS_UPSTREAM_COMMIT"
build_name="$FWSS_UPSTREAM_TAG"
if [ -n "$FWSS_FORGE_BUILD" ]; then
  record="$(jq -c --arg id "$FWSS_FORGE_BUILD" '.[] | select(.id == $id)' "$BUILDS")"
  [ -n "$record" ] || { echo "ERROR: $PIN selects Forge build $FWSS_FORGE_BUILD, which $BUILDS does not record" >&2; exit 1; }
  status="$(jq -r .status <<<"$record")"
  [ "$status" = active ] || { echo "ERROR: $PIN selects Forge build $FWSS_FORGE_BUILD, which is $status" >&2; exit 1; }
  [ "$(jq -r '.base.tag + " " + .base.commit' <<<"$record")" = "$FWSS_UPSTREAM_TAG $FWSS_UPSTREAM_COMMIT" ] || {
    echo "ERROR: Forge build $FWSS_FORGE_BUILD is built on $(jq -r '.base.tag + " (" + .base.commit + ")"' <<<"$record"), and $PIN pins $FWSS_UPSTREAM_TAG ($FWSS_UPSTREAM_COMMIT)" >&2
    exit 1
  }
  review_by="$(jq -r .reviewBy <<<"$record")"
  if [[ "$TODAY" > "$review_by" ]]; then
    echo "ERROR: Forge build $FWSS_FORGE_BUILD was due for review by $review_by." >&2
    echo "Extend reviewBy in $BUILDS in a pull request that says why, or return to upstream (docs/fwss-upgrade.md, \"Coming off a Forge build\")." >&2
    exit 1
  fi
  target="$(jq -r .forge.commit <<<"$record")"
  build_name="Forge build $FWSS_FORGE_BUILD"
fi
while read -r id review_by; do
  echo "WARNING: active Forge build $id was due for review by $review_by" >&2
done < <(jq -r --arg today "$TODAY" --arg sel "$FWSS_FORGE_BUILD" \
  '.[] | select(.status == "active" and .id != $sel and .reviewBy < $today) | "\(.id) \(.reviewBy)"' "$BUILDS")

if [ -e "$DIR" ]; then
  git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "ERROR: $DIR exists and is not a git checkout" >&2; exit 1; }
  origin="$(git -C "$DIR" remote get-url origin 2>/dev/null || true)"
  [ "$origin" = "$FWSS_UPSTREAM_REPO" ] \
    || { echo "ERROR: $DIR has origin '$origin', expected $FWSS_UPSTREAM_REPO" >&2; exit 1; }
  [ "$(git -C "$DIR" rev-parse --is-shallow-repository)" = false ] \
    || { echo "ERROR: $DIR is a shallow clone; josuke needs every commit the ledger records" >&2; exit 1; }
  # A clone an earlier run left before its checkout has no index yet, and
  # reports every file as deleted.
  [ ! -e "$(git -C "$DIR" rev-parse --absolute-git-dir)/index" ] || [ -z "$(git -C "$DIR" status --porcelain)" ] \
    || { echo "ERROR: $DIR has uncommitted changes" >&2; exit 1; }
  echo "Fetching $FWSS_UPSTREAM_REPO into $DIR" >&2
  git -C "$DIR" fetch --quiet --tags origin >&2
else
  echo "Cloning $FWSS_UPSTREAM_REPO into $DIR" >&2
  git clone --quiet --no-checkout "$FWSS_UPSTREAM_REPO" "$DIR" >&2
fi
# Upstream's branches and tags as the pinned repository has them now, in a
# namespace nothing else writes, for the tag and history checks below.
git -C "$DIR" fetch --quiet --prune --no-tags origin \
  '+refs/heads/*:refs/fwss-upstream/heads/*' '+refs/tags/*:refs/fwss-upstream/tags/*' >&2

tagged="$(git -C "$DIR" rev-parse --verify --quiet "refs/fwss-upstream/tags/$FWSS_UPSTREAM_TAG^{commit}" || true)"
[ "$tagged" = "$FWSS_UPSTREAM_COMMIT" ] || {
  echo "ERROR: tag $FWSS_UPSTREAM_TAG names '${tagged:-nothing}', the pin says $FWSS_UPSTREAM_COMMIT" >&2
  exit 1
}

# Each Forge build the pin selects or the ledger names, history included: josuke
# rebuilds every commit the ledger records. The ref is fetched without tags, so
# the fork's copies of upstream tags stay out of the clone.
bad=0

# solidity_imports: the path of every import statement in the Solidity source
# on stdin, one per line, sorted and unique. It reads tokens, not lines, so
# layout does not matter: comments are skipped, string literals are read
# whole, and the path is the first string literal between the import keyword
# and its semicolon, which covers import "f";, import "f" as X;,
# import * as X from "f"; and import {X} from "f";. Escapes stay as written.
solidity_imports() {
  awk '
    function word() { if (w == "import") { imp = 1; path = "" } w = "" }
    {
      line = $0; n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1); d = substr(line, i + 1, 1)
        if (st == 1) { if (c == "*" && d == "/") { st = 0; i++ } continue }
        if (st == 2) {
          if (c == "\\") { lit = lit c d; i++ }
          else if (c == q) { st = 0; if (imp && path == "") path = lit }
          else lit = lit c
          continue
        }
        if (c ~ /[A-Za-z0-9_$]/) { w = w c; continue }
        word()
        if (c == "/" && d == "/") break
        if (c == "/" && d == "*") { st = 1; i++ }
        else if (c == "\"" || c == "\047") { st = 2; q = c; lit = "" }
        else if (c == ";" && imp) { if (path != "") print path; imp = 0 }
      }
      if (st == 0) word()
    }' | LC_ALL=C sort -u
}

# file_imports <commit> <path>: the imports of path at commit, or nothing
# when commit has no such file.
file_imports() {
  git -C "$DIR" show "$1:$2" 2>/dev/null | solidity_imports
}
while IFS=$'\t' read -r id repo ref commit base base_tag; do
  echo "Fetching Forge build $id from $repo $ref" >&2
  git -C "$DIR" fetch --quiet --no-tags "$repo" "+$ref:refs/forge-builds/$id/ref" >&2 || {
    echo "ERROR: cannot fetch $ref of $repo for Forge build $id" >&2
    bad=1
    continue
  }
  # The ref must name the recorded commit itself. A branch that moved on
  # means the record is stale, even when the branch still contains it.
  tip="$(git -C "$DIR" rev-parse --verify --quiet "refs/forge-builds/$id/ref^{commit}" || true)"
  [ "$tip" = "$commit" ] || {
    echo "ERROR: $ref of $repo is at ${tip:-nothing}, and Forge build $id records $commit." >&2
    echo "Point the record at the ref's commit if no ledger state names the build yet, or record that commit as a new build (docs/fwss-upgrade.md, \"Running a Forge build\")." >&2
    bad=1
    continue
  }
  git -C "$DIR" update-ref "refs/forge-builds/$id/commit" "$commit"
  [ "$(git -C "$DIR" rev-parse --verify --quiet "refs/fwss-upstream/tags/$base_tag^{commit}" || true)" = "$base" ] || {
    echo "ERROR: Forge build $id is built on $base_tag ($base), which $FWSS_UPSTREAM_REPO does not tag" >&2
    bad=1
    continue
  }
  git -C "$DIR" merge-base --is-ancestor "$base" "$commit" || {
    echo "ERROR: Forge build $id ($commit) does not descend from its base $base_tag ($base)" >&2
    bad=1
    continue
  }
  # Solidity can import any file, so Markdown under src/ is a build input.
  # A loop rather than mapfile, which macOS's bash 3.2 lacks. The schema
  # keeps spaces and newlines out of sources.
  sources=()
  while read -r source; do sources+=("$source"); done \
    < <(jq -r --arg id "$id" '.[] | select(.id == $id) | .sources[]' "$BUILDS")
  unlisted="$(comm -23 \
    <(git -C "$DIR" diff --no-renames --name-only "$base" "$commit" -- . \
        ':(exclude)service_contracts/test' ':(exclude)docs' ':(exclude).github' \
        | awk '!/\.md$/ || /^service_contracts\/src\//' | sort) \
    <(printf '%s\n' "${sources[@]}" | sort))"
  [ -z "$unlisted" ] || {
    echo "ERROR: Forge build $id changes build inputs its record does not list in sources:" >&2
    echo "$unlisted" >&2
    bad=1
  }
  # The excluded files must not reach the build through an import. A listed
  # source the base has may change its body but must import exactly what it
  # imports at the base. One the build adds has no base to match, so each of
  # its imports must be a .sol path with no escape and no test, docs or
  # .github directory in it, which any relative path into those trees has.
  for source in "${sources[@]}"; do
    if git -C "$DIR" cat-file -e "$base:$source" 2>/dev/null; then
      changed="$(LC_ALL=C comm -3 <(file_imports "$base" "$source") <(file_imports "$commit" "$source") \
        | awk -F '\t' '{ print ($1 != "" ? "- " $1 : "+ " $2) }')"
      [ -z "$changed" ] || {
        echo "ERROR: Forge build $id changes what $source imports (- base only, + build only):" >&2
        echo "$changed" >&2
        bad=1
      }
    else
      unsafe="$(file_imports "$commit" "$source" | awk -F / '
        { ok = /\.sol$/ && index($0, "\\") == 0
          for (i = 1; i <= NF; i++) if ($i == "test" || $i == "docs" || $i == ".github") ok = 0
          if (!ok) print }' || true)"
      [ -z "$unsafe" ] || {
        echo "ERROR: Forge build $id adds $source, which imports files that are not build inputs:" >&2
        echo "$unsafe" >&2
        bad=1
      }
    fi
  done
done < <(jq -r --slurpfile ledger "$LEDGER" --arg sel "$FWSS_FORGE_BUILD" '
  ([$ledger[0] | .. | .gitCommit? // empty] | unique) as $named
  | .[] | select(.id == $sel or (.forge.commit | IN($named[])))
  | [.id, .forge.repo, .forge.ref, .forge.commit, .base.commit, .base.tag] | @tsv' "$BUILDS")
[ "$bad" -eq 0 ] || exit 1

git -C "$DIR" -c advice.detachedHead=false checkout --quiet --detach "$target" >&2
git -C "$DIR" submodule update --quiet --init --recursive >&2

# A commit that no record names must be upstream's: reachable from one of its
# tags or branches.
missing=0
while read -r commit; do
  if ! git -C "$DIR" cat-file -e "$commit^{commit}" 2>/dev/null; then
    echo "ERROR: the ledger records commit $commit, which neither $FWSS_UPSTREAM_REPO nor a Forge build in $BUILDS has" >&2
    missing=1
  elif [ -z "$(jq -r --arg c "$commit" '.[] | select(.forge.commit == $c) | .id' "$BUILDS")" ] &&
    [ -z "$(git -C "$DIR" for-each-ref --count=1 --contains "$commit" --format=x refs/fwss-upstream)" ]; then
    echo "ERROR: the ledger records commit $commit, which is not in $FWSS_UPSTREAM_REPO's history and no record in $BUILDS names" >&2
    missing=1
  fi
done < <(jq -r '[.. | .gitCommit? // empty] | unique | .[]' "$LEDGER")
[ "$missing" -eq 0 ] || exit 1

pinned_josuke="$(sed -n 's/^JOSUKE_REVISION *:= *\([^[:space:]]*\).*/\1/p' "$DIR/service_contracts/Makefile")"
[ "$pinned_josuke" = "$JOSUKE_REVISION" ] || {
  echo "ERROR: $build_name pins josuke at '${pinned_josuke:-nothing}', fwss/josuke.schema.json is from $JOSUKE_REVISION." >&2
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

echo "Ready: $DIR at $build_name ($target), on $FWSS_UPSTREAM_TAG, ledger $LEDGER" >&2
printf 'cd %q\n' "$(cd "$DIR/service_contracts" && pwd)"
printf 'export JOSUKE_LEDGER=%q\n' "$LEDGER"
