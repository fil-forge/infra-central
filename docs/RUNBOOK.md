# Central alert runbook

What to check first when a Central alert fires. Each section is headed by the rule's name, and the
rule's `runbook_url` links to it. The rules are in `terraform/envs/grafana/`, and
[observability.md](observability.md) lists them, sets out what each `severity` means, and says how
to read a stage's logs and metrics in Grafana. Appliance alerts link to fil-forge/infra-nodes'
`docs/RUNBOOK.md` instead.

Throughout, `<stage>` is the alert's `stage` label and `<service>` its `service` label. A stage's
ECS cluster is `fc-<stage>`, each service in it is `fc-<stage>-<service>`, and each service logs to
the CloudWatch group `/forge-central/<stage>/<service>`, which reaches Grafana as:

```logql
{aws_log_group="/forge-central/<stage>/<service>"}
```

`scripts/tail-logs.sh <stage>` prints the same lines from CloudWatch. The AWS commands below need
credentials for the stage's account: the non-prod account for staging, the prod account for prod.

## Service has no healthy hosts

The load balancer has no healthy target for the service, so every request to it fails. That
includes a service with no running tasks at all.

Check first: the ECS service's recent events, which say whether tasks are failing to start, failing
their health check, or being stopped.

```bash
aws ecs describe-services --cluster fc-<stage> --services fc-<stage>-<service> \
  --query 'services[0].{running:runningCount,desired:desiredCount,events:events[:10].message}'
```

Then the service's logs, for why a task exited or what its health endpoint (listed in the README's
"What each service needs") is reporting.

