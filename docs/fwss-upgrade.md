# Upgrading FWSS

Each stage reads its FilecoinWarmStorageService (FWSS) proxy from `chain.contracts.fwss` in
`terraform/envs/<stage>/platform/terraform.tfvars`. Stages that list the same address share one proxy, and an upgrade
of that proxy reaches all of them at once. The proxy's owner is whatever `owner()` returns; only the owner can announce
and run a migration.

```bash
export FWSS_PROXY_ADDRESS=<chain.contracts.fwss from the stage's tfvars>
export ETH_RPC_URL=<chain.rpc_url from the same file>
cast call "$FWSS_PROXY_ADDRESS" 'owner()(address)'
```

Every command below that names `<owner>` means that address. Every send is signed with the owner's keystore
(`--account <keystore name>`). Never pass a private key in a flag, an environment variable or a file.

A new FWSS release reaches the stages one of two ways:

- **Path A, upgrade in place.** The release's modules are deployed and the proxy is migrated to them. The proxy
  address stays the same, so no stage changes configuration, nothing is reset and no data is lost. This is the path
  for every release.
- **Path B, deploy a fresh proxy and reset onto it.** For a release that cannot be applied in place, or a stage that
  has to start over on a proxy of its own. Every Piri on the stage loses its stored blobs, because a proof set stays
  bound to the FWSS it was created under. Never use it in production.

FilOzone's [`UPGRADE-CHECKLIST.md`](https://github.com/fil-forge/filecoin-services/blob/main/service_contracts/tools/UPGRADE-CHECKLIST.md)
also names its paths A and B, for a different split. Forge's path A is its Procedure B, the josuke migration. Forge
has no use for its Path A, which moves a proxy off the v1.4.0 monolith once.

## Ledger and release pin

[`fwss/josuke.json`](../fwss/josuke.json) is Forge's josuke ledger. It records each Forge proxy, its modules and the
upstream commit each module was built from, and holds Forge's proxies only. Today that is the calibration proxy
0x55325AB46CDAB0FbDef559c810cd6bc95cBFEfFd. [`fwss/upstream.env`](../fwss/upstream.env) pins the FilOzone
filecoin-services release Forge runs (tag and commit) and the Foundry version that builds it. `make check` validates
the ledger against josuke's schema, copied to `fwss/josuke.schema.json` from the josuke revision the pinned release's
`Makefile` names.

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
working tree and go in a pull request here. The josuke and evm CLIs come from the pinned release's `Makefile`
(`make install-josuke`, `make install-evm` in the checkout). Moving to a new release changes `fwss/upstream.env`, and
`fwss/josuke.schema.json` too when the release pins another josuke.

## Path A: upgrade in place

