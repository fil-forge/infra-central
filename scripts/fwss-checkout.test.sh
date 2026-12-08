#!/usr/bin/env bash
# Tests for scripts/fwss-checkout.sh. Each case runs the real script in a scratch
# copy of the repo layout, against a local git repository standing in for
# upstream, with a stub forge first on PATH. Nothing reaches the network.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fwss-checkout-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd)" # as the script prints it, without the doubled slash TMPDIR can leave
trap 'rm -rf "$WORK"' EXIT
failures=0

gitq() { git -c user.name=test -c user.email=test@example.com -c init.defaultBranch=main "$@" >/dev/null; }

# The stand-in upstream: a release commit tagged v9.9.9 whose Makefile pins josuke
# at r1, and a later commit on main. The script reaches it by file:// URL, since git
# ignores --depth on a plain path and a shallow clone would then go unnoticed.
upstream="$WORK/upstream"
mkdir -p "$upstream/service_contracts"
gitq init --quiet "$upstream"
printf 'JOSUKE_REVISION := %s\n' r1 >"$upstream/service_contracts/Makefile"
gitq -C "$upstream" add -A
gitq -C "$upstream" commit --quiet -m release
gitq -C "$upstream" tag v9.9.9
release="$(git -C "$upstream" rev-parse HEAD)"
gitq -C "$upstream" commit --quiet --allow-empty -m later
later="$(git -C "$upstream" rev-parse HEAD)"

mkdir "$WORK/bin"
cat >"$WORK/bin/forge" <<'EOF'
#!/usr/bin/env bash
echo "forge Version: ${STUB_FORGE_VERSION:-1.2.3}"
EOF
chmod +x "$WORK/bin/forge"
export PATH="$WORK/bin:$PATH"

# new_tree <commit the tag should name> <josuke revision> <ledger commit> — a
# scratch copy of the repo layout with its own pin and ledger.
new_tree() {
  local tree
  tree="$(mktemp -d "$WORK/tree.XXXXXX")"
  mkdir -p "$tree/scripts" "$tree/fwss"
  cp "$here/fwss-checkout.sh" "$tree/scripts/"
  cat >"$tree/fwss/upstream.env" <<EOF
FWSS_UPSTREAM_REPO=file://$upstream
FWSS_UPSTREAM_TAG=v9.9.9
FWSS_UPSTREAM_COMMIT=$1
FOUNDRY_VERSION=v1.2.3
JOSUKE_REVISION=$2
EOF
  printf '[{"deployments": {"1": {"current": {"gitCommit": "%s"}}}}]\n' "$3" >"$tree/fwss/josuke.json"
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

if [ "$failures" -ne 0 ]; then
  echo "$failures case(s) failed" >&2
  exit 1
fi
