# FWSS operations run from an upstream release, and the fork takes only the localdev image's release merges

Forge's FilecoinWarmStorageService (FWSS) proxies are deployed, upgraded and configured from this
repository, using FilOzone/filecoin-services checked out at the release tag `fwss/upstream.env`
pins. [fil-forge/filecoin-services](https://github.com/fil-forge/filecoin-services), the fork Forge
ran them from, takes no further changes for contract operations.

## What lives here

- **The release pin.** `fwss/upstream.env` names the upstream tag, its commit and the Foundry
  version that builds it. `scripts/fwss-checkout.sh` clones upstream at that tag with full history,
  which josuke needs to rebuild every commit the ledger records.
- **The ledger.** `fwss/josuke.json` records Forge's proxies only, with the modules each runs and
  the upstream commit each was built from. josuke reads it by path, so `josuke deploy` and
  `josuke accept` write their changes into this repository and they land here in a pull request.
- **The storage terms.** `fwss/storage-terms.json` lists the storage-terms records on each Forge
  proxy.
- **The runbook.** [docs/fwss-upgrade.md](../fwss-upgrade.md) covers upgrades, fresh deploys,
  storage terms and the owner's calls.

These sit beside what already lived here: each stage's contract addresses in its platform tfvars,
the payer's funding, and the stage checks an upgrade ends with.

## Why no fork

The fork's `main` was upstream v1.7.0 plus documentation, the ledger and the files that build the
localdev chain image. It changed no contract source, library, script or test. Forge's calibration
modules have the same code hashes as upstream's own v1.7.0 modules, and `josuke verify` and
`josuke check` pass on the ledger from a clone of upstream alone. Upstream at the tag is already
the source of what Forge runs.

Contract code upstream does not ship would need a fork again, and its own decision.

## What the fork still serves

The fork stays readable. smelt and forge-perf pin the localdev image it publishes, and piri, the
signing service and forgectl import the Go module on its `legacy/main` branch. Until those move,
the fork's `main` takes the upstream release merge that builds the image, as the runbook's path A
step 1 describes, and nothing else.

## Supersedes

The fork's [ADR 0001](https://github.com/fil-forge/filecoin-services/blob/main/docs/adr/0001-fwss-fork.md)
decided that Forge runs its proxy from a fork of upstream, retired once an upstream release carries
the code Forge needs. This record replaces it in so far as no fork is carried: operations run from
upstream releases.
