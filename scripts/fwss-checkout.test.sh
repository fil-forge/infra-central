#!/usr/bin/env bash
# Tests for scripts/fwss-checkout.sh. Each case runs the real script in a scratch
# copy of the repo layout, against local git repositories standing in for
# upstream and for Forge's fork, with a stub forge first on PATH. Nothing
# reaches the network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fwss-checkout-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd)" # as the script prints it, without the doubled slash TMPDIR can leave
trap 'rm -rf "$WORK"' EXIT
failures=0

# Signing is off so a user's commit.gpgsign or tag.gpgsign cannot stall or fail a case.
gitq() { git -c user.name=test -c user.email=test@example.com -c init.defaultBranch=main -c commit.gpgsign=false -c tag.gpgsign=false "$@" >/dev/null; }

# The stand-in upstream: a release commit tagged v9.9.9 whose Makefile pins josuke
# at r1 and which holds a module and a library that imports it, and a later commit on main. The script reaches it by file:// URL, since git
# ignores --depth on a plain path and a shallow clone would then go unnoticed.
upstream="$WORK/upstream"
mkdir -p "$upstream/service_contracts"
gitq init --quiet "$upstream"
printf 'JOSUKE_REVISION := %s\n' r1 >"$upstream/service_contracts/Makefile"
mkdir -p "$upstream/service_contracts/src/modules"
echo 'contract X {}' >"$upstream/service_contracts/src/modules/X.sol"
mkdir -p "$upstream/service_contracts/src/lib"
printf 'import {X} from "../modules/X.sol";\nuint256 constant I = 1;\n' >"$upstream/service_contracts/src/lib/Imports.sol"
gitq -C "$upstream" add -A
gitq -C "$upstream" commit --quiet -m release
gitq -C "$upstream" tag v9.9.9
release="$(git -C "$upstream" rev-parse HEAD)"
gitq -C "$upstream" commit --quiet --allow-empty -m later
later="$(git -C "$upstream" rev-parse HEAD)"

# The stand-in fork, cloned from the stand-in upstream. Branch zero is the release
# with one contract source changed, plus a test, a doc and Markdown files, which
# are not build inputs. Branch bad also changes a module. Branch orphan shares no
# history with the release, and branch moved is the release without zero's commit.
# Branch ahead is zero with one more commit on top.
# Branch renamed moves the module onto the listed source. Branches mdimport and
# testimport make the listed source import a Markdown file under src/ and a test
# file, and branch plainimport imports test files with a plain import and an
# indented import *. Those import from a source the build adds. Branch multiimport
# makes Imports.sol, which the release has, also import a test file through an
# import split across lines, and branch bodyonly changes its body alone, with
# comments and a string that mention a test file.
fork="$WORK/fork"
gitq clone --quiet "file://$upstream" "$fork"
gitq -C "$fork" checkout --quiet -b zero "$release"
mkdir -p "$fork/service_contracts/src/lib" "$fork/service_contracts/test" "$fork/docs"
echo 'uint256 constant FEE = 0;' >"$fork/service_contracts/src/lib/PriceListUSDFC.sol"
echo test >"$fork/service_contracts/test/ZeroPieceFees.t.sol"
echo doc >"$fork/docs/zero-piece-fees.txt"
echo notes >"$fork/service_contracts/NOTES.md"
echo readme >"$fork/README.md"
gitq -C "$fork" add -A
gitq -C "$fork" commit --quiet -m zero
fork_good="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b bad
mkdir -p "$fork/service_contracts/src/modules"
echo module >"$fork/service_contracts/src/modules/X.sol"
gitq -C "$fork" add -A
gitq -C "$fork" commit --quiet -m bad
fork_bad="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet --orphan orphan
gitq -C "$fork" commit --quiet -m orphan
fork_orphan="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b moved "$release"
gitq -C "$fork" commit --quiet --allow-empty -m moved
fork_moved="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b ahead "$fork_good"
gitq -C "$fork" commit --quiet --allow-empty -m ahead
fork_ahead="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b renamed "$release"
mkdir -p "$fork/service_contracts/src/lib"
gitq -C "$fork" mv service_contracts/src/modules/X.sol service_contracts/src/lib/PriceListUSDFC.sol
gitq -C "$fork" commit --quiet -m renamed
fork_renamed="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b mdimport "$fork_good"
echo 'uint256 constant F = 1;' >"$fork/service_contracts/src/lib/Fees.md"
printf 'import {F} from "./Fees.md";\nuint256 constant FEE = F;\n' >"$fork/service_contracts/src/lib/PriceListUSDFC.sol"
gitq -C "$fork" add -A
gitq -C "$fork" commit --quiet -m mdimport
fork_mdimport="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b testimport "$fork_good"
echo 'uint256 constant T = 1;' >"$fork/service_contracts/test/Helper.sol"
printf 'import {T} from "../../test/Helper.sol";\nuint256 constant FEE = T;\n' >"$fork/service_contracts/src/lib/PriceListUSDFC.sol"
gitq -C "$fork" add -A
gitq -C "$fork" commit --quiet -m testimport
fork_testimport="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b plainimport "$fork_good"
echo 'uint256 constant T = 1;' >"$fork/service_contracts/test/Plain.sol"
echo 'uint256 constant S = 1;' >"$fork/service_contracts/test/Star.sol"
printf 'import "../../test/Plain.sol";\n    import * as Star from "../../test/Star.sol";\nuint256 constant FEE = T;\n' \
  >"$fork/service_contracts/src/lib/PriceListUSDFC.sol"
