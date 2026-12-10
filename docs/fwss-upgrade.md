# Deploying and upgrading FWSS

Each stage reads its FilecoinWarmStorageService (FWSS) proxy from `chain.contracts.fwss` in
`terraform/envs/<stage>/platform/terraform.tfvars`. Stages that list the same address share one proxy, and an upgrade
of that proxy reaches all of them at once. The proxy's owner is whatever `owner()` returns; only the owner can announce
and run a migration, register storage terms or approve providers.

```bash
export FWSS_PROXY_ADDRESS=<chain.contracts.fwss from the stage's tfvars>
export ETH_RPC_URL=<chain.rpc_url from the same file>
cast call "$FWSS_PROXY_ADDRESS" 'owner()(address)'
```

Every command below that names `<owner>` means that address. Forge's proxies are owned by a Safe on each chain, whose
address, signers and threshold are inputs supplied at deploy, so calibration runs the owner calls the way mainnet does.
On calibration that is the proxy 0x2f4748eD901Cc9Ba95208a8aA078994f957B0651. [Owner sends](#owner-sends) describes
how a call is sent.

Prod still runs on the legacy calibration proxy 0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd, owned by a keystore wallet,
until it moves to the Safe-owned proxy. The legacy proxy then stays dormant on chain, and its entries leave
`fwss/josuke.json` and `fwss/storage-terms.json`.

Forge runs FWSS from FilOzone's filecoin-services releases, checked out at the tag `fwss/upstream.env` pins, and
records its own proxies in `fwss/josuke.json`. [Decision record](decisions/2026-12-fwss-operations-from-upstream.md).

A new FWSS release reaches the stages one of two ways:

- **Path A, upgrade in place.** The release's modules are deployed and the proxy is migrated to them. The proxy
  address stays the same, so no stage changes configuration, nothing is reset and no data is lost. This is the path
  for every release.
- **Path B, deploy a fresh proxy and reset onto it.** For a release that cannot be applied in place, or a stage that
  has to start over on a proxy of its own. Every Piri on the stage loses its stored blobs, because a proof set stays
  bound to the FWSS it was created under. Never use it in production.

A Safe-owned proxy's first deployment, on mainnet or calibration, has its own section, [First deploy of a Safe-owned
proxy](#first-deploy-of-a-safe-owned-proxy). Path B uses it to deploy the new proxy.

Upstream's `service_contracts/tools/UPGRADE-CHECKLIST.md` in the checkout
([v1.7.0](https://github.com/FilOzone/filecoin-services/blob/v1.7.0/service_contracts/tools/UPGRADE-CHECKLIST.md))
also names its paths A and B, for a different split. Forge's path A is its Procedure B, the josuke migration. Forge
has no use for its Path A, which moves a proxy off the v1.4.0 monolith once.

## Ledger and release pin

[`fwss/josuke.json`](../fwss/josuke.json) is Forge's josuke ledger. It records each Forge proxy, its modules and the
upstream commit each module was built from, and holds Forge's proxies only.
[`fwss/upstream.env`](../fwss/upstream.env) pins the FilOzone filecoin-services release Forge runs (tag and commit)
and the Foundry version that builds it. `make check` validates the ledger against josuke's schema, copied to
`fwss/josuke.schema.json` from the josuke revision the pinned release's `Makefile` names.

`scripts/fwss-checkout.sh <dir>` clones upstream into `<dir>`, or updates a clone already there, and checks out the
pinned tag with its submodules and full history. josuke rebuilds every commit the ledger records in a worktree of that
clone, so a shallow clone cannot serve. The script stops if the tag has moved, if the ledger names a commit upstream
lacks, if the release pins another josuke than the schema came from, or if `forge` is another version. It prints the
lines that move the shell into `service_contracts/` and set `JOSUKE_LEDGER`, which upstream's helper scripts read
and josuke takes with `-f`:

```bash
out=$(scripts/fwss-checkout.sh ~/src/filecoin-services-upstream) && eval "$out"
```

`scripts/fwss-verify.sh <stage> <dir>` runs that checkout, sets `ETH_RPC_URL` to `chain.rpc_url` from the stage's
tfvars, and runs `josuke verify` and `josuke check` against the ledger:

```bash
scripts/fwss-verify.sh staging ~/src/filecoin-services-upstream
```

`josuke deploy` and `josuke accept` write the ledger at `$JOSUKE_LEDGER`, so their changes land in this repository's
working tree and go in a pull request here.

A deploy or an upgrade is accepted, and its ledger change committed, only when `josuke check` and `josuke verify` both pass on the entry.
`josuke audit` is optional, and runs when an RPC that serves the proxy's full history is at hand.

The josuke and evm CLIs come from the pinned release's `Makefile`
(`make install-josuke`, `make install-evm` in the checkout). Moving to a new release changes `fwss/upstream.env`, and
`fwss/josuke.schema.json` too when the release pins another josuke.

Every contract step below runs from `service_contracts/` in that checkout, with `JOSUKE_LEDGER` set. Nothing is
written inside the checkout except forge's `broadcast/` and `out/` directories, which upstream ignores.

## Owner sends

Each call only the owner can make goes the same way: build the calldata, simulate it as the owner, then send it from
the owner. The table gives each call's signature and where its arguments come from:

| Call | Signature for `cast calldata` | Arguments |
|---|---|---|
| Announce a migration | `announceMigration(address,uint96)` | `$MIGRATION` and the delay in epochs, from [path A step 4](#4-announce-the-migration) |
| Run a migration | `migrate(address)` | `$MIGRATION`, from [path A step 6](#6-run-the-migration) |
| Register storage terms | `registerStorageTerms((address,uint8,bytes32,uint96))` | `$TERMS`, built in [Register terms](#register-terms) |
| Disable storage terms | `disableStorageTerms(bytes32)` | The record's id, from [`fwss/storage-terms.json`](../fwss/storage-terms.json) |
| Approve a provider | `addApprovedProvider(uint256)` | The provider id: `cast call <registry> 'getProviderIdByAddress(address)(uint256)' <provider address>`, where `<registry>` is the proxy's `serviceProviderRegistry()` |
| Remove a provider | `removeApprovedProvider(uint256,uint256)` | The provider id, and its index in `cast call "$FWSS_PROXY_ADDRESS" 'getApprovedProviders(uint256,uint256)(uint256[])' 0 <getApprovedProvidersLength()>` |
| Change the proving period | `configureProvingPeriod(uint64,uint256)` | The proving period and challenge window in epochs |
| Transfer ownership | `transferOwnership(address)` | The new owner; [step 3 of the first deploy](#3-hand-the-proxy-to-the-safe) checks it first |

The FilBeam controller, which is the Safe, makes one more call the same way:
`transferFilBeamController(address)` with the new controller.

For example, the migration from path A:

```bash
export CALLDATA=$(cast calldata 'migrate(address)' "$MIGRATION")
OWNER=$(cast call "$FWSS_PROXY_ADDRESS" 'owner()(address)')
cast code "$OWNER"                                         # 0x for a single-key account, code for a Safe
cast chain-id                                              # the chain in tfvars; stop on any other
cast call --from "$OWNER" "$FWSS_PROXY_ADDRESS" "$CALLDATA" # the simulation; stop if it reverts
```

Foundry unlocks a configured keystore even for read-only calls, and then sends the call from the keystore's address,
so keep `ETH_KEYSTORE` and `ETH_PASSWORD` out of the environment for every `cast call`.

**The Safe sends every owner call.** Its calldata comes from `cast calldata` as above, built and checked on each
signer's machine. The process is the same on calibration and mainnet, so calibration
rehearses every Safe transaction before mainnet needs it. Upstream drives its own Safe-owned proxy
the same way: its scripts print the Safe transaction when run with `CALLDATA_ONLY=true`, and its Procedure B builds the
`announceMigration` and `migrate` calldata with `cast calldata`, as above. One signer proposes the transaction in the
Safe Transaction Builder: the target is `$FWSS_PROXY_ADDRESS`, the value is `0`, the operation is a call and the data is
`$CALLDATA`. Every signer runs the commands above on their own machine and compares the result with the Safe UI before
signing, as the checklist's "Reproduce and Decode Safe Calldata" describes. The call runs once the Safe's threshold of
signers has signed. The Safe UI for Filecoin is [safe.filecoin.io](https://safe.filecoin.io), which serves both
mainnet and calibration.

**The deployer of a new proxy** signs with Foundry's keystore until it hands the proxy to the Safe. Never pass a
private key in a flag, an environment variable or a file.

```bash
cast send --account <owner keystore> "$FWSS_PROXY_ADDRESS" --data "$CALLDATA"
```

**A hardware wallet** can stand in for a keystore account, as the deployer in [First deploy of a Safe-owned
proxy](#first-deploy-of-a-safe-owned-proxy) can. `cast send` takes `--ledger` or `--trezor` with
`--mnemonic-derivation-path <path>` in place of `--account`, and `forge script` takes the same device flag with
`--mnemonic-derivation-paths <path>` and `--sender <address>`:

```bash
cast send --ledger --mnemonic-derivation-path <path> "$FWSS_PROXY_ADDRESS" --data "$CALLDATA"
```

This repository is public and records no key or signer details.

## Path A: upgrade in place

Contract steps run from the pinned checkout, as [Ledger and release pin](#ledger-and-release-pin) shows. They need
the josuke and evm CLIs at the revisions the release's `Makefile` pins and Foundry at `FOUNDRY_VERSION` in
`fwss/upstream.env`. The proxy must be recorded in `fwss/josuke.json` for its chain; josuke cannot upgrade a proxy it
has no `current` entry for.

### 1. Pin the release and build the localdev image

Read the release notes for two things before going further:

- Whether Piri and the signing service still create data sets and add pieces under the release. A release that drops
  a payload or EIP-712 type they send needs their new versions on every node first.
- Steps the release adds to the migration, such as a wrapper migration for existing proxies. The checklist describes
  them under B1.

In a pull request here, move `FWSS_UPSTREAM_TAG` and `FWSS_UPSTREAM_COMMIT` in `fwss/upstream.env` to the release,
with `FOUNDRY_VERSION` if upstream's CI builds it with another Foundry, and copy `josuke.schema.json` from the josuke
revision the release pins when that changed. Then prepare the checkout with `scripts/fwss-checkout.sh`. The `proposed`
entry from step 3 goes in the same pull request.

smelt still takes its chain image from the [fil-forge/filecoin-services](https://github.com/fil-forge/filecoin-services)
fork. Merge the release tag into the fork's `main` in a pull request there. Its `smoke-test` jobs build the localdev
image, and merging publishes it as `ghcr.io/fil-forge/filecoin-localdev:<commit>`. The fork serves only the image; no
contract step below uses it. smelt will build the image itself under the same package name, and from then on this
merge goes away.

### 2. Prove it on smelt

Move smelt to the new localdev image, as `systems/blockchain/README.md` in smelt describes, and run its end-to-end
tests. A fresh deploy inside the image can move the FWSS address in smelt's configs; that is local and says nothing
about the stages' proxy.

To rehearse the upgrade itself, run steps 3 to 6 against a smelt stack still on the previous image, with a data set
that has pieces and a proof. Record smelt's proxy on chain 31337 in a scratch copy of `fwss/josuke.json` first, and
pass that copy to josuke with `-f`. After the migration, the same data set should record a proof after the
migration's block and take new pieces. smelt's delegator signs with the owner's Anvil key, so send `josuke deploy`
from another Anvil account (see step 3), and expect the owner's sends to clash with the delegator's nonce now and then
("replacement transaction underpriced"); resend them.

### 3. Deploy the modules

```bash
out=$(scripts/fwss-checkout.sh <dir>) && eval "$out"
export ETH_RPC_URL=<chain.rpc_url from the stage's tfvars>
export FWSS_PROXY_ADDRESS=<chain.contracts.fwss from the same file>
export CHAIN=$(cast chain-id)
```

Confirm the proxy runs the dispatcher with the check under "Choose the Upgrade Path" in the checklist, then follow its
B1 with the ledger passed by path:

```bash
josuke deploy -f "$JOSUKE_LEDGER"
josuke verify -f "$JOSUKE_LEDGER"
export MIGRATION=$(source tools/josuke.sh; josuke_proposed_migration "$FWSS_PROXY_ADDRESS")
```

`josuke deploy` builds the modules that changed since the `current` deployment the ledger records for this proxy,
deploys them, and records them and the migration under `proposed`. It deploys for every proxy the ledger records on the
connected chain. Forge's ledger usually records one per chain; after path B it holds the old and the new proxy on the
same chain until the old one's entry is removed, and `josuke deploy` then deploys modules for both. `josuke verify`
rebuilds them from source and checks the migration installs exactly those routes. `tools/josuke.sh` reads the ledger
from `JOSUKE_LEDGER`.

Set the signing wallet for `josuke deploy` only. Foundry unlocks a configured keystore even for read-only calls, so
keep it out of the environment for every other step. Any funded account can deploy the modules; only the announcement
and the migration need the owner. `josuke deploy` reserves its nonces before it builds and sends minutes later, so
nothing else may send from that account while it runs, or the deploy fails with "nonce too low". Commit the
`proposed` entry in the pull request from step 1.

`josuke verify` rebuilds every commit the entry records from scratch. On a laptop that took 45 minutes for two
commits, so plan for each run in steps 3, 5 and 6.

### 4. Announce the migration

The owner announces the migration with a delay in epochs (30 seconds each on Filecoin). The delay gives a second
person time to check the pending plan and run `josuke verify` before it can run; upstream gives a day (2880 epochs)
for a mainnet proxy with outside integrators.

```bash
export UPGRADE_DELAY_EPOCHS=<delay>
export CALLDATA=$(cast calldata 'announceMigration(address,uint96)' "$MIGRATION" "$UPGRADE_DELAY_EPOCHS")
```

Simulate and send it as [Owner sends](#owner-sends) shows. Read the pending plan afterwards, as the checklist's "Read
the pending plan" shows: its target is `$MIGRATION`, and its `afterEpoch` is the announcement's block plus the delay.
Grafana's "FWSS proxy has a pending migration plan" fires for every stage on the proxy within ten minutes and stays
firing until the migration runs ([observability.md](observability.md#the-fwss-proxy)).

### 5. Review during the delay

Someone other than the announcer reads the pending plan again and runs `josuke verify -f "$JOSUKE_LEDGER"` against the
`fwss/josuke.json` committed in step 3. A later announcement replaces a pending one, so a plan whose target changed is
a reason to stop.

### 6. Run the migration

After `afterEpoch`, rerun the checks, then simulate and send as the owner:

```bash
export CALLDATA=$(cast calldata 'migrate(address)' "$MIGRATION")
```

Then run the checklist's post-upgrade checks: `VERSION()` returns the release, the owner is unchanged, the
implementation is still the dispatcher and the pending plan is empty. `josuke accept -f "$JOSUKE_LEDGER"` confirms on
chain that every proposed selector routes to its module, and moves `proposed` to `current`. Run `josuke verify` and
`josuke check` on the accepted ledger; the upgrade is accepted when both pass, and `josuke audit` runs too when an RPC
with the proxy's full history is at hand. Commit the ledger here. The
checklist's step that records `fwss_version` in `deployments.json` is upstream's own record and does not apply.
The new `VERSION()` fires "FWSS proxy VERSION changed" for each stage on the proxy, and the announcement and the
migration fire "FWSS proxy announced or ran a migration"; silence both on `stage` for a day.

### 7. Check the stages

Run `make smoke STAGE=<stage>` for every stage on the proxy, and infra-nodes' `test-nodes` workflow for each node. A
data set that gains pieces and records a proof after the migration shows the full path works. Piri submits pieces
only once it has buffered `pdp.aggregation.aggregator.min_aggregate_size` (128 MiB by default), and waits
`pdp.aggregation.commp.delay` (one hour by default) before computing a piece's commitment. Both can be lowered on a
running Piri for a test with `piri client admin config set`, and set back after.

### Recovery

Decide how to recover before the announcement, and record the decision in the pull request that carries the
`proposed` entry. A migration that ran cannot be reversed in one call: recovery is another migration, under the same
delay. Routing back to the previous `current` facets is safe only when the release leaves storage as the old code
reads it. A release whose migration writes storage the old facets would misread needs either a reverse migration,
reviewed and run on smelt like the forward one, or a decision to fix forward. A shared proxy moves every stage on it
together, so a bad recovery reaches all of them.

## Path B: deploy a fresh proxy and reset a stage onto it

Not for production. The prod reset tooling refuses it, and prod's data would be lost.

### 1. Deploy the proxy

Deploy the new proxy with steps 1 to 4 of [First deploy of a Safe-owned
proxy](#first-deploy-of-a-safe-owned-proxy), with the calibration inputs. The proxy ends up owned by the calibration
Safe and recorded in `fwss/josuke.json`, or path A could not upgrade it later. Its `viewContractAddress()` is the proxy
itself, so the node's `FWSS_VIEW_ADDRESS` in step 5 is the proxy address.

The old proxy's entry stays beside the new one in the ledger while any stage still runs on the old proxy, so path A on
that chain then deploys modules for both proxies. Remove the old entry in a pull request once no stage uses it.

### 2. Point central at it

Change `chain.contracts.fwss` in `terraform/envs/<stage>/platform/terraform.tfvars` and let the stage's apply finish
before the reset. The apply changes the provision Lambda's `FORGE_FWSS_ADDRESS`, then the delegator's and the signing
service's. It moves the stage's FWSS proxy watch to the new proxy too.

### 3. Approve the new FWSS as the payer's operator

How the payer approves depends on who holds its key. `PAYER_ADDRESS` in the node's `node.env` names it, and
`cast code <payer>` returns code for a Safe and `0x` for a single-key wallet.

**A payer that is a Safe**, as on staging, approves with Safe transactions, built with `cast calldata` and proposed in
the Transaction Builder as [Owner sends](#owner-sends) describes:

- **The approval:** FilecoinPay's `setOperatorApproval(token, <new FWSS>, true, rateAllowance, lockupAllowance,
  maxLockupPeriod)` in the token the stage's storage terms name, with the limits chosen as below. A Safe that pays in
  a new token deposits it with FilecoinPay's `deposit` first.
- **The session key:** the signing service signs each data set request as the payer, and a Safe cannot sign them
  itself, so the Safe grants `signing-service/signing-key` a session key in the new FWSS's `sessionKeyRegistry()`.
  [signing-key-rotation.md](signing-key-rotation.md) gives the grant and the check that it is in force. The grant
  must be in force before step 5, when `piri init` creates the proof sets.

**A payer whose key is `signing-service/signing-key`** approves from infra-central, which signs with that key in AWS:

```bash
make fund-payer STAGE=<stage> \
  FUND_ARGS="--lockup-allowance <cap> --rate-allowance <cap> --max-lockup-period <epochs> --force-deposit"
```

Copy all three limits of the payer's approval for the FWSS it leaves, which FilecoinPay's
`operatorApprovals(token, payer, operator)` returns: the rate and lockup allowances and the maximum lockup period.
The defaults (3 USDFC lockup, 0.1 USDFC per epoch, 86,400 epochs) are smelt's, and a shorter period than the old
approval's can make new proof sets fail to lock up. The old proof sets keep their lockup, and the fund phase skips the
deposit whenever the account's total funds exceed it, so pass `--force-deposit` when little of that total is
available. The script prints its plan and asks before it signs. Operator approvals are per token, so a stage that
lists `payment_tokens` repeats the command with `FUND_ARGS="--token <name> ..."` for each entry.

The payer's funds sit in its FilecoinPay account, never in FWSS, and the payer can withdraw whatever no rail has
locked. Each old proof set's rails hold their lockup under the old FWSS until the data set ends, which happens one of
two ways:

- **The payer or the node's worker** calls the old FWSS's `terminateService(<data set id>)`. FilecoinPay accepts a
  termination of the PDP rail only from FWSS, so the payer cannot end it in FilecoinPay directly. The rail stops
  adding to the payer's lockup rate at once. Its remaining lockup is released as it is settled up to its end epoch,
  30 days (86,400 epochs) on: anyone can call FilecoinPay's `settleRail`, and after the end epoch the payer can call
  `settleTerminatedRailWithoutValidation`.
- **The data set is deleted** after 86,400 epochs without a proof. The old FWSS then settles and terminates its rails
  and returns the lockup to the payer.

Revoking the payer's approval for the old FWSS with FilecoinPay's `setOperatorApproval` stops new data sets on it, and
releases nothing.

### 4. Reset the node, then central

Follow [reset-apps.md](reset-apps.md) steps 1 and 2.

### 5. Point the node at it

Merge the change to `FWSS_ADDRESS` and `FWSS_VIEW_ADDRESS` in infra-nodes' `nodes/<node>/node.env` as soon as central
reports the stage up. Merged before the node reset, it starts Piri against the new FWSS with the old proof set in its
database. When the stage pays under a registered record, the same change sets Piri's `pdp.storage_terms_id` to the
record's id from [`fwss/storage-terms.json`](../fwss/storage-terms.json), so each new proof set is created under it
([Storage terms](#storage-terms)).

A change to the node's `PAYEE_ADDRESS` needs one more step before the merge. Piri sends the payee only when it
registers its provider, and the reset keeps the registration, so each provider is removed from the
ServiceProviderRegistry first and registers again under a new provider id. infra-nodes' RUNBOOK covers it under
"Change the payee of a node's Piris". Each owner wallet needs at least 6 tFIL for it, since registering again costs 5.

Then, on the appliance host, bring the checkout to that commit and follow [reset-apps.md](reset-apps.md) step 3:

```bash
. /etc/fil-one/node.conf
git -C "$FILONE_CHECKOUT" fetch origin && git -C "$FILONE_CHECKOUT" reset --hard origin/main
```

`provision-apps.sh` starts each Piri against the new FWSS and lets its `piri init` create the proof set there. A
reconcile pass cannot: every other start runs init with `--require-existing-proof-set`, so on the reset node's empty
data directories each Piri would refuse to start. Reconcile stays off from step 4 until step 3 of reset-apps.md turns
it back on, so nothing starts Piri on the old FWSS in between. Keep the window short all the same.

### 6. Onboard and verify

Continue from step 5 of [reset-apps.md](reset-apps.md): onboard each Piri with the command
`scripts/host/onboarding-request.sh` prints, reset FilOne's tenants for the region with
`bin/reset-region-provisioning.ts`, and run `make smoke STAGE=<stage>`. Each Piri keeps its keys and wallet. Its
provider registration is reused unless step 5 removed it for a new payee. Check that each new proof set has the new FWSS as its
listener, then that it gains pieces and records a proof, as in path A step 7.

## Storage terms

A storage-terms record sets the token a data set pays in and its storage price. The client picks a record when it
creates a data set, and the data set keeps that record for its life: its rail is priced from it, and
`getDataSetV2(<data set id>)` returns its `storageTermsId`. A client picks a record other than record zero only by
signing the `CreateDataSetWithStorageTerms` EIP-712 type. A Piri node creates its data sets under a record when its
`pdp.storage_terms_id` names the record's id ([fil-forge/piri#285](https://github.com/fil-forge/piri/pull/285)), and
the signing service then signs that type
([fil-forge/piri-signing-service#31](https://github.com/fil-forge/piri-signing-service/pull/31)). A node without the
setting uses record zero. Deploy the signing service before any node sets a terms id: Piri refuses the legacy
signature an older signing service returns, and creates no data set.

On mainnet Forge's data sets pay in axlUSDC, a 6-decimal token. Each deal, an off-chain price agreement with one
provider, gets its own record with its own salt, so a proxy carries several records over time. On calibration the
stand-in is FFTT, a 6-decimal test token that Forge deploys from
[fil-forge/testnet-token](https://github.com/fil-forge/testnet-token). A record's price and counterparty are written
nowhere until the record is registered on chain.

### What a record holds

| Field | Meaning |
|---|---|
| `token` | The ERC-20 the data set pays in, or `address(0)` for native FIL |
| `tokenDecimals` | Must equal the token's `decimals()` (18 for FIL), and at most 18 |
| `salt` | Any 32 bytes; two records with the same token and price differ only by it. Each provider's record has its own, so disabling one provider's record leaves the others enabled |
| `pricePerTiBPerMonth` | In the token's smallest unit. At least 2.5 tokens per TiB per month, scaled to its decimals: 2500000 for a 6-decimal token |

The proxy stores each record under an id, `keccak256(abi.encode(keccak256("filecoin.FWSS.StorageTerms.v1"), token,
tokenDecimals, salt, pricePerTiBPerMonth))`, which `getStorageTermsId` returns. Record zero is the exception: the
proxy's initializer writes it at id zero when the proxy is deployed, for USDFC at 2.5 USDFC per TiB per month. Every
other record is written by `registerStorageTerms`.

### What cannot change

- **A record's fields never change.** Registering the same four fields again re-enables the same record. A new price
  or token is a new record with a new id, and data sets already on the old record keep it.
- **Disabling only stops new data sets.** `disableStorageTerms(<id>)` stops data sets from being created on a record;
  data sets already on it keep paying under it. Registering its fields again enables it again.
- **Record zero cannot be disabled** with `disableStorageTerms`, which reverts with `CannotDisableLegacyStorageTerms`.
  Only a migration can write its enabled flag.
- **Everything else in the price list is compiled in.** The data set fee, the per-operation fees, CDN and cache-miss
  egress prices, lockup periods and the service commission (zero) are constants in the release's
  `src/lib/PriceListUSDFC.sol`. Changing them takes other module code.

### Register terms

A registration is approved by the Safe's signers, by signing the Safe transaction. The four fields are the inputs,
with a fresh salt for each record.

```bash
export TOKEN=<token> DECIMALS=<token decimals> PRICE=<price per TiB per month>
export SALT=0x$(openssl rand -hex 32)
export TERMS="($TOKEN,$DECIMALS,$SALT,$PRICE)"
cast call "$TOKEN" 'decimals()(uint8)'                                       # equals DECIMALS
export TERMS_ID=$(cast keccak "$(cast abi-encode 'f(bytes32,address,uint8,bytes32,uint96)' \
  "$(cast keccak 'filecoin.FWSS.StorageTerms.v1')" "$TOKEN" "$DECIMALS" "$SALT" "$PRICE")")
cast call "$FWSS_PROXY_ADDRESS" 'getStorageTermsId((address,uint8,bytes32,uint96))(bytes32)' "$TERMS"  # equals TERMS_ID
cast call "$FWSS_PROXY_ADDRESS" 'getStorageTerms(bytes32)((address,uint8,bytes32,uint96),bool)' "$TERMS_ID"
export CALLDATA=$(cast calldata 'registerStorageTerms((address,uint8,bytes32,uint96))' "$TERMS")
```

`TERMS_ID` is the record's id, computed from the four fields alone. The proxy's `getStorageTermsId` must return the
same value, and `getStorageTerms` must revert with `UnknownStorageTerms` (cast prints its selector, `0x7808aefc`),
which shows the salt is unused. Simulate
`$CALLDATA` as [Owner sends](#owner-sends) shows; the simulation reverts with `InvalidTokenDecimals` or
`PriceBelowMinimum` when a field breaks the rules above.

The proposer hands the signers the four fields and `TERMS_ID`. Before signing, each signer runs
the block above with those fields on their own machine, setting `SALT` to the proposer's salt in place of the `openssl`
line, checks that both ids match the one they were given, and checks that the Safe transaction's data equals their
`$CALLDATA`.

After the call lands, `getStorageTerms "$TERMS_ID"` returns the four fields and `true`, and the transaction carries a
`StorageTermsRegistered` event with that id. Record the registration and its approver in
[Forge's record](#forges-record).

Disabling a record is the same with `cast calldata 'disableStorageTerms(bytes32)' <id>`.

### Read registered terms

```bash
cast call "$FWSS_PROXY_ADDRESS" 'getStorageTerms(bytes32)((address,uint8,bytes32,uint96),bool)' <id>
```

It returns the four fields and whether the record is enabled, and reverts with `UnknownStorageTerms` for an id the
proxy has no record for. The proxy keeps no list of ids. Its `StorageTermsRegistered` and `StorageTermsDisabled`
events have one, from its deploy block onward:

```bash
cast logs --address "$FWSS_PROXY_ADDRESS" --from-block <from> --to-block <to> \
  'StorageTermsRegistered(bytes32 indexed,(address,uint8,bytes32,uint96))'
cast logs --address "$FWSS_PROXY_ADDRESS" --from-block <from> --to-block <to> 'StorageTermsDisabled(bytes32 indexed)'
```

The public Glif calibration RPC serves at most 360 blocks per query and about the last 14 days of logs, so a full
list from it takes many queries and stops at that window. The block explorer's API serves the rest.

### Forge's record

[`fwss/storage-terms.json`](../fwss/storage-terms.json) lists every record on each Forge proxy: its id, the four
fields, whether it is enabled, `registeredBy` (`initializer` for record zero, `registerStorageTerms` for the rest) and
the transaction and block that wrote it. A registered record also names its approver in `approvedBy`: the owner Safe's
address, whose transaction `tx` carries the signers' signatures. Record zero has no `approvedBy`, since the deploy
wrote it. Update the file in a pull request after each registration or disable, with the `getStorageTerms` output.
`make check` fails when a proxy in it is missing from `fwss/josuke.json`, when a record's id is not the one the proxy
gives its fields, or when a registered record names no approver.

## First deploy of a Safe-owned proxy

A Forge proxy on Filecoin mainnet (chain 314) or calibration (chain 314159) is deployed from the pinned checkout with
upstream's `script/FWSSDeploy.s.sol`. Both chains follow the same steps, so calibration rehearses the mainnet deploy
and every Safe transaction after it. The deploy fixes several values that later need a migration or the FilBeam
controller to change; the tables below give Forge's values. The proxy ends up owned by the chain's Safe, which is also
its FilBeam controller and FilBeam beneficiary. Moving a stage onto the proxy is a separate change: prod's tfvars on
mainnet, and [path B](#path-b-deploy-a-fresh-proxy-and-reset-a-stage-onto-it) on calibration.

### 1. Inputs

`FWSSDeploy` reads each dependency from the environment, else from the checkout's `deployments.json`. An unset
variable falls back to upstream's records without a warning, so set every one. The dependencies come from upstream's
own FWSS proxy on the same chain, so Forge's proxy shares upstream's FilecoinPay, PDPVerifier and provider registry.

| Chain value | Mainnet (314) | Calibration (314159) |
|---|---|---|
| Upstream's FWSS proxy | 0x8408502033C418E1bbC97cE9ac48E5528F371A9f | 0x02925630df557F957f70E112bA06e50965417CA0 |
| `MAX_PROVING_PERIOD`, `CHALLENGE_WINDOW_SIZE` | 2880 and 60 epochs, the values upstream's mainnet proxy runs. The Piri alerts in `terraform/envs/grafana/alerts.tf` assume a 2880-epoch period on mainnet | 20 and 5 epochs, the values Forge's calibration proxy has run, so dev and staging tests see proofs within minutes |
| The owner Safe | The mainnet Safe 0xF1520Cb7b4EF6deD9177cF9Fb4f939a2618F3B11, created at [safe.filecoin.io](https://safe.filecoin.io). Its signers are 0xD61dfbFAadD1f7d8feDC9318E8b1fa0AB895d7f7 (miroslav), 0x66ea6779E3a44A3c64a1b9513142AA4c7bF2d683 (miroslav, a Ledger), 0xAA34097727Cf4aF0d74298d7Bc1b92C1794a9Be0 (ash) and 0xDb3b19d1917107A5D2D2fadBa609C9Ac20902D52 (srdjan), and its threshold is 1 | The calibration Safe 0x34eB4bdD6A54c1A921D09A59aac0656b89fC4E8E, created at [safe.filecoin.io](https://safe.filecoin.io). Its signers are 0x66ea6779E3a44A3c64a1b9513142AA4c7bF2d683 (miroslav, a Ledger) and 0xDb3b19d1917107A5D2D2fadBa609C9Ac20902D52 (srdjan), and its threshold is 2 |
| `ETH_RPC_URL` | A mainnet RPC | `chain.rpc_url` from the dev or staging tfvars |

| Input | Value |
|---|---|
| `FILECOIN_PAY_ADDRESS` | Upstream's proxy's `paymentsContractAddress()` |
| `PDP_VERIFIER_PROXY_ADDRESS` | Upstream's proxy's `pdpVerifierAddress()` |
| `SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS` | Upstream's proxy's `serviceProviderRegistry()` |
| `SESSION_KEY_REGISTRY_ADDRESS` | Upstream's proxy's `sessionKeyRegistry()` |
| `USDFC_TOKEN_ADDRESS` | Upstream's proxy's `usdfcTokenAddress()`. Upstream's `deployments.json` has none for chain 314, so the deploy stops without it |
| `FWSS_DISPATCHER_ADDRESS` | The ERC-1967 implementation of upstream's proxy (`cast implementation`). The deploy reuses it and checks its code hash against the one the release pins, and stops when upstream's proxy runs another dispatcher |
| `FILBEAM_BENEFICIARY_ADDRESS` | The owner Safe. CDN egress payments go to it. It is built into `FWSSDataSetModule`, so changing it takes a new module and a migration. Upstream's `deployments.json` has none for chain 314 |
| `FILBEAM_CONTROLLER_ADDRESS` | The owner Safe. The controller settles CDN payment rails and can terminate a data set's CDN service. Only the controller can hand the role on (`transferFilBeamController`), which the Safe does with an ordinary Safe transaction; the owner role cannot move it. Read from the environment only. The default in `tools/warm-storage-deploy-all.sh` is a calibration value |
| `MAX_PROVING_PERIOD`, `CHALLENGE_WINDOW_SIZE` | The chain's values above. The owner can change them later with `configureProvingPeriod` |
| `SKIP_UPDATE_DEPLOYMENTS=true` | Keeps the checkout clean. Without it the deploy writes the new proxy over upstream's recorded proxy in `deployments.json`, and josuke stops building from a checkout with changes |
| The owner Safe | Its address, signers and threshold are inputs supplied at deploy. It must already exist on the chain |
| The deployer account | A keystore account or a hardware wallet that pays the gas. `FWSSDeploy` makes the broadcaster the owner, so the deployer owns the proxy until step 3 hands it to the Safe |
| `ETH_RPC_URL` | The chain's RPC above. `josuke audit`, which is optional, needs one that serves the proxy's logs from its deploy block |

`scripts/fwss-deploy-env.sh` sets every input in the second table. It reads the chain id from `ETH_RPC_URL`, refuses
any chain but 314 and 314159, takes upstream's proxy and the proving values from the first table, reads the shared
addresses from upstream's proxy, and checks the Safe has contract code. Set `ETH_RPC_URL` to the chain's RPC and `SAFE`
to the owner Safe's address, then run from the root of this repository:

```bash
INFRA=$PWD
out=$(scripts/fwss-checkout.sh ~/src/filecoin-services-upstream) && eval "$out"
export ETH_RPC_URL
out=$("$INFRA/scripts/fwss-deploy-env.sh" "$SAFE") && eval "$out"
```

The script prints the provider registry's and PDPVerifier's versions, and the Safe's signers and threshold, to stderr.
Check the versions against the ones the release's `CHANGELOG.md` names. Stop if the Safe's signers or threshold differ
from the ones supplied: the Safe receives the owner role, the controller role and the FilBeam payments.

### 2. Deploy

```bash
make erc8167
forge script script/FWSSDeploy.s.sol --rpc-url "$ETH_RPC_URL" --sender <deployer address>
```

`make erc8167` builds the dispatcher artifacts with the evm CLI, as the script asks. The simulation sends nothing and
prints the proxy address the deploy will produce at the deployer's current nonce. Then add `--account <deployer
keystore> --broadcast --skip-simulation` (or the hardware wallet's flags from [Owner sends](#owner-sends)) to deploy.
The deploy creates each module, the `selectors()` contract, the migration, the initializer and the proxy, one
transaction each.

Without `--skip-simulation`, forge sets each gas limit from its local EVM, and a Filecoin node rejects the first
transaction ("'GasLimit' field cannot be less than the cost of storing a message on chain"). If the deploy stops
partway, do not run it again: a second run starts at the next nonce and deploys every contract at new addresses.
Forge reads the script path relative to the working directory, and from the repository root fails with "contract
source info format must be `<path>:<contractname>`".

```bash
export PROXY=<the proxy address the deploy printed>
```

Check the proxy with read-only calls: `VERSION()` is the release, `owner()` is the deployer, `cast implementation`
is `$FWSS_DISPATCHER_ADDRESS`, `viewContractAddress()` is the proxy, `getPDPConfig()` returns the proving period and
challenge window from step 1, `filBeamControllerAddress()` and `filBeamBeneficiaryAddress()` are `$SAFE`, every
dependency getter in step 1 returns its input, and `getStorageTerms` of id zero returns `$USDFC_TOKEN_ADDRESS`, 18, a
zero salt, 2.5 USDFC and `true`.

### 3. Hand the proxy to the Safe

The deployer transfers the proxy to the Safe it checked in step 1. `transferOwnership` takes effect in the one call,
with no accept step, so the address must be the one checked there:

```bash
export CALLDATA=$(cast calldata 'transferOwnership(address)' "$SAFE")
cast call --from <deployer address> "$PROXY" "$CALLDATA"
cast send --account <deployer keystore> "$PROXY" --data "$CALLDATA"
cast call "$PROXY" 'owner()(address)'            # the Safe
```

Upstream's `tools/transfer-ownership.sh` also transfers the provider registry, which Forge does not own; call the
proxy directly as above. Every owner call after this goes through the Safe, as [Owner sends](#owner-sends) shows.

### 4. Record the proxy in the ledger

`FWSSDeploy` writes no ledger entry. `scripts/fwss-record-deploy.sh` builds the entry from forge's record of the
deploy, `broadcast/FWSSDeploy.s.sol/<chain id>/run-latest.json` in the checkout, and adds it to `fwss/josuke.json`
beside the calibration entry. The calibration entry serves as the template when its `current` deployment was built
from the checked-out commit: its modules, in order, are the first contracts the deploy created, and it says which
modules take which constructor arguments and which record the deployer's address and nonce. Run it from
`service_contracts/` in the same shell as the deploy, which holds the inputs from step 1:

```bash
"$INFRA/scripts/fwss-record-deploy.sh" "$PROXY"
CHAIN=$(cast chain-id)
```

The script writes nothing and prints STOP when the template was built from another commit, when the deploy did not
create the template's modules plus four contracts, when the last contract it created is not `$PROXY`, or when the
ledger already records `$PROXY`. The entry then has to be built by hand.

Each module's `codeHash` is read from chain and its `initcodeHash` is the hash of its creation transaction's input.
`josuke verify` then rebuilds every module from the pinned commit and checks both, and checks that the proxy routes
every selector to the recorded module, so a module recorded under the wrong source fails there:

```bash
josuke verify -f "$JOSUKE_LEDGER"
josuke check -f "$JOSUKE_LEDGER" --chain "$CHAIN"
josuke audit -f "$JOSUKE_LEDGER"                 # optional
```

The entry is accepted when `josuke verify` and `josuke check` pass. `josuke audit` reads every delegate the proxy has
installed from its logs and checks each is recorded. It is optional, and runs when an RPC that serves the proxy's logs
and state from its deploy block is at hand; on calibration the public Glif RPC keeps about 14 days. Add record zero to
`fwss/storage-terms.json` with the proxy's creation transaction and block, and commit both files in one pull request.
Register Forge's axlUSDC terms as [Register terms](#register-terms) shows, one record per deal; on calibration the
token is FFTT, the 6-decimal test token Forge deploys from
[fil-forge/testnet-token](https://github.com/fil-forge/testnet-token).

### 5. Before a stage uses it

On calibration, path B moves dev and staging onto the proxy from its step 2. On mainnet, pointing prod at the proxy is
separate work: the `chain` block in `terraform/envs/prod/platform/terraform.tfvars`,
the payer's funding and operator approval, and each node's `node.env` in infra-nodes. The payer's deposit and operator
approval are in axlUSDC.

A stage's data sets pay under the deal's record once each Piri sets `pdp.storage_terms_id` to the record's id and the
payer has a deposit and an operator approval in the record's token. A Piri without the setting creates its data sets
under record zero, which pays in USDFC, and a payer that holds only axlUSDC fails the lockup check on each of them.

Forge sends no `addApprovedProvider` on mainnet. The approved-provider list gates no data set in v1.7.0. The signing service decides which data
sets Forge pays for: a data set is created on the payer's account only with a signature from the session key the payer
granted it.

On mainnet the payer is a wallet of its own that holds the payment token and grants the signing service's key a
session key. The signing key holds no funds, and each node's worker wallet holds FIL only.