- **A deploy just landed:** pin the service's previous digest in the stage's `image_digests` (the
  README's "Deploying a service") and merge.
- **`desired` is 0:** someone scaled it down. Scale it back up, or apply the stage's apps root.
- **The service is `openbao`:** a sealed OpenBao answers its health check with 503, so this is how
  a sealed or unreachable Central OpenBao shows up. With a KMS seal, a sealed instance means it
  could not reach or use its KMS key; its log says which. While it is down, hilt cannot read
  tenant secrets, and an appliance whose OpenBao restarts cannot unseal.

## Service 5xx errors

The service's targets returned more than one 5xx a minute, averaged over five, for ten minutes.
Customers are seeing some failures, but most requests succeed.

Check first: the service's errors in Grafana, which usually name the failing dependency.

```logql
{aws_log_group="/forge-central/<stage>/<service>"} | json | level=~"(?i)error|fatal"
```

Then whether it started with a deploy (the stage's last change to `image_digests`) or with a
dependency: the database rules below, or the service's own dependencies in the README's "What each
service needs". Roll back a bad deploy as in [Service has no healthy hosts](#service-has-no-healthy-hosts).

## Service is failing most requests

More than half of the service's requests in the last five minutes returned a 5xx. This is the
outage tier of [Service 5xx errors](#service-5xx-errors); work through that section, faster.

## Provision Lambda errors

`fc-<stage>-provision` returned errors. It runs during a stage's platform apply, to create the
services' database roles and databases and to initialise OpenBao, so a failure usually fails that
apply too.

Check first: its log, in Grafana or CloudWatch.

```logql
{aws_log_group="/aws/lambda/fc-<stage>-provision"}
```

Then the platform apply that invoked it, which shows the error the Lambda returned. Fix the cause
and re-run the apply.

An error naming a replica means a key or one of OpenBao's credentials has no in-sync copy in the
DR region. A failed replica usually means a secret of the same name already exists there; the
function never overwrites it, so decide by hand which copy to keep. An error saying an OpenBao
credential differs between Secrets Manager and SSM, or is in neither, means the vault phase could
not tell which value opens this OpenBao, and deleted nothing.

## Pandora VPN tunnel down

One tunnel of the compatibility server's site-to-site VPN has been down for fifteen minutes, or no
`TunnelState` data has arrived. The other tunnel still carries traffic, so nothing is failing yet,
but the site has no redundancy.

Check first: the VPC console's Site-to-Site VPN connections page, in the AWS account the alert names, which shows
each tunnel's status and the reason it is down. Then the appliance side, as
[pandora-vpn.md](pandora-vpn.md#checking-the-path) describes.

## Pandora VPN both tunnels down

Both tunnels are down, so the compatibility server cannot reach the pandora database. Check as for
[Pandora VPN tunnel down](#pandora-vpn-tunnel-down).

## Hilt grant renewal is failing

Hilt has failed to renew access-key grants in each of the last two hours. A grant lasts seven days
and is renewed three days before it expires, so keys keep working for about three days after
renewal stops. After that, the gateway refuses every request for an affected key that it cannot
answer from its cache.

Check first: Hilt's log for the stage, on lines `renewing grants failed` (the hourly pass could not
run) or `task failed` with action `renew-grants` (a tenant's renewal gave up after its retries).
The error says why: usually the database, or the vault holding a tenant's signing key. Renewal
resumes by itself once the cause is fixed; the next hourly pass renews every tenant with grants
due, including grants that have already expired.

## Service response time is high

The service's targets have taken longer than the threshold, on average, to start answering, for
ten minutes. The threshold is provisional until FIL-1242 sets the latency SLO.

Check first: the service's CPU and memory on the Forge Central dashboard, and the [Central
database CPU high](#central-database-cpu-high) rule, since a slow database slows every service that
uses it. Then the service's logs for slow calls to its dependencies.

## Central service CPU high

The service's tasks have averaged over 80% of their CPU reservation for fifteen minutes. Requests
slow down as they reach it.

Check first: whether traffic rose (the Forge Central dashboard's Request count panel) or the service got slower per
request after a deploy. If it is load, raise the service's `cpu` in the stage's apps sizes and
merge.

## Central service memory high

A task of the service has been above 85% of its memory reservation for fifteen minutes. A task that
reaches 100% is killed.

Check first: whether memory climbs steadily across the service's tasks, which points to a leak, or
rose with traffic. Raise the service's `memory` in the stage's apps sizes and merge. A leak needs
the service fixed as well; restarting the tasks only buys time.

## Central database CPU high

The database instance has been above 80% CPU for fifteen minutes. Every service that uses it slows
down.

Check first: which queries are using it. CloudWatch Database Insights, which replaced the
Performance Insights console, shows the top SQL by load. If it is load rather than one bad query,
size up `db_instance_class` in the stage's platform root.

## Central database failed over

One of prod's Aurora readers became its cluster's writer in the last half hour. Aurora recovered by
itself: if the services had not reconnected, [Service has no healthy hosts](#service-has-no-healthy-hosts)
or the 5xx rules would also be firing.

Check first: why it failed over, from the cluster's RDS events.

```bash
aws rds describe-events --source-type db-cluster --source-identifier <cluster> --duration 120
```

`<cluster>` is the instance name without its `-<n>` suffix: `fc-prod` or `fc-prod-pandora-db`.

Then that the old writer came back as a reader. Until it does, the cluster has nothing to fail over
to.

```bash
aws rds describe-db-clusters --db-cluster-identifier <cluster> \
  --query 'DBClusters[0].DBClusterMembers[].{instance:DBInstanceIdentifier,writer:IsClusterWriter}'
aws rds describe-db-instances --db-instance-identifier <old writer> \
  --query 'DBInstances[0].DBInstanceStatus'
```

## Central database reader lag is high

An Aurora reader has been more than a second behind its writer for ten minutes. The services read
only from the writer, so nobody is served stale data, but a failover to this reader now would come
up behind.

Check first: the writer's write load and the reader's CPU and memory, in the RDS console's
monitoring tab for each instance. A reader smaller than or busier than its writer falls behind
under heavy writes.

## Central database free storage low

Staging's RDS instance has had less than 1 GiB free for fifteen minutes. Storage autoscaling grows
it once less than 10% is free, so either it has reached `max_allocated_storage` or a recent storage
change is stopping it from growing again. A full instance stops taking writes.

There is no route from a laptop to Central's databases, which have no public address, so these steps
use the AWS CLI and Grafana only. Freeing space inside the database needs a SQL session, which is
not an on-call step.

Check first: the instance's allocated storage against its ceiling.

```bash
aws rds describe-db-instances --db-instance-identifier fc-<stage> \
  --query 'DBInstances[0].{allocated:AllocatedStorage,max:MaxAllocatedStorage,status:DBInstanceStatus}'
```

Then whether a replication slot is holding WAL, which fills an instance without any table growing.
Normally it is a few KiB at most:

```promql
aws_rds_replication_slot_disk_usage_maximum{dimension_DBInstanceIdentifier="fc-<stage>"}
```

A slot on Central's instance is unexpected, since nothing here replicates from it, so raise one with
whoever created it rather than dropping it. The series for all WAL together,
`aws_rds_transaction_logs_disk_usage_maximum`, sits at about 2 GiB on a healthy staging instance, so
it does not point to a slot on its own.

RDS refuses any storage change, autoscaling's included, for six hours after the last one or until
the instance leaves `storage-optimization`, whichever is longer. The query above shows the status,
and the instance's events show when storage last changed:

```bash
aws rds describe-events --source-type db-instance --source-identifier fc-<stage> --duration 360
```

Inside that window nothing can grow the instance. Grow it as soon as the window ends; until then
staging's writes may fail.

Outside that window:

- **At the ceiling:** raise `max_allocated_storage` in `modules/platform/database` and apply the
  stage's platform root. The platform root does not pass it through, so the change is to the
  module's default.
- **Below the ceiling:** grow it now, then bring the platform root's `db_allocated_storage` up to
  match. RDS rejects an increase of less than 10% of the current allocation.

  ```bash
  aws rds modify-db-instance --db-instance-identifier fc-<stage> \
    --allocated-storage <GiB> --apply-immediately
  ```

## Central database local storage low

An Aurora instance has had less than 3 GiB of local storage free for fifteen minutes. Local storage
holds temporary files and logs, not the data, and its size is fixed by the instance class. Queries
that spill to disk fail once it is full.

Check first: which queries are writing temporary files. CloudWatch Database Insights shows the top
SQL by load. A query that sorts or hashes more than fits in `work_mem` is the usual cause. If the
load is legitimate, size up `db_instance_class`, which brings more local storage with it.

## FWSS proxy has a pending migration plan

The FWSS proxy's owner has announced a migration, and the alert names its target and the epoch from
which it may run. Every stage on the proxy alerts. [observability.md](observability.md#the-fwss-proxy)
says how the state is read.

Check first: whether someone is running [fwss-upgrade.md](fwss-upgrade.md)'s Path A and announced
this target. If so, the alert is the announcement landing, and it clears when the migration runs.
If nobody planned it, treat the owner key as compromised. Stop any upgrade in progress, and tell
whoever holds the key. The owner can replace the plan with another announcement before its epoch.

## FWSS proxy owner changed

The proxy's `owner()` returned more than one value in the last day. Only the owner can transfer
ownership, so this follows a planned handover or a compromised key. The watch's log shows each value
and when it was first seen:

```logql
{aws_log_group="/aws/lambda/fc-<stage>-fwss-watch"} | json | msg = "fwss proxy state" | line_format "{{.block}} {{.owner}} {{.version}} {{.implementation}} {{.pending_target}}"
```

Check first: whether the new owner is the one a planned handover named. If not, the new owner
controls migrations from now on. Staging can move to a proxy Forge owns, as
[fwss-upgrade.md](fwss-upgrade.md)'s Path B describes. Path B is not for prod, which would lose its
data; what prod does then is an owner decision.

## FWSS proxy announced or ran a migration

The proxy emitted `UpgradeAnnounced` (a migration was announced) or `DiamondDelegateCall` (a
migration ran) in the transaction the alert names. This catches an announce and a migrate that land
between two runs of the watch, which can leave the owner, `VERSION()`, implementation and pending
plan as they were.

```logql
{aws_log_group="/aws/lambda/fc-<stage>-fwss-watch"} | json | msg = "fwss proxy migration event"
```

Check first: whether the target is the migration a [fwss-upgrade.md](fwss-upgrade.md) Path A run
announced. If so, silence the rule on `stage` until the day has passed. If nobody planned it, treat
the owner key as compromised and compare the proxy's routes with the ledger:
`josuke check -f "$JOSUKE_LEDGER"` from the pinned checkout.

## FWSS proxy VERSION changed

The proxy's `VERSION()` returned more than one value in the last day, which a migration causes. The
query under [FWSS proxy owner changed](#fwss-proxy-owner-changed) shows each value.

Check first: whether a migration from [fwss-upgrade.md](fwss-upgrade.md) ran. If it did, silence the
rule on `stage` until the day has passed. If not, handle it as an unplanned
[pending migration plan](#fwss-proxy-has-a-pending-migration-plan) that has already run.

## FWSS proxy implementation changed

The proxy's ERC-1967 implementation slot named more than one address in the last day. Upstream's
dispatcher releases keep the implementation fixed and change routes, so a planned upgrade moves it
only at the one-time dispatcher transition. The query under
[FWSS proxy owner changed](#fwss-proxy-owner-changed) shows each value.

Check first: whether the new implementation is the dispatcher the pinned release records. If nobody
planned the change, treat the owner key as compromised.

## FWSS proxy watch is not reporting

`fc-<stage>-fwss-watch` has logged no proxy state for twenty minutes, or never has, so the other
FWSS proxy rules cannot fire for the stage.

Check first: the function's log.

```logql
{aws_log_group="/aws/lambda/fc-<stage>-fwss-watch"}
```

`reading the fwss proxy failed` names the RPC error; the public RPC usually recovers by itself. A
`missing required environment` error naming the database means the stage's provision image predates
the watch: run `make publish` for the stage and commit the digest.

## IST-1 capture box has stopped uploading

A capture box, `capture-2` or `capture-3`, has had no pack imported for 20 minutes, so its part of
the IST-1 migration has stopped. Nothing is lost while it is stopped: the runners pick up where they
left off.

If a stop was planned, silence the rule until the runners are back. Otherwise:

1. **See whether both boxes fire.** One box alone points at that box or its network. Both together
   point at something they share: the appliance, the store behind it, or the boxes' safety check,
   which stops the runners on both when either one trips.
2. **Check the runners on the box.** `systemctl list-units --all 'sweep-*'` lists them. If they are
   down, the newest `*-watch.err` files in the sweep's `logs` directory give the reason after
   `stop latched`.
3. **If the runners are up, check the path they upload through.** Look at the import service, Ingot
   and Piri on prod/us-east-2, then at the store.

Clear what caused the stop before restarting. The safety check protects the legacy estate, so its
stop marker stays until someone clears it on both boxes, and runners started before that stop again.
Ask the migration's owner before clearing it.