gitq -C "$fork" add -A
gitq -C "$fork" commit --quiet -m plainimport
fork_plainimport="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b multiimport "$release"
printf 'import {X} from "../modules/X.sol";\nimport {T} from\n  "../../test/Helper.sol";\nuint256 constant I = T;\n' \
  >"$fork/service_contracts/src/lib/Imports.sol"
gitq -C "$fork" commit --quiet -am multiimport
fork_multiimport="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" checkout --quiet -b bodyonly "$release"
printf '%s\n' '// import "../../test/Helper.sol";' 'import {X}' '  from "../modules/X.sol"; /* import "./Notes.md"; */' \
  'string constant S = "import \"../../test/Helper.sol\";";' 'uint256 constant I = 2;' \
  >"$fork/service_contracts/src/lib/Imports.sol"
gitq -C "$fork" commit --quiet -am bodyonly
fork_bodyonly="$(git -C "$fork" rev-parse HEAD)"
gitq -C "$fork" tag forge-zero "$fork_good"

# record <id> <status> <ref> <commit> [reviewBy] [base commit] [source]: one
# record of forge-builds.json, built on v9.9.9 and changing PriceListUSDFC.sol
# or the given source.
record() {
  jq -n --arg id "$1" --arg status "$2" --arg ref "$3" --arg commit "$4" \
    --arg review "${5:-2099-12-31}" --arg base "${6:-$release}" --arg repo "file://$fork" \
    --arg source "${7:-service_contracts/src/lib/PriceListUSDFC.sol}" '
    {id: $id, status: $status, base: {tag: "v9.9.9", commit: $base},
     forge: {repo: $repo, ref: $ref, commit: $commit},
     sources: [$source], reviewBy: $review}
    + if $status == "retired" then {retiredOn: "2026-01-01"} else {} end'
}

mkdir "$WORK/bin"
cat >"$WORK/bin/forge" <<'EOF'
#!/usr/bin/env bash
echo "forge Version: ${STUB_FORGE_VERSION:-1.2.3}"
EOF
chmod +x "$WORK/bin/forge"
export PATH="$WORK/bin:$PATH"