The steps run in the [fil-forge/filecoin-services](https://github.com/fil-forge/filecoin-services) fork, from
`service_contracts/`. They need the josuke and evm CLIs at the revisions its `Makefile` pins (`make install-josuke`,
`make install-evm`) and Foundry at the version its localdev `Dockerfile` names. The proxy must be recorded in the
fork's `josuke.json` for its chain; josuke cannot upgrade a proxy it has no `current` entry for.

### 1. Merge the release into the fork

Merge the upstream release tag into the fork's `main` in a pull request. Its `smoke-test` jobs build the localdev
image, and merging publishes it as `ghcr.io/fil-forge/filecoin-localdev:<commit>`.

Read the release notes for two things before going further:

- Whether Piri and the signing service still create data sets and add pieces under the release. A release that drops
  a payload or EIP-712 type they send needs their new versions on every node first.
- Steps the release adds to the migration, such as a wrapper migration for existing proxies. The checklist describes
  them under B1.

### 2. Prove it on smelt

Move smelt to the new localdev image, as `systems/blockchain/README.md` in smelt describes, and run its end-to-end
tests. A fresh deploy inside the image can move the FWSS address in smelt's configs; that is local and says nothing
about the stages' proxy.

To rehearse the upgrade itself, run steps 3 to 6 against a smelt stack still on the previous image, with a data set
that has pieces and a proof. Record smelt's proxy on chain 31337 in a local copy of `josuke.json` first. After the
migration, the same data set should record a proof after the migration's block and take new pieces. smelt's delegator
signs with the owner's Anvil key, so send `josuke deploy` from another Anvil account (see step 3), and expect the
owner's sends to clash with the delegator's nonce now and then ("replacement transaction underpriced"); resend them.

### 3. Deploy the modules

```bash
export CHAIN=$(cast chain-id)
```

Confirm the proxy runs the dispatcher with the check under "Choose the Upgrade Path" in the checklist, then follow its
B1. `josuke deploy` builds the modules that changed since the `current` deployment `josuke.json` records for this
proxy, deploys them, and records them and the migration under `proposed`. `josuke verify` rebuilds them from source
and checks the migration installs exactly those routes.

`josuke deploy` deploys for every proxy `josuke.json` records on the chain, and the fork also records FilOzone's
proxies. Run it on a copy of the ledger that holds only the proxy you upgrade (`josuke deploy -f <file>`), then copy
that proxy's `proposed` entry into `josuke.json`.

Set the signing wallet for `josuke deploy` only. Foundry unlocks a configured keystore even for read-only calls, so
keep it out of the environment for every other step. Any funded account can deploy the modules; only the announcement
and the migration need the owner. `josuke deploy` reserves its nonces before it builds and sends minutes later, so
nothing else may send from that account while it runs, or the deploy fails with "nonce too low". Commit the
`proposed` entry in a pull request to the fork.

`josuke verify` rebuilds every commit the entry records from scratch. On a laptop that took 45 minutes for two
commits, so plan for each run in steps 3, 5 and 6.

### 4. Announce the migration

The owner announces the migration with a delay in epochs (30 seconds each on Filecoin). The delay gives a second
person time to check the pending plan and run `josuke verify` before it can run; upstream gives a day (2880 epochs)
for a mainnet proxy with outside integrators.

```bash
export MIGRATION=<the migration from step 3>
export UPGRADE_DELAY_EPOCHS=<delay>
cast chain-id                         # the chain in tfvars; stop on any other
cast call --from <owner> "$FWSS_PROXY_ADDRESS" \
  'announceMigration(address,uint96)' "$MIGRATION" "$UPGRADE_DELAY_EPOCHS"
cast send --account <owner keystore> "$FWSS_PROXY_ADDRESS" \
  'announceMigration(address,uint96)' "$MIGRATION" "$UPGRADE_DELAY_EPOCHS"
```

The `cast call` simulates the announcement as the owner without sending it. Read the pending plan afterwards, as the
checklist's "Read the pending plan" shows: its target is `$MIGRATION`, and its `afterEpoch` is the announcement's
block plus the delay.

### 5. Review during the delay

Someone other than the announcer reads the pending plan again and runs `josuke verify` against the committed
`josuke.json`. A later announcement replaces a pending one, so a plan whose target changed is a reason to stop.

### 6. Run the migration

After `afterEpoch`, rerun the checks, simulate as the owner and send:

```bash
cast call --from <owner> "$FWSS_PROXY_ADDRESS" 'migrate(address)' "$MIGRATION"
cast send --account <owner keystore> "$FWSS_PROXY_ADDRESS" 'migrate(address)' "$MIGRATION"
```

Then run the checklist's post-upgrade checks: `VERSION()` returns the release, the owner is unchanged, the
implementation is still the dispatcher and the pending plan is empty. `josuke accept` confirms on chain that every
proposed selector routes to its module, and moves `proposed` to `current`. Commit that to the fork.

### 7. Check the stages

Run `make smoke STAGE=<stage>` for every stage on the proxy, and infra-nodes' `test-nodes` workflow for each node. A
data set that gains pieces and records a proof after the migration shows the full path works. Piri submits pieces
only once it has buffered `pdp.aggregation.aggregator.min_aggregate_size` (128 MiB by default), and waits
`pdp.aggregation.commp.delay` (one hour by default) before computing a piece's commitment. Both can be lowered on a
running Piri for a test with `piri client admin config set`, and set back after.

### Recovery

Decide how to recover before the announcement, and record the decision in the fork's pull request. A migration that
ran cannot be reversed in one call: recovery is another migration, under the same delay. Routing back to the previous
`current` facets is safe only when the release leaves storage as the old code reads it. A release whose migration
writes storage the old facets would misread needs either a reverse migration, reviewed and run on smelt like the
forward one, or a decision to fix forward. A shared proxy moves every stage on it together, so a bad recovery reaches
all of them.

## Path B: deploy a fresh proxy and reset a stage onto it

Not for production. The prod reset tooling refuses it, and prod's data would be lost.

### 1. Deploy the proxy

Read the dependencies from the proxy the stage leaves, so the new one uses the same contracts:
`paymentsContractAddress()`, `pdpVerifierAddress()`, `serviceProviderRegistry()`, `sessionKeyRegistry()`,
`usdfcTokenAddress()`, `filBeamBeneficiaryAddress()`, `filBeamControllerAddress()`, and `getPDPConfig()` for the
proving period and challenge window.

From `service_contracts/` in a checkout of the release commit, simulate first. The simulation broadcasts nothing and
prints the proxy address the deploy will produce at the deployer's current nonce:

```bash
FILECOIN_PAY_ADDRESS=<payments> \
PDP_VERIFIER_PROXY_ADDRESS=<PDP verifier> \
SERVICE_PROVIDER_REGISTRY_PROXY_ADDRESS=<registry> \
SESSION_KEY_REGISTRY_ADDRESS=<session key registry> \
USDFC_TOKEN_ADDRESS=<USDFC> \
FILBEAM_BENEFICIARY_ADDRESS=<FilBeam beneficiary> \
FILBEAM_CONTROLLER_ADDRESS=<FilBeam controller> \
MAX_PROVING_PERIOD=<epochs> CHALLENGE_WINDOW_SIZE=<epochs> SKIP_UPDATE_DEPLOYMENTS=true \
forge script script/FWSSDeploy.s.sol --rpc-url "$ETH_RPC_URL" --sender <deployer address>
```

To deploy, add `--account <keystore name> --broadcast --skip-simulation`. The deployer becomes the owner. Without
`--skip-simulation`, forge sets each gas limit from its local EVM, and a Filecoin node rejects the first transaction
("'GasLimit' field cannot be less than the cost of storing a message on chain"). The deploy sends one transaction per
contract. If it stops partway, do not run it again: a second run starts at the next nonce and deploys every contract
at new addresses. Forge reads the script path relative to the working directory, and from the repository root fails
with "contract source info format must be `<path>:<contractname>`".

Check the new proxy with read-only calls: `VERSION()`, `owner()`, the ERC-1967 implementation slot (the dispatcher),
`viewContractAddress()` (the proxy itself, so `FWSS_VIEW_ADDRESS` is the proxy address), `getPDPConfig()` and every
dependency getter above. Record the proxy in the fork's `josuke.json`, or path A cannot upgrade it later.

### 2. Point central at it

Change `chain.contracts.fwss` in `terraform/envs/<stage>/platform/terraform.tfvars` and let the stage's apply finish
before the reset. The apply changes the provision Lambda's `FORGE_FWSS_ADDRESS`, then the delegator's and the signing
service's.

### 3. Approve the new FWSS as the payer's operator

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

### 4. Reset the node, then central

Follow [reset-apps.md](reset-apps.md) steps 1 and 2.

### 5. Point the node at it

Merge the change to `FWSS_ADDRESS` and `FWSS_VIEW_ADDRESS` in infra-nodes' `nodes/<node>/node.env` as soon as central
reports the stage up. Merged before the node reset, it starts Piri against the new FWSS with the old proof set in its
database.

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
`bin/reset-region-provisioning.ts`, and run `make smoke STAGE=<stage>`. Each Piri keeps its keys and wallet, so its
provider registration is reused and its wallet needs no funding. Check that each new proof set has the new FWSS as its
listener, then that it gains pieces and records a proof, as in path A step 7.
