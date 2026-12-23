# Onboarding a regional appliance

A FilOne Appliance needs two things from a central stage: the transit key its local OpenBao seals
against, and registration with sprue, hilt and the delegator. They happen at different times, with
the node's own bring-up between them, because the key must exist before the node's first boot and
the registration needs DIDs the node does not have until it has booted.

The node's half is in
[fil-forge/infra-nodes](https://github.com/fil-forge/infra-nodes). Why any of this is shaped the way
it is: [decisions/2026-08-region-onboarding.md](decisions/2026-08-region-onboarding.md).

This is a conversation, not a pipeline. Someone at Forge Central runs the two commands below and the
node's operator runs the node; each side sends the other what it cannot produce itself. Central needs
the node's egress address, then its Piri DID and proof. The operator needs the wrapped unseal token
and the wrapped backup key, then the S3 delegation that comes back.

## The order

| Step                          | Where       | What it needs                              |
| ----------------------------- | ----------- | ------------------------------------------ |
| Allocate the node's public IP | infra-nodes | nothing                                    |
| Commit the region and its IP  | this repo   | that IP                                    |
| Mint the credentials          | this repo   | the merged region                          |
| Deliver the wrapping tokens   | a person    | the node operator                          |
| Boot the node, generate keys  | infra-nodes | the wrapping tokens                        |
| Back up the root credentials  | this repo   | the root token and recovery key it printed |
| Register the node             | this repo   | the node's Piri DID, its URL and its proof |
| Install the returned proof    | infra-nodes | the delegation registration returns        |

## Adding a region

Add the appliance's region label and its first machine, `a`, with that machine's egress address to
`appliances` in the stage's `terraform/envs/<stage>/platform/terraform.tfvars`, and merge:

```hcl
appliances = {
  eu-central-3 = {
    a = "203.0.113.7"
  }
}
```

The address is the one the machine's traffic leaves from: its Elastic IP on AWS, or the host's public
address or its provider's NAT address on bare metal. It is written here once. The machine's unseal
token is bound to it, and the signing service admits only the listed addresses (see
[Admitting the node to the signing service](#admitting-the-node-to-the-signing-service)). So the
address has to be known before its region is committed.

Each machine of a node is named by one lowercase letter: `a` and `b` for the active machine and its
standby, `w` for a witness. Two machines may share an address. A region label must not end in a
hyphen and a letter, because machine role names end that way. Why each machine holds its own token:
[decisions/2026-12-machines-per-node.md](decisions/2026-12-machines-per-node.md).

Prod still lists one address per region, as machine `a`: `us-east-2 = { a = "162.43.174.98" }`.

The region label is the appliance's S3 region. In a non-production stage it is a name that does not
exist in AWS, such as staging's `eu-central-3`. A production appliance carries a real
AWS region name, as `prod/us-east-2` does. In every stage it has to match the node's Ingot `region:`
config and what clients sign with, or requests fail without naming the cause.

Add `<stage>-<region>` to `live_appliances`, and `<stage>-<region>/a` to `live_machines`, in
`terraform/envs/grafana/terraform.tfvars` in the same commit; `make check` fails until you do.
"Appliance has stopped reporting" reads `live_machines` and pages for the new machine from about
25 minutes after the grafana apply until it first reports, so bring the node up promptly or
silence the rule for that appliance. A later machine of the region, such as a standby `b`, goes on
`live_machines` in the commit that adds it to `appliances`, and pages the same way until it first
reports.

The apply creates the transit key `appliance-unseal-eu-central-3` and a policy of the same name
granting `update` on exactly that key's encrypt and decrypt paths. It also creates the IAM user
`forge-nodes-backup-<stage>-eu-central-3`, which can write under `eu-central-3/` in the stage's
backup bucket. Confirm the key:

```bash
tofu -chdir=terraform/envs/staging/platform output appliance_keys
```

That list is reconciled against the committed one on every apply. A key in OpenBao that no list
names fails the apply rather than being deleted or ignored, so a mistyped label stops the pipeline
instead of stranding a node.

## The stage's plc directory

Ingot resolves and creates `did:plc` identities against the stage's plc, which answers on a public
hostname:

```
https://plc.<hostname suffix>
```

So `https://plc.staging.fil-forge.com` in staging. The name follows from the stage, and
`tofu -chdir=terraform/envs/staging/apps output service_urls` prints it alongside the rest. The route
carries no authentication, because a `did:plc` operation is signed by the DID's own rotation key:
anyone can create a DID there, and nobody but the holder can move one.

sprue, hilt and swarf reach the same service over private DNS inside the VPC, so the public hostname
is the appliance's path and not theirs.

## Minting the credentials

Each machine's unseal token is bound to its address in `appliances`, which the script reads from the
committed `terraform.tfvars`, so this waits until the region is merged. Mint one machine per run:

```bash
make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a
```

The script mints two credentials: the machine's unseal token, and the access key the region writes
its backups with. The backup key is the region's, so a run for the second machine skips it: the
standby reads it from the node's replicated OpenBao. It reads first and prints what it would do for each, as `make fund-payer`
does, and mints after you confirm. What it prints at the end is a **wrapping token** per credential
it minted:

```
Give the node operator this unseal-token wrapping token:

    s.XXXXXXXXXXXXXXXXXXXX

Give the node operator this backup-key wrapping token:

    s.YYYYYYYYYYYYYYYYYYYY
```

Each credential stays inside central OpenBao until the node claims it, so neither travels. For the
unseal token only the accessor is stored, at
`/forge-central/<stage>/appliance/<region>/<machine>/unseal-token.accessor`, which is enough to revoke the
token later and not enough to use it. For the backup key only IAM holds it, and the script prints
its ID with the bucket, key prefix and AWS region for your record.

The script is safe to re-run. It skips a credential the machine or region already holds and mints only what is
missing, so it is also how an appliance that predates the backup key gets one: a plain run skips
the live unseal token and mints the backup key.

A run that fails while minting is the exception. The Lambda may have created the credential before
the failure, for example when the CLI times out or the Lambda does, and a plain re-run would then
skip a credential nobody received. Re-run with the reissue flag the script names,
`MINT_ARGS=--reissue-unseal-token` or `MINT_ARGS=--reissue-backup-key`. Each replaces whatever the
failed run left, and mints as usual when there is nothing.

### Delivering them

Send the wrapping tokens to whoever operates the node. Chat is acceptable: each can be spent once,
expires in 24 hours, and once spent or expired is inert wherever it was pasted. A view-once
1Password link is better and keeps them out of channel history; use one when it is easy.

Each unseal-token wrapping token is for the machine the script named; deliver it to that machine.
A token bound to the other machine's address cannot renew from this one.

What the operator does with them is in infra-nodes'
[runbook](https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md), under "Bringing up a
node": `provision-platform.sh` asks for the unseal-token wrapping token, exchanges it at central and
stores what comes back `0400` root, and on a node that takes backups `provision-backups.sh` does the
same for the backup key and stores it in the node's own OpenBao. The node has no `bao` binary of its
own, so every OpenBao command there runs inside the container.

Check on the machine that the token renews once it is installed. Nothing at central alerts on a
running machine whose renewal fails: "OpenBao cannot unseal" fires only at the machine's next
restart, once the token has already lapsed.

**If the node cannot exchange a token, somebody else spent it.** Treat it as a compromise rather
than a retry. For the unseal token, re-run the mint with `MINT_ARGS=--reissue-unseal-token`,
which revokes the token that was taken. For the backup key, re-run it with
`MINT_ARGS=--reissue-backup-key`, which deletes the key in IAM before minting another. Then find out
who could read the channel.

### Minting again

A machine that already holds an unseal token, or a region that already holds a backup key, is
skipped, because two standing credentials for one machine is a state nothing can reason about. If a
machine's unseal token was never delivered, or leaked:

```bash
make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-unseal-token
```

That mints a replacement and then revokes the old token. The machine stops being able to unseal at
its next restart until it has the new one. The region's other machines keep their own tokens.

If the backup key was never delivered, or leaked:

```bash
make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-backup-key
```

That deletes the old key first, so the node's uploads fail until it stores the new one with
`provision-backups.sh --replace`. The two flags are independent, so replacing one credential never
rotates the other.

No flag is needed when the recorded unseal token has simply lapsed, which is the ordinary state of a
node that has been offline longer than the 72-hour renewal period. The script reports that and
mints.

A node that restores its OpenBao from a raft snapshot keeps its registration here: its Piri DIDs,
its Ingot delegation and its backup key all come back with the snapshot. It needs a new unseal token
only when the old one has lapsed, was lost with the host, or is bound to an IP the node no longer
has. Any live unseal token for the region unseals any of the region's snapshots, because the
snapshot's root key is wrapped by `appliance-unseal-<region>`, the transit key all of the region's
machines share. Never raise that key's
`min_decryption_version` while the backup bucket still holds a snapshot wrapped by an older
version, which it does until a day after the snapshot's retention ends (7 days on staging, 35 on
prod; a staging snapshot written before staging moved from 35 days to 7 keeps 35), or those
snapshots stop restoring. The first, read-only round
of `make mint-appliance-credentials` prints the key's latest version and the oldest version it still
decrypts, and warns when that is above 1. Run it and answer anything but `mint` at its prompt to
check the key without minting anything. The node side is in infra-nodes'
[restore runbook](https://github.com/fil-forge/infra-nodes/blob/main/docs/runbook/restore-openbao-from-snapshot.md).

## Adding a machine to a node

Add the machine under its region in `appliances`, with its own egress address, which may equal the
other machine's. Merge, then mint and deliver its token:

```hcl
appliances = {
  eu-central-3 = {
    a = "23.83.66.244"
    b = "172.255.232.182"
  }
}
```

```bash
make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=b
```

The signing service admits the new address once the platform and then the apps root have applied.

## Removing a machine from a node

Remove the machine's entry from its region in `appliances` and merge. The apply revokes the
machine's token and deletes its role and accessor. Confirm it:

```bash
tofu -chdir=terraform/envs/staging/platform output removed_appliance_machines
```

The signing service stops admitting its address once the apps root has applied, unless another
machine shares it. A running machine keeps its OpenBao unsealed until it
restarts, as in [Retiring a node you no longer trust](#retiring-a-node-you-no-longer-trust).

A region keeps at least one machine. To take the last one away, retire the region.

## Backing up the node's root credentials

The node's OpenBao prints a root token and a recovery key once, when `provision-platform.sh`
initialises it. The root token creates the node's host token and region-key token again after a
restore from a snapshot older than their 72-hour period, or after a rebuild. The recovery key is how
a new root token is generated. Both go in 1Password, and a second copy goes in central's OpenBao:

```bash
make store-appliance-root-credentials STAGE=staging REGION=eu-central-3
```

The script reports whether central already holds a copy, asks for both values at a prompt that does
not echo, and stores them once you type `store`. Neither value reaches a command line or a log.
Run it again whenever either value changes: a rebuilt node prints new ones, and so does
`bao operator generate-root`. Each run adds a version, and both values are required every time.

The copy lives in the KV mount `forge-central/appliance-root`, one secret per region label. No
policy names the mount, so only central's root token reads it.

### Reading them back

Reading is break-glass. Use the stage's AWS account and region to fetch central's root token
from Secrets Manager. CloudTrail records the `GetSecretValue` call, and OpenBao's audit log
records the read of the region's secret. To find who stored a copy, see
[Who invoked the provision Lambda](observability.md#who-invoked-the-provision-lambda).

```bash
export BAO_ADDR=https://ssm.<hostname_suffix>
```

```bash
BAO_TOKEN="$(aws secretsmanager get-secret-value \
  --secret-id 'forge-central/<stage>/openbao/root-token' \
  --query SecretString --output text)" && export BAO_TOKEN
```

```bash
bao kv get -mount=forge-central/appliance-root -field=root_token <region>
```

```bash
unset BAO_TOKEN
```

Use `-field=recovery_key` for the other value. The value is printed to your terminal, so paste it
straight into the node's prompt and clear the scrollback. The read shows up in the audit log within
about a minute:

```logql
{aws_log_group="/forge-central/<stage>/openbao"} | json | type="response" | request_path="forge-central/appliance-root/data/<region>"
```

## What the node does with the backup key

Each stage keeps its appliances' backups in `forge-nodes-backups-<stage>-<account id>`, under
each region's own key prefix. Why it is built this way is in
[decisions/2026-11-appliance-backup-target.md](decisions/2026-11-appliance-backup-target.md). The
node's backup jobs ([FIL-1599](https://linear.app/filecoin-foundation/issue/FIL-1599) for Postgres,
[FIL-1745](https://linear.app/filecoin-foundation/issue/FIL-1745) for OpenBao) depend on the
following:

- The node's `node.env` says only whether it takes backups, as `FILONE_TAKES_BACKUPS=true` or
  `false`, and every node must set it.
- The node stores all five fields of the unwrapped payload in its local OpenBao, at
  `filone/backup-target`, never in a plain file: `access_key_id`, `secret_access_key`, `bucket`,
  `key_prefix` (`<region>/`) and `aws_region`. It refuses a key whose key prefix is not its own
  region's. The backup jobs read the target and the key from there, so the two cannot disagree.
- After storing the key, the node puts a small object at `<region>/provisioning-check/` with it, so
  a key that cannot write fails during provisioning. The bucket's lifecycle removes that object
  with the backups.
- WAL-G writes under `WALG_S3_PREFIX=s3://<bucket>/<region>/postgres`. Leave `S3_RETENTION_PERIOD`
  unset, so the bucket's compliance lock applies for the stage's `retention_days`. The key can read
  back only two kinds of file under that prefix: the timeline history files WAL-G checks before
  overwriting one, and the base backup stop sentinels it checks for before a base backup. It can
  delete nothing.
- Set `S3_ENABLE_VERSIONING=disabled` for WAL-G. Left unset, WAL-G asks S3 whether the bucket is
  versioned, and the key is not allowed to ask. A versioned bucket would switch WAL-G to listing
  object versions, which the key cannot do either. The bucket's lock and lifecycle rules still apply.
- Raft snapshots go under `<region>/openbao/` and need nothing but `PutObject`.
- Both uploaders must send `Content-MD5` or an `x-amz-checksum-*` header, because Object Lock
  refuses a put without one. WAL-G, AWS CLI v2 and current AWS SDKs do by default; keep that
  behaviour on.
- A put to a key that already exists adds a version and leaves the earlier one locked. WAL-G
  re-archives a WAL segment when a retried upload already reached S3, so expect some keys to carry
  more than one version.
- A failed unwrap of the backup key is a compromise, as for the unseal token: delete the key in IAM
  and run the mint with `MINT_ARGS=--reissue-backup-key`.

To check what a writer can and cannot do, run this with administrator credentials:

```bash
scripts/check-appliance-backup-access.sh staging eu-central-3
```

It creates a temporary second key on the region's user, tries every allowed and every refused call,
reads back the lock and lifecycle configuration, and deletes the key. It expects the lock and the
expiry to be the stage's `retention_days`, read from its platform root, unless `--retention-days`
names another. Each run leaves a few small locked objects under `<region>/check/` that are gone a
day after that retention ends.

## Admitting the node to the signing service

The signing service signs with the stage's payer key for whoever reaches it, so its route at
`signer.<hostname suffix>` admits only the addresses in `appliances`, every machine's. Committing a
region or a machine admits it once the platform and then the apps root have applied; there is no
separate step.

Any other address gets a `403` from the load balancer saying the host does not accept requests from
it, so a Piri that fails to sign with that error is calling from an address other than its entry in
`appliances`. The service takes up to 100 distinct addresses, and a stage with no appliances gives
it no public route.

## Registering the node

Run this once the appliance has provisioned its keys, so its Piri DID exists. It needs the proof the
appliance signed with its own Piri key, which central never holds.

```bash
make onboard-appliance STAGE=staging REGION=eu-central-3 \
  PIRI_DID=did:web:piri-0.eu-central-3.staging.fil-forge.com \
  PIRI_URL=https://piri-0.eu-central-3.staging.fil-forge.com \
  PIRI_PROOF=piri-proof.txt \
  ONBOARD_ARGS="--proof-out ingot-proof.txt"
```

The Ingot identity is not asked for. Central derives the RFC identity
`did:web:s3.<REGION>.<ingot_hostname_suffix>` from the region being onboarded
and the stage configuration. For the example above it is
`did:web:s3.eu-central-3.staging.filonecontent.com`. The node operator therefore
has nothing to send or mistype, and multiple regions in one stage receive
distinct identities. The appliance can rotate its key afterwards because its
DID document publishes the current one without changing the DID.

hilt and sprue each cache a resolved DID document for three hours, in process and with no eviction
API, so a restart is the only way to clear one:

```bash
aws ecs update-service --cluster fc-$STAGE --service fc-$STAGE-hilt --force-new-deployment
aws ecs update-service --cluster fc-$STAGE --service fc-$STAGE-sprue --force-new-deployment
```

That matters on every Ingot key rotation. The DID does not move, but the key in the document does,
and until both services re-resolve they verify against the old one.

Five things happen, and each one has a failure that names nothing useful if it is skipped:

- The **delegator's allow list** gets the Piri DID. Without it, `piri init` step 4 asks the
  delegator for approval and is refused with a `403`.
- **sprue** gets the Piri registered at its public URL, with a weight and the delegation the
  appliance signed. Without it, uploads fail with
  `CandidateUnavailable: no storage providers available`.
- **hilt** gets the Ingot registered for the region, with the Piri as its storage node. Without the
  registration, hilt rejects tenant creation for that region and every `/s3/*` call the Ingot makes.
  Without the node, the region's buckets use sprue's default routing and their data can land on any
  storage node in the stage.
- **hilt signs the S3 delegation** the Ingot presents back to it, which is the one piece only central
  can produce.
- **Central records the Piri DID under the region.** sprue has no region on its provider row and
  hilt keeps only the DID of the routing policy that holds its nodes, so this is the only readable
  record of that association. It is also the node set hilt is given: hilt replaces the set rather
  than adding to it, so a region's second Piri is sent together with its first, and a provider
  registered before hilt took storage nodes is repaired from the same record.

The record is a temporary SSM-backed list, with one parameter for each Piri DID.
Region retirement will use it to find the Piri providers that need
deregistration. [FIL-1130](https://linear.app/filecoin-foundation/issue/FIL-1130)
tracks replacing it with a proper registry of Piri nodes by region.

The script reads all three services first and prints what it found before writing anything. A second
run is safe: it performs only what is missing and returns the delegation stored the first time,
byte for byte, because a delegation carries a random nonce and re-issuing one would produce
something central no longer recognises. It issues a new one only when hilt's identity was rotated
or the stored one lacks a command Ingot now invokes
([Granting Ingot a new hilt command](#granting-ingot-a-new-hilt-command)), and only the provision
Lambda's log says so, so the node stores whatever a run returns.

The sprue weights are the exception. They are written on every confirmed run, from the request or
from the 100/100 default, so a rerun of a provider whose weights were tuned afterwards has to carry
the current values in `ONBOARD_ARGS`, as `--weight` and `--replication-weight`.

So is the Piri delegation, whenever the request carries `PIRI_PROOF`. sprue offers no read of the
delegation it holds, so a rerun replaces it with the one in the request. That is how a delegation
the node reissued reaches sprue: when infra-nodes adds a command to it, run `keygen.sh` and then
`onboarding-request.sh` on the node, and onboard again with the new proof. A rerun without
`PIRI_PROOF` leaves sprue's copy alone.

### Failure domains

A region that stores erasure-coded stripes needs hilt to know where each Piri sits and which level
of that placement its stripes are spread across. Two optional variables carry them:

```bash
make onboard-appliance STAGE=staging REGION=eu-central-3 \
  PIRI_DID=did:web:piri-3.eu-central-3.staging.fil-forge.com \
  PIRI_URL=https://piri-3.eu-central-3.staging.fil-forge.com \
  PIRI_PATH=eu-central-3,<site>,piri-3,pool-0 LEVEL=2
```

- `PIRI_PATH` is the Piri's failure domain path, comma-separated and widest first: region, site,
  enclosure, disk.
- `LEVEL` is the index into each path that stripes are spread across: `2` is the enclosure. A region
  without a level stores no stripes, and hilt is sent no paths and no level, as before.

hilt stores neither and its provider list returns neither, and every node write replaces the whole
set, so central records both in SSM beside the Piri DIDs: each path under
`appliance/<region>/failure-domain/<piri host>`, and the level under `appliance/<region>/spread-level`.
Once a region has a level, every later write to hilt carries it and every recorded path, so an
onboard that leaves `LEVEL` out keeps the level rather than dropping it.

Each is written once, before the write to hilt, so a run that fails at hilt cannot leave hilt with a
level central has no record of. Running again with the same value records nothing new but sends
the node set, every path and the level to hilt again, which is how such a run is repaired. A
different value for a recorded Piri or region stops the run, and changing one means deleting its parameter deliberately
first. `make reset-apps` leaves both alone, because they describe where the hardware sits.

Before it writes to hilt, the run checks that every Piri recorded for a region with a level has a
path with an entry at that index, and names the ones that do not. To give an onboarded region a
level, onboard each of its Piri again with its `PIRI_PATH` and no `LEVEL`, which only records the
path, then once more with `LEVEL`. The plan lists the recorded paths and level, and every write
to hilt names the paths and level it sends.

### When it refuses

Two conditions stop the run, and both need a decision rather than a retry. A recorded path or
level that differs from the request, or a level some Piri's path does not reach, also stops it; see
[Failure domains](#failure-domains).

**hilt has the Ingot registered for a different region.** hilt raises the same "already registered"
error whether the DID is held for this region or another one, and it ships no command to move a
provider. Trusting that error is what smelt did once, and the mismatch it hid broke every request
afterwards. `make retire-region` on the region hilt names is what clears such a row.

**sprue has the Piri registered at a different endpoint.** Re-registering would move where uploads
are sent, so deregister the provider deliberately first if that is what you mean.

### The proof

What comes back is hilt's delegation to the appliance's Ingot, authorising `/s3/request/authorize`
and the four `/s3/bucket/*` commands. Hand it to the appliance as the proof its Ingot presents. It is
not a secret: a delegation is useless without the audience's own key. The `--proof-out` in the
example above writes it to a file; without that flag it goes to stdout.

## Changing a machine's address

A machine's unseal token is bound to the address it had when the token was minted, and an apply never
mints one. So changing the machine's entry in `appliances` admits the new address at the signing
service but leaves the machine unable to renew or unseal until it gets a token for that address:

1. Change the machine's address in `appliances`, then merge. The signing service admits the new
   address once the platform and then the apps root have applied, and stops admitting the old one
   unless another machine shares it.
2. Mint a token bound to the new address:

   ```bash
   make mint-appliance-credentials STAGE=staging REGION=eu-central-3 MACHINE=a MINT_ARGS=--reissue-unseal-token
   ```

3. Deliver it as in [Delivering them](#delivering-them).

The machine keeps its old token until step 3, and that token stops renewing once the machine's
traffic leaves from the new address. Do all three steps together, well inside the 72-hour renewal period.
The backup key is not bound to the address, so it needs no change.

## Changing an appliance's Ingot DID

When the derived Ingot DID changes, retire the region's old identity before re-onboarding:

```bash
make retire-region STAGE=staging REGION=eu-central-3
```

It deletes hilt's provider row for the region, the buckets that region served, the delegations
naming any of them, and the delegation central stored for the old audience. It reads and prints all
of that first, and asks before deleting anything. It leaves sprue, the delegator and the node's
unseal credential alone, so Piri's identity and the node's ability to unseal are unaffected.

Organisations survive a retirement. A tenant is not tied to a region, so it keeps its buckets
elsewhere along with its members and access keys. What it loses is the buckets the retired region
held, and the data in them, which went with the appliance.

Without it a re-onboard reports success and changes nothing. The stored delegation is keyed by the
appliance's prefix and the proof's name, neither of which mentions the audience, so onboarding finds
the old one and returns it. The log line to look for on the re-onboard is **"issued hilt's S3
delegation to the appliance"** with the new audience; **"returning the delegation issued earlier"**
means the retire did not happen.

A `tofu destroy` of the stage does not clear it either. See [What survives a
destroy](../README.md#what-survives-a-destroy).

The full sequence is retire, re-onboard with `--proof-out`, force a new deployment of hilt and sprue
so they re-resolve the DID document, then hand the new proof to the node operator for
`store-hilt-proof.sh` and `deploy-apps.sh`.

## Granting Ingot a new hilt command

The delegation's commands are fixed when it is issued. When Ingot starts invoking a new command on
hilt, add it to `HiltIngotS3Proof` in `internal/keygen/proofs.go` and deploy the provision Lambda.
Until then hilt refuses that command with "is not issued by subject and has no proofs", and Ingot
answers the S3 request with a 500.

Then re-onboard each region. Onboarding compares the stored delegation's commands with the current
list and reissues it when one is missing; the log line is **"the stored delegation lacks commands
Ingot invokes, reissuing the appliance's delegation"**. Pass `--proof-out` and hand the new proof to
the node operator for `store-hilt-proof.sh` and `deploy-apps.sh`. The old proof keeps working for
the commands it grants until the node swaps it.

## Retiring a region

Remove the region's entry from `appliances` and add its label to `retired_appliance_regions` in the
same commit, and merge:

```hcl
appliances                = {}
retired_appliance_regions = ["pilot-mad", "eu-central-3"]
```

The plan refuses a label that is in both.

Remove `<stage>-<region>` from `live_appliances`, and its machines from `live_machines`, in
`terraform/envs/grafana/terraform.tfvars` in the same commit; `make check` fails until you do.
Metrics cannot tell a retired appliance from a dead one, since both stop reporting, so that list is
what keeps "Appliance has stopped reporting" from paging when the retired node goes dark.

The apply revokes every machine's unseal token, deletes their token roles, deletes the region's parameters, deletes
central's copy of its root credentials and destroys its transit key. Delete the region's root token
and recovery key from 1Password yourself. **This is not reversible.** The node behind that key can never unseal
again, and everything on its disks stays encrypted with a key that no longer exists.

The same apply deletes the region's backup writer user and its access key, so
the node stops writing backups within seconds, even while it keeps running. The backups it already
wrote stay locked and expire on schedule, a day after their retention ends (8 days after each was
written on staging, 36 on prod); nothing can remove them sooner.

An apply that fails partway has revoked the tokens and left the key standing, which is what brings
the region back to the next apply to finish the rest. Read what the phase reported rather than
assuming the cleanup completed.

Keep the retired label in the list. While the key still stands, a key named by neither list fails
the apply, and that refusal is what protects every other region's key from a typo. Once the key is
destroyed the check has nothing left to catch, so from then on the label is a note to the next
reader: dropping it and adding it back to `appliances` creates a fresh key under a name whose
node was retired.

### Retiring a node you no longer trust

The apply takes effect at the node's next unseal. Transit unseal happens at boot, so an appliance
that is already running holds its key in memory and keeps serving traffic until it restarts, which
an operator you are retiring against has no reason to do.

Its access to the signing service is the exception: removing its entry from `appliances` takes
effect when the apps root applies, without waiting for a restart.

Evicting such a node starts at sprue, hilt and the delegator, and the apply comes last. None of the
three has tooling for it yet, so every step is manual:
[FIL-1090](https://linear.app/filecoin-foundation/issue/FIL-1090) carries the procedure and the
tooling, and [FIL-1091](https://linear.app/filecoin-foundation/issue/FIL-1091) hilt's half of it.