# new_tree <commit the tag should name> <josuke revision> <ledger commits>
# [<selected Forge build> <records, one per argument>...]: a scratch copy of
# the repo layout with its own pin, ledger and Forge build records. The first
# ledger commit is the proxy's current state, and the rest are in its history.
new_tree() {
  local tree
  tree="$(mktemp -d "$WORK/tree.XXXXXX")"
  mkdir -p "$tree/scripts" "$tree/fwss"
  cp "$here/fwss-checkout.sh" "$tree/scripts/"
  cat >"$tree/fwss/upstream.env" <<EOF
FWSS_UPSTREAM_REPO=file://$upstream
FWSS_UPSTREAM_TAG=v9.9.9
FWSS_UPSTREAM_COMMIT=$1
FWSS_FORGE_BUILD=${4-}
FOUNDRY_VERSION=v1.2.3
JOSUKE_REVISION=$2
EOF
  jq -n --arg commits "$3" '($commits | split(" ")) as $c
    | [{deployments: {"1": {current: {gitCommit: $c[0]},
        history: ([$c[1:][] | {key: ., value: {gitCommit: .}}] | from_entries)}}}]' >"$tree/fwss/josuke.json"
  if [ $# -gt 4 ]; then printf '%s\n' "${@:5}"; fi | jq -s . >"$tree/fwss/forge-builds.json"
  echo "$tree"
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

# A fresh clone lands on the release with the full history, and prints the lines
# that move the shell into it with JOSUKE_LEDGER set.
tree="$(new_tree "$release" r1 "$release")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone" 2>/dev/null)" || status=$?
expect "a fresh clone exports the ledger" 0 "$status" "$out" "export JOSUKE_LEDGER=$tree/fwss/josuke.json"
expect "a fresh clone moves into service_contracts" 0 "$status" "$out" "cd $WORK/clone/service_contracts"
head="$(git -C "$WORK/clone" rev-parse HEAD 2>&1 || true)"
expect "a fresh clone checks out the pinned commit" 0 "$status" "$head" "$release"
has_later=0
git -C "$WORK/clone" cat-file -e "$later^{commit}" 2>/dev/null || has_later=1
expect "a fresh clone keeps commits beyond the tag" 0 "$has_later" "" ""

# Running it again on the same clone fetches and succeeds.
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone" 2>&1)" || status=$?
expect "an existing clone is reused" 0 "$status" "$out" "Fetching"

# An existing clone with an uncommitted change is left alone.
echo edit >>"$WORK/clone/service_contracts/Makefile"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone" 2>&1)" || status=$?
expect "an existing clone with uncommitted changes fails" 1 "$status" "$out" "uncommitted changes"

# A ledger commit the upstream does not have stops before anything is printed.
tree="$(new_tree "$release" r1 "$(printf 'f%.0s' {1..40})")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-missing" 2>&1)" || status=$?
expect "a ledger commit missing upstream fails" 1 "$status" "$out" "records commit $(printf 'f%.0s' {1..40})"

# A tag that names another commit than the pin fails.
tree="$(new_tree "$later" r1 "$release")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-moved" 2>&1)" || status=$?
expect "a tag that moved fails" 1 "$status" "$out" "tag v9.9.9 names '$release'"

# A release that pins another josuke than the schema came from fails.
tree="$(new_tree "$release" r2 "$release")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-josuke" 2>&1)" || status=$?
expect "a josuke revision other than the schema's fails" 1 "$status" "$out" "pins josuke at 'r1'"

# A forge other than the pinned Foundry fails.
tree="$(new_tree "$release" r1 "$release")"
status=0
out="$(STUB_FORGE_VERSION=1.4.4-v1.4.4 "$tree/scripts/fwss-checkout.sh" "$WORK/clone-forge" 2>&1)" || status=$?
expect "a forge at another version fails" 1 "$status" "$out" "foundryup --install v1.2.3"

# A shallow clone cannot rebuild the ledger's older commits.
git clone --quiet --depth 1 "file://$upstream" "$WORK/shallow"
git -C "$WORK/shallow" remote set-url origin "file://$upstream"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/shallow" 2>&1)" || status=$?
expect "a shallow clone fails" 1 "$status" "$out" "shallow clone"

