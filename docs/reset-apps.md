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
- **`signing-service/payer-key` and `delegator/transactor-key`.** Real funds
  live at these addresses.
- **Every service identity and the three central proofs.**
- **Each region's `unseal-token.accessor` and `hilt-ingot-s3-proof`.** hilt's key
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
scripts/host/reset-apps.sh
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

On the appliance host, run keygen, deploy the apps and turn reconcile back on:

```bash
scripts/host/keygen.sh
scripts/host/deploy-apps.sh
systemctl enable --now filone-reconcile.timer
```

keygen reissues a Piri's delegation to sprue when the Piri's DID, sprue's DID or
the delegated commands differ from the stored delegation's, and leaves
everything else alone. The deploy does not do this, and step 5 hands sprue the
stored delegation.

Each Piri runs `piri init`, which the registrar refuses with a 403 until its DID
is onboarded; the container restarts until then, and the deploy ends by
reporting every Piri as not healthy.

### 4. Fund new Piri wallets

A Piri that kept its key and wallet needs nothing. A new one needs its owner
wallet funded before it can register on chain; see infra-nodes' RUNBOOK.

### 5. Onboard every Piri

Once per Piri, with the proof the node produced. sprue is empty, so the proof is
required:

```bash
make onboard-appliance STAGE=staging REGION=eu-central-3 \
  PIRI_DID=<from the node> \
  PIRI_URL=<from the node> \
  PIRI_PROOF=piri-proof.txt
```

The log says "returning the delegation issued earlier", because the stored
delegation survived. The node already holds it, so there is nothing to hand
over. [appliance-onboarding.md](appliance-onboarding.md#registering-the-node)
covers refusals and the proof.

Each Piri registers on its next restart, within about a minute. One that then
fails to create its proof set with `InsufficientLockupAllowance` has reached the
payer's lockup allowance. Raise it, and the Piri gets through on a later
restart:

```bash
make fund-payer STAGE=staging FUND_ARGS="--lockup-allowance 10"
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
FilOne's `staging` stage provisions tenants in `eu-central-3`:

```bash
./bin/reset-region-provisioning.ts --stage staging --region eu-central-3 --dry-run
./bin/reset-region-provisioning.ts --stage staging --region eu-central-3
```

### 7. Confirm

```bash
make smoke STAGE=staging
```

Then run the node's own smoke test from infra-nodes.

## Appendix: rebuilding the RDS instance

When OpenBao itself is broken, wiping the apps is not enough, and the whole
instance has to go. This works on staging, where `protect_stateful_resources =
false` leaves the instance without deletion protection or a final snapshot. It
loses OpenBao along with everything else, so the vault phase runs again, each
region needs a new unseal token, and hilt's AppRole is reissued.

Each appliance loses three things with central's OpenBao: its transit key
`appliance-unseal-<region>`, its unseal token, and the copy of its root token
and recovery key under `forge-central/appliance-root`. The node's OpenBao
cannot unseal against the new transit key, so the node is rebuilt. Its OpenBao
snapshots in the backup bucket are wrapped by the old key and do not restore.
They stay locked until their 35 days run out.

1. Have a pull request open that bumps both `seed_trigger` and `vault_trigger`
   in `terraform/envs/staging/platform/main.tf`. Neither invocation re-runs on
   its own when the instance is replaced.
2. Delete the instance out of band, so Terraform state is left alone, and wait:

   ```bash
   aws rds delete-db-instance --db-instance-identifier fc-staging \
     --skip-final-snapshot --delete-automated-backups
   aws rds wait db-instance-deleted --db-instance-identifier fc-staging
   ```

3. Merge the trigger bump. `apply-staging-platform` recreates the instance,
   runs seed, waits for OpenBao and runs vault, which overwrites the root token
   and recovery keys in Secrets Manager with the new OpenBao's. If it fails on
   "waiting for openbao to serve", force a new OpenBao deployment and rerun the
   job:

   ```bash
   aws ecs update-service --cluster fc-staging --service fc-staging-openbao --force-new-deployment
   ```

4. Force a new deployment of every service, because hilt still holds the old
   secret_id, then run `make reset-apps STAGE=staging` for the stores outside
   RDS.
5. Mint each region's credentials again with
   `make mint-appliance-credentials MINT_ARGS=--reissue-backup-key`. The plan
   says `Action: mint` for the unseal token, which central's new OpenBao has no
   record of. The backup key's secret was stored in the node's OpenBao, which
   the rebuild loses, so the flag replaces the key IAM still holds. Rebuild the
   node, store its new root token and recovery key with
   `make store-appliance-root-credentials`, and continue from step 4 of the
   procedure above.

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
