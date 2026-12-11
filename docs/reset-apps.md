# Resetting a stage's app state

`make reset-apps STAGE=staging` wipes everything central's apps have
stored and keeps the platform they run on. Use it when a stage has to forget its
appliances: a node rebuilt from scratch, a node moving from one Piri to several,
or test data that is no longer worth keeping. Production refuses it, in the
script and again in the provision Lambda, unless it is asked for by name:
[Resetting production](#resetting-production) covers that.

Every app service in the stage is down until the stores are wiped. The purge of
sprue's `agent-message` bucket, which can take many minutes, runs last, with the
services back up.

## What survives

- **The RDS instance, every role and every stored DSN.** The databases are
  dropped and recreated empty under the same owners and passwords, so the
  services connect as before and migrate their schemas on start.
- **OpenBao and its `openbao` database.** The transit keys, each appliance's
  unseal token and hilt's AppRole are untouched, so no vault phase, no new
  unseal token and no trigger bump is needed.
- **`signing-service/signing-key` and `delegator/transactor-key`.** Real funds
  live at these addresses.
- **Every service identity and the three central proofs.**
- **Each machine's `unseal-token.accessor` and each region's `hilt-ingot-s3-proof`.** hilt's key
  and the Ingot DID are unchanged, so the stored delegation still verifies and
  the node keeps its copy.

## What gets wiped

- The `sprue`, `hilt`, `swarf`, `plc` and `delegator` databases: providers,
  tenants, buckets, access keys, delegations, revocations, the tenants' did:plc
  documents, and the delegator's allow list and provider registrations.
- hilt's tenant secrets in OpenBao, under `tenant/` in the `forge-central/hilt`
  mount.
- Every object version in sprue's `agent-message` and `delegation` buckets
  written before the services were scaled to zero. This is not reversible,
  versioning included.
- Every Piri DID recorded under `appliance/<region>/piri/`, in any region.

Each Piri whose data is wiped on the node leaves its data set on chain faulting,
with about 0.9 USDFC of the payer's lockup stranded in it. `piri init` then
creates a fresh proof set, because it looks proof sets up in its own database.
Its provider registration is found on chain by wallet address and reused.

The stranded lockup still counts against the payer's lockup allowance, which
caps how much warm storage may lock up in total. After a reset or two the
allowance runs out, and a Piri fails to create its proof set with
`InsufficientLockupAllowance`. Step 5 has the fix.

## Procedure

Keep pushes to `main` out of the window. An apply sets each service's
`desired_count` back to 1, which can bring a service up while its database is
being dropped.

Onboarding runs in the provision Lambda, and merging a change does not roll its
image. If the onboard phase has changed since the stage's image was published,
publish a new one and wait for its deploy before starting; "Iterating on the
provision Lambda" in the [README](../README.md) has the steps. A Lambda on the
old image applies the old rules in step 5.

### 1. Reset the node

On the appliance host, as the node operator:

```bash
sudo scripts/host/reset-apps.sh
```

It disables `filone-reconcile.timer`, stops the apps, drops the Ingot and Piri
databases, empties their data directories and leaves the apps stopped, so
nothing on the node calls central during the next step. The timer has to stay
off: a reconcile pass starts any app container that is not running. See "Reset the apps" in infra-nodes'
[RUNBOOK](https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md).

### 2. Reset central

```bash
make reset-apps STAGE=staging
```

The script prints what the Lambda would wipe and asks for `reset-staging` before it
changes anything. It then scales sprue, hilt, swarf, plc and the delegator to
zero, runs the `reset-apps` phase, empties the `delegation` bucket and the
Piri records, and scales the services back up. signing-service and
OpenBao keep running.

Last, with the stage up, it purges the `agent-message` bucket. On staging that
bucket held over 300,000 versions, and DeleteObjects takes 1,000 per call.
sprue writes every UCAN request and response it handles to this bucket and
reads them back only through the index in its database, which the reset
dropped. The old versions are unreachable, so the next steps can start while
the purge runs. It deletes only versions written before the services were
scaled to zero and keeps everything sprue writes after it restarts.

A run that fails before the purge says so and can be repeated from the start.
Until then the app services may be at zero.

A run interrupted during the purge, with Ctrl-C or by an error, leaves a working
stage and prints the time it started from. Do not rerun the whole reset, which
drops the databases again and loses any onboarding done since. Finish the purge
with that time:

```bash
make reset-apps STAGE=staging RESET_ARGS='--purge-agent-messages-before 2026-11-13T09:41:07Z'
```

Leaving the old versions in place costs only storage.

### 3. Bring the node back

On the appliance host, as the node operator:

```bash
sudo scripts/host/keygen.sh
sudo scripts/host/onboarding-request.sh
```

keygen keeps every key and wallet. It reissues a Piri's delegation to sprue
only when the Piri's DID, sprue's DID or the delegated commands differ from the
stored delegation's, and the request carries whichever one the node holds.

The request prints numbered steps: a block for central to run, a check of the
Piri wallets, whether there is a hilt delegation to store, and
`provision-apps.sh`. Steps 4 and 5 below go through them. After a reset there is
no delegation to store: hilt's delegation to Ingot survives it, and the node
already holds it. Leave `filone-reconcile.timer` off until step 5 turns it back
on.

### 4. Check the Piri wallets

keygen keeps each Piri's wallet, so after a reset the wallets are usually still
funded. The request's wallet report lists any that needs funds under "To fund".
When it lists none, there is nothing to send. Otherwise fund each address as
the report says (on Calibration it gives the faucet's steps), then check again
with `sudo scripts/host/piri-wallets.sh`.

The report asks for 6 FIL (tFIL on Calibration) for a Piri that is not
registered yet, since registering sends 5 and the gas comes from the same
wallet. It asks for a top-up when a registered wallet runs low: each Piri pays a
0.1 FIL fee for its new proof set, and the gas of every proof after it, from
its own wallet.

### 5. Onboard every Piri, then start the apps

Paste the request's block for central into a shell in this repository, and type
`onboard` at each prompt. It writes each Piri's proof to `piri-<n>-proof.txt`
and runs `make onboard-appliance` once per Piri. sprue is empty, so each Piri
needs its proof.
[appliance-onboarding.md](appliance-onboarding.md#registering-the-node) covers
refusals and the proof.

Then, on the appliance host, start the apps, the request's last step, and turn
reconcile back on:

```bash
sudo scripts/host/provision-apps.sh
sudo systemctl enable --now filone-reconcile.timer
```

Start them with `provision-apps.sh`, not `deploy-apps.sh`. It is the only script
that lets a Piri create a proof set: it marks each Piri whose data directory
holds no config, and only a marked Piri's first `piri init` may create one. A
plain `deploy-apps.sh` leaves every Piri refusing to start. A Piri that is not
onboarded yet restarts in a loop, because the registrar refuses its `piri init`
with a 403, and `provision-apps.sh` stops with `deploy-apps.sh failed` once each
Piri's health wait runs out. The Piri keeps its mark, so onboard it and run
`provision-apps.sh` again. It skips the secrets OpenBao already holds and is
safe to rerun.

Each Piri registers, or finds its registration, and creates its proof set as it
starts. One that fails to create its proof set with
`InsufficientLockupAllowance` has reached the payer's lockup allowance. Raise
it, and the Piri gets through on a later restart. Staging's payer is a Safe: its
signers raise the allowance with a Safe transaction, as infra-nodes' RUNBOOK
describes under "Piri is not adding aggregates on chain". A payer whose key is
`signing-service/signing-key` raises it from here:

```bash
make fund-payer STAGE=prod FUND_ARGS="--lockup-allowance 10"
```

The script prints what it would send and asks before signing. It skips the
deposit when the payer's account already holds enough.

It first checks that the payer's wallet holds the deposit amount, 3 USDFC unless
`DEPOSIT` says otherwise, and stops if it does not, even when the deposit would
be skipped. Top the wallet up from the faucet the error names, or pass a
`DEPOSIT` the wallet can cover.

### 6. Reset FilOne's tenants for the region

FilOne still records the tenant IDs central no longer has. From the fil-one
repository, run the script against every FilOne stage that provisions tenants in
the region. `--stage` is FilOne's stage name, which need not match central's.
FilOne's `staging` stage provisions tenants in `eu-central-3`.

The script reads FilOne's own AWS account and exits unless `AWS_PROFILE` is
set. Log in to your profile for that account and export it first, then run a
dry run, which prints the accounts it would reset and changes nothing:

```bash
node bin/reset-region-provisioning.ts --stage staging --region eu-central-3 --dry-run
node bin/reset-region-provisioning.ts --stage staging --region eu-central-3
```

### 7. Confirm

```bash
make smoke STAGE=staging
```

Then run the node's own smoke test from infra-nodes.

## Resetting production

Only for a production stage that holds nothing worth keeping: no customer
tenants, and no data on its appliances that anyone needs. The order is the one
above, with these differences.

- **The node.** Run `scripts/host/reset-apps.sh --production` on the appliance.
  infra-nodes' runbook says what that leaves alone on a node that keeps Ingot's
  catalog log on a dataset of its own and Piri's blobs in object storage.
- **Central.** `make reset-apps STAGE=prod RESET_ARGS=--production`. The script
  refuses `prod` without the flag, and passes `allow_production` to the
  provision Lambda, which refuses `prod` without it too. The prompt asks for
  `reset-prod` and cannot be skipped: `--yes` is refused with `--production`.
- **The provision Lambda's image** has to be one that knows `allow_production`.
  An older image refuses the reset at the first step, before anything is
  changed.
- **Tests.** Only the smoke test runs against production. Check an upload and a
  retrieval by hand once the appliance is onboarded again.