# A selected Forge build is fetched from the fork and checked out, and its
# commit is kept under a ref of its own.
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-fb" 2>&1)" || status=$?
expect "a selected Forge build is ready" 0 "$status" "$out" "at Forge build fb ($fork_good), on v9.9.9"
head="$(git -C "$WORK/clone-fb" rev-parse HEAD 2>&1 || true)"
expect "a selected Forge build is checked out" 0 "$status" "$head" "$fork_good"
kept="$(git -C "$WORK/clone-fb" rev-parse refs/forge-builds/fb/commit 2>&1 || true)"
expect "a Forge build's commit is kept under a ref" 0 "$status" "$kept" "$fork_good"

# Back on upstream, a retired build the ledger's history names is still fetched,
# since josuke rebuilds it.
tree="$(new_tree "$release" r1 "$release $fork_good" "" "$(record fb retired refs/heads/zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-history" 2>&1)" || status=$?
expect "a build in the ledger's history is fetched" 0 "$status" "$out" "Fetching Forge build fb"
head="$(git -C "$WORK/clone-history" rev-parse HEAD 2>&1 || true)"
expect "the upstream pin is checked out when no build is selected" 0 "$status" "$head" "$release"

# A ledger commit outside upstream's history that no record names fails, even
# when the clone has it from an earlier run.
tree="$(new_tree "$release" r1 "$release $fork_good")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-fb" 2>&1)" || status=$?
expect "a ledger commit with no record fails" 1 "$status" "$out" "commit $fork_good, which is not in file://$upstream's history"

# Neither a tag the fork has on the build, which a fetch of the fork could
# bring along, nor a local tag on it makes an unrecorded commit upstream's.
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/tags/forge-zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-tagged" 2>&1)" || status=$?
expect "a build named by a fork tag is ready" 0 "$status" "$out" "Ready"
git -C "$WORK/clone-tagged" tag stray "$fork_good"
tree="$(new_tree "$release" r1 "$release $fork_good")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-tagged" 2>&1)" || status=$?
expect "a tagged ledger commit with no record fails" 1 "$status" "$out" "commit $fork_good, which is not in file://$upstream's history"

# The selected build must be recorded, active, on the pinned release and within
# its review date. These fail before any clone.
tree="$(new_tree "$release" r1 "$release" nope "$(record fb active refs/heads/zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-none" 2>&1)" || status=$?
expect "an unrecorded build fails" 1 "$status" "$out" "selects Forge build nope, which"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb retired refs/heads/zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-none" 2>&1)" || status=$?
expect "a retired build fails" 1 "$status" "$out" "which is retired"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/zero "$fork_good" 2026-06-30)")"
status=0
out="$(FWSS_TODAY=2026-07-01 "$tree/scripts/fwss-checkout.sh" "$WORK/clone-none" 2>&1)" || status=$?
expect "a build past its review date fails" 1 "$status" "$out" "due for review by 2026-06-30"
status=0
out="$(FWSS_TODAY=2026-06-30 "$tree/scripts/fwss-checkout.sh" "$WORK/clone-due" 2>&1)" || status=$?
expect "a build on its review date passes" 0 "$status" "$out" "Ready"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/zero "$fork_good" "" "$later")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-none" 2>&1)" || status=$?
expect "a build on another release fails" 1 "$status" "$out" "is built on v9.9.9 ($later)"
cloned=0
[ ! -e "$WORK/clone-none" ] || cloned=1
expect "the record checks run before any clone" 0 "$cloned" "" ""

# An active build past its review date that is not selected only warns.
tree="$(new_tree "$release" r1 "$release" "" "$(record fb active refs/heads/zero "$fork_good" 2026-06-30)")"
status=0
out="$(FWSS_TODAY=2026-07-01 "$tree/scripts/fwss-checkout.sh" "$WORK/clone-warn" 2>&1)" || status=$?
expect "an unselected build past its review date warns" 0 "$status" "$out" "WARNING: active Forge build fb"

