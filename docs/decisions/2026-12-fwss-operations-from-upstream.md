# FWSS operations run from an upstream release, and the fork takes only the localdev image's release merges

> **Update 2026-12-10:** [2026-12-fwss-forge-builds.md](2026-12-fwss-forge-builds.md) lets Forge run
> a Forge build of an upstream release for a limited time, recorded in `fwss/forge-builds.json`. Its
> first use sets the add-pieces and piece-removal fees to zero on v1.7.0. Passages below that say
> Forge carries no contract changes, or that every module comes from an upstream tag, describe the
> rule before that record. The fork holds those builds on branches of their own; its `main` still
> takes only release merges.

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

Forge carries no contract changes. Upstream v1.7.0 sets the service commission to zero, and Forge
runs it unmodified, so the commission the fork's ADR 0001 planned does not apply. Contract code
upstream does not ship would need a fork again, and its own decision.

## How Forge runs its proxies

- **Ownership.** Each proxy is owned by a Safe on its chain, whose address, signers and threshold
  are supplied at deploy. Every owner call goes through the Safe as calldata the signers reproduce
  and check before signing, so calibration rehearses each Safe transaction before mainnet needs
  it. The calibration proxy 0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd predates this and is owned
  by a keystore wallet until a Safe-owned proxy replaces it.
- **Deploy.** Both chains deploy the same way, with dependencies read from upstream's FWSS proxy on
  that chain. The proving period and challenge window are 2880 and 60 epochs on mainnet, and 20
  and 5 on calibration. The owner Safe is also the FilBeam controller and the FilBeam beneficiary. v1.7.0 accepts one address in all
  three roles, and a Safe that holds the controller role can hand it on with
  `transferFilBeamController`.
- **Providers.** Forge sends no `addApprovedProvider` on mainnet. The signing service decides which
  data sets Forge pays for. The mainnet payer is a wallet of its own that holds the payment token
  and grants the signing service's key a session key; the signing key holds no funds, and each
  node's worker wallet holds FIL only.
- **Storage terms.** The mainnet payment token is axlUSDC, with 6 decimals. A deal is an off-chain
  agreement on price with one storage provider. Each deal gets its own storage-terms record, with a
  salt that keeps it apart from other providers' records at the same price. Forge runs the
  provider's Piri node and holds its PDP key, so Forge creates that provider's data sets under the
  deal's record. The Safe's signers approve only registering and disabling records, never
  individual data sets, and `fwss/storage-terms.json` names the approver when a record is added.
  A record's fields can't change, and a data set keeps its record for life (see
  [What cannot change](../fwss-upgrade.md#what-cannot-change)). A new price for a provider
  therefore needs new data sets with the pieces moved into them. How to do that is an open
  question this record leaves unanswered. Prices and counterparties are written nowhere until a
  record is registered on chain. On calibration the stand-in is FFTT, a 6-decimal test token that
  Forge deploys from [fil-forge/testnet-token](https://github.com/fil-forge/testnet-token).
- **Acceptance.** A deploy or an upgrade is accepted when `josuke check` and `josuke verify` pass.
  `josuke audit` is optional and runs when an RPC with the proxy's full history is at hand.

## What the fork still serves

The fork stays readable. smelt and forge-perf pin the localdev image it publishes, and piri, the
signing service and forgectl import the Go module on its `legacy/main` branch. Until those move,
the fork's `main` takes the upstream release merge that builds the image, as the runbook's path A
step 1 describes, and nothing else.

smelt will build the localdev image under the same package name. The Go bindings and signing
helpers will move to a new small Go module. Once every importer has switched, the fork is archived.
[sc-1777](https://app.shortcut.com/filone/story/1777) tracks this work.

## Supersedes

The fork's [ADR 0001](https://github.com/fil-forge/filecoin-services/blob/main/docs/adr/0001-fwss-fork.md)
decided that Forge runs its proxy from a fork of upstream, retired once an upstream release carries
the code Forge needs. This record replaces it in so far as no fork is carried: operations run from
upstream releases.
