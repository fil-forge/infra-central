# FWSS runs upstream releases, with recorded, time-limited Forge builds as exceptions

Forge's FilecoinWarmStorageService (FWSS) proxies run modules built from a FilOzone/filecoin-services
release tag, as [2026-12-fwss-operations-from-upstream.md](2026-12-fwss-operations-from-upstream.md)
decided, unless `fwss/forge-builds.json` records an exception. An exception is a Forge build: a commit
in [fil-forge/filecoin-services](https://github.com/fil-forge/filecoin-services) that descends from an
upstream release and changes named contract sources. Forge runs one while a change it needs waits on
upstream, and comes off it when upstream ships the change. This replaces the earlier record's rule that
every module comes from an upstream tag.

The first exception is the zero piece-fee build of v1.7.0, below.

## What an exception records

Each Forge build has a record in `fwss/forge-builds.json`, checked against
`fwss/forge-builds.schema.json`:

- the upstream release it is built on, by tag and commit
- the fork repository, the ref that holds the build, and the build's commit
- the contract sources it changes, and the modules whose bytecode differs from the release's
- why Forge runs it, and the upstream issue or pull request that would make it unnecessary
- the exit: the upstream change that ends it, and how Forge's proxies move back
- a review-by date
- the proxies it applies to, by chain and address, or by chain alone for a proxy not yet deployed
- its status: `active` while a proxy runs it or is about to, `retired` once none does

`FWSS_FORGE_BUILD` in `fwss/upstream.env` selects an active build by id, or is empty to build the
release itself. A retired record stays in the file while the ledger names its commit, because josuke
rebuilds every commit the ledger records, history included.

## What checks it

- **`make check`** fails when the pin selects a build with no record, a retired one, or one built on
  another release than the pin; when a proxy's current or proposed state in `fwss/josuke.json` is a
  build whose record is retired, does not list that proxy, or names the build by a branch, where it
  must name a tag; when a proposal onto a build redeploys other modules than its record lists; when an active
  record is neither selected nor in use; and when a proposed state was built from another commit than
  the pin selects. The last catches a `josuke deploy` run from the wrong checkout, which would move a
  proxy onto or off a Forge build without anyone choosing to.
- **`scripts/fwss-checkout.sh`** fetches each build the pin selects or the ledger names from the ref
  its record gives. It refuses a build whose ref names another commit than the recorded one, whose commit
  does not descend from the recorded release, or whose diff from that release changes a build input
  the record does not list or adds an import of a file that is not one. Tests, docs and Markdown
  files outside the contract sources are not build inputs. It refuses a selected
  build past its review-by date, and a ledger commit that is neither in upstream's history nor a
  recorded build.

The checkout runs before every contract step in [docs/fwss-upgrade.md](../fwss-upgrade.md), so an
exception past its date stops the next deploy, upgrade or verification from its build until a pull
request extends the date with a reason or Forge comes off the build. Nothing runs on the date itself:
a build that needs no contract step is checked the next time someone runs the checkout.

## Why exceptions are recorded and dated

Forge ran its proxies from a fork until December 2026. The fork's `main` carried no contract change, but
nothing showed that without a diff against upstream, and nothing bounded how long a change would stay.
A record names the files a build may change, the checkout script holds the build to them, and the
review-by date makes the first contract step after it settle whether the build is still needed.
Forge expects to need such builds again, so the mechanism is general and the zero piece-fee build is
its first use.

A Forge build keeps josuke's guarantees. A josuke deployment state records one commit, and `josuke
deploy` reuses every module whose initcode is unchanged. The build compiles with `bytecode_hash =
"none"` and `cbor_metadata = false`, so modules the change does not reach rebuild byte for byte from
the build's commit and stay at their release deployments. From josuke's source, `josuke verify` and
`josuke check` are expected to pass on a ledger whose current state is a Forge build, from a checkout
of that build. Step 3 of the runbook's procedure, the anvil rehearsal, is the check that confirms it
before any deploy.

## The zero piece-fee build of v1.7.0

The build is `forge/zero-fees-v1.7.0` in the fork, under review in
[fil-forge/filecoin-services#12](https://github.com/fil-forge/filecoin-services/pull/12), on upstream
v1.7.0. It sets three constants in `service_contracts/src/lib/PriceListUSDFC.sol` to zero:
`ADD_PIECES_BASE_FEE`, `ADD_PIECES_PER_PIECE_FEE` and `SCHEDULE_PIECE_REMOVALS_FEE`. The data set fee,
the creation and termination fees, the lifecycle reserve, its replenish threshold and every other value
stay at upstream's. Two modules change bytecode: `FWSSAuthorizationModule` and `FWSSViewModule`. No ABI
changes, and `VERSION()` still returns `1.7.0`.

Forge's proxies charge no fee for adding or removing pieces. In v1.7.0 those fees are compiled
constants, and a storage-terms record sets a token and a price but no fees, so no record can remove
them. Upstream issue [#701](https://github.com/FilOzone/filecoin-services/issues/701), with draft pull
request [#702](https://github.com/FilOzone/filecoin-services/pull/702), adds fees to storage-terms
records.

The build applies to Forge's two Safe-owned proxies, on calibration and on mainnet, which both run
upstream v1.7.0. Each upgrades by the runbook's path A, announced and run through its Safe, calibration
first. The fees are compiled constants read at each call, so the upgrade ends piece fees for the data
sets already on a proxy as well as new ones; fees they accrued before it still pay out once. The
legacy calibration proxy stays on v1.7.0 and leaves the ledger once prod has moved to mainnet. The
calibration deploy runs on a copy of the ledger without its entry, so neither upgrade waits for prod's
move. The mainnet proxy holds no data sets before that move, so an upgrade ahead of it leaves prod
with no data set that ever paid piece fees.

**Exit.** When an upstream release ships per-record fees, one migration per proxy installs that
release's modules and, for each storage-terms record that data sets are on, registers a record with the
same token, decimals and price and the same fees as this build: the add-pieces and removal fees at zero,
and the data set, creation and termination fees at upstream's values. It moves those data sets onto it.
Forge's services ship with the new records' ids, which follow from their fields, and switch to them
once it has run. The migration wrapper that does this is reviewed in its own pull request and is not a
Forge build: it runs once and leaves no module behind. The pin returns to the release and the record
is retired. The record is due for review on 31 March 2027.

## Limits

- The fork must keep each build's commit fetchable for as long as the ledger names it. After Forge
  comes off a build, `josuke accept` archives every module the migration replaces in the ledger's
  history under the build's commit, the build's own modules among them. Archiving the fork keeps its commits
  fetchable; deleting the fork or rewriting a build's ref does not.
- `VERSION()` comes from a module a build may leave unchanged, as the zero piece-fee build does. The
  proxy's "VERSION changed" alert then stays quiet through the upgrade, and the migration alerts are
  the signal.
- smelt's localdev image is built from the fork's `main`, which takes only upstream release merges, so
  local end-to-end tests run upstream's fees.