# The fork's own checks: the ref names the commit, the commit descends
# from the base, and it changes no build input beyond the record's sources.
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/bad "$fork_bad")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-bad" 2>&1)" || status=$?
expect "a build that changes an unlisted source fails" 1 "$status" "$out" "service_contracts/src/modules/X.sol"
others="$(grep -c -e ZeroPieceFees.t.sol -e zero-piece-fees.txt -e NOTES.md -e README.md <<<"$out" || true)"
expect "tests, docs and Markdown are not build inputs" 0 "$others" "" ""

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/orphan "$fork_orphan")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-orphan" 2>&1)" || status=$?
expect "a build that does not descend from its base fails" 1 "$status" "$out" "does not descend from its base v9.9.9"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/moved "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-moved-ref" 2>&1)" || status=$?
expect "a ref that no longer holds the commit fails" 1 "$status" "$out" "refs/heads/moved of file://$fork is at $fork_moved, and Forge build fb records $fork_good"

# A branch that moved past the recorded commit still contains it, and fails:
# the record no longer names the build the branch holds.
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/ahead "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-ahead" 2>&1)" || status=$?
expect "a ref past the recorded commit fails" 1 "$status" "$out" "refs/heads/ahead of file://$fork is at $fork_ahead, and Forge build fb records $fork_good"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/gone "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-gone" 2>&1)" || status=$?
expect "a ref the fork lacks fails" 1 "$status" "$out" "cannot fetch refs/heads/gone"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/renamed "$fork_renamed")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-renamed" 2>&1)" || status=$?
expect "a build that moves an unlisted source onto a listed one fails" 1 "$status" "$out" "service_contracts/src/modules/X.sol"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/mdimport "$fork_mdimport")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-mdimport" 2>&1)" || status=$?
expect "a Markdown file under src is a build input" 1 "$status" "$out" "service_contracts/src/lib/Fees.md"
expect "a build that imports a Markdown file fails" 1 "$status" "$out" "./Fees.md"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/testimport "$fork_testimport")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-testimport" 2>&1)" || status=$?
expect "a build that imports a test file fails" 1 "$status" "$out" "../../test/Helper.sol"

tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/plainimport "$fork_plainimport")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-plainimport" 2>&1)" || status=$?
expect "a build with a plain import of a test file fails" 1 "$status" "$out" "../../test/Plain.sol"
expect "a build with an indented import * of a test file fails" 1 "$status" "$out" "../../test/Star.sol"

tree="$(new_tree "$release" r1 "$release" fb \
  "$(record fb active refs/heads/multiimport "$fork_multiimport" "" "" service_contracts/src/lib/Imports.sol)")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-multiimport" 2>&1)" || status=$?
expect "a build that adds an import split across lines fails" 1 "$status" "$out" "+ ../../test/Helper.sol"

tree="$(new_tree "$release" r1 "$release" fb \
  "$(record fb active refs/heads/bodyonly "$fork_bodyonly" "" "" service_contracts/src/lib/Imports.sol)")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-bodyonly" 2>/dev/null)" || status=$?
expect "a build that changes only a listed file's body passes" 0 "$status" "$out" "cd $WORK/clone-bodyonly/service_contracts"

# A build the ledger names must be on a release upstream tags as the record says.
tree="$(new_tree "$release" r1 "$release $fork_good" "" "$(record fb retired refs/heads/zero "$fork_good" "" "$later")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-basetag" 2>&1)" || status=$?
expect "a record whose base tag names another commit fails" 1 "$status" "$out" "built on v9.9.9 ($later), which file://$upstream does not tag"

# A clone left by a run that failed before its checkout is reused once the
# record is fixed.
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/bad "$fork_bad")")"
"$tree/scripts/fwss-checkout.sh" "$WORK/clone-retry" >/dev/null 2>&1 || true
tree="$(new_tree "$release" r1 "$release" fb "$(record fb active refs/heads/zero "$fork_good")")"
status=0
out="$("$tree/scripts/fwss-checkout.sh" "$WORK/clone-retry" 2>&1)" || status=$?
expect "a clone a failed run left is reused" 0 "$status" "$out" "Ready"

if [ "$failures" -ne 0 ]; then
  echo "$failures case(s) failed" >&2
  exit 1
fi
