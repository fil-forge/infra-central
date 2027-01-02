# Finding a stage's logs and metrics in Grafana

Every Forge Central stage the deploy workflow applies ships its CloudWatch logs and its AWS
service metrics to the Filecoin Foundation Grafana Cloud stack. This page says what arrives, under
which labels, and the queries that find it. How the pipeline is built and why it is shaped that way is in [the telemetry
decision](decisions/2026-09-grafana-telemetry.md). [CI timing](#ci-timing) covers this repository's own
CI runs, which reach the same stack by a separate path.

## What ships

**Logs.** Every line the six services, OpenBao, the provision Lambda and the FWSS proxy watch write to CloudWatch, within
about a minute of being written. The CloudWatch groups stay as they are, thirty days deep, for
`scripts/tail-logs.sh` and the deploy workflow's diagnose jobs.

**Metrics.** Everything AWS publishes for the stage's ECS services, load balancer, RDS instance,
NAT gateway and the telemetry Firehoses themselves. The provision Lambda's metrics arrive too,
through the metric stream [fil-one/infra](https://github.com/fil-one/fil-one/tree/main/infra) runs
in the same account.

**Not shipped.** Application metrics, since not all services expose a `/metrics` endpoint yet;
traces; VPC flow logs; ALB access logs. The last two stay in CloudWatch and S3 respectively. Follow-up work:

- [FIL-1152](https://linear.app/filecoin-foundation/issue/FIL-1152) Ship metrics from swarf, delegator and piri-signing-service to Grafana
- [FIL-1143](https://linear.app/filecoin-foundation/issue/FIL-1143) Instrument Hilt to provide useful telemetry
- [FIL-1144](https://linear.app/filecoin-foundation/issue/FIL-1144) Instrument Sprue to provide useful telemetry

## Where to look

| Signal  | Data source                            | Query language |
| ------- | -------------------------------------- | -------------- |
| Logs    | `grafanacloud-filecoinfoundation-logs` | LogQL          |
| Metrics | `grafanacloud-filecoinfoundation-prom` | PromQL         |

Both are in Explore. Pick the data source, paste a query below, set the time range.

## Dashboards

Two dashboards read these two data sources, in the `Forge (managed in git)`
folder. Both are parameterised by stage, and the second by region as well:

| Dashboard                                                          | Covers           |
| ------------------------------------------------------------------ | ---------------- |
| [Forge Central](https://filecoinfoundation.grafana.net/d/forge-central)     | Central services |
| [Forge Regions](https://filecoinfoundation.grafana.net/d/forge-regions)     | Appliances       |

The root was first applied by hand in September 2026; `apply-grafana` in
`check-and-deploy.yml` has done it since.

They are committed, not edited in place: the JSON is in
`terraform/envs/grafana/dashboards/` and applied from that root. A panel changes
by pull request, and an export taken from the UI goes through
`scripts/normalise-dashboard.sh` first. Why it is arranged that way, and what
else in the stack the root is deliberately not allowed to touch, is in
[decisions/2026-09-dashboards-in-git.md](decisions/2026-09-dashboards-in-git.md).

Alert rules live in the same root, in a separate folder — `Alerts (managed in
git)` — which grants Editor and Viewer `View` only. That is what stops a rule
being *created* there by hand: Grafana's folder roles are coarse, and the `Edit`
the dashboards need would carry rule creation with it, so the two cannot share a
folder. `folders.tf` sets out the three ownership models and what each buys.

The dashboards folder grants `Edit`, so a panel can be changed in the UI and
then exported into the repository. Whether Grafana actually resolves that in
`Edit`'s favour over the `View` the parent folder gives by inheritance has not
been tested; if it does not, the export route is the only one.

Each rule carries `team_name = "forge"` and a `severity` (`critical`, `warning`
or `info`), and each rule that watches a stage carries `stage` as well; the
stack-wide trace volume rule has none. Every rule routes through Forge's own
notification policy tree, `forge`, declared in
`terraform/envs/grafana/routing.tf` and named in each rule's
`notification_settings.policy`; the stack's default tree, which holds FilOne's
routes, stays in the UI. The tree sends everything to the contact point for the
IRM integration Forge shares with FilOne, grouped by `alertname`, `node`,
`stage` and `severity`, so that each group IRM receives has one value of
`stage` and of `severity`. IRM's routes, kept in the IRM UI, pick the escalation
from them, so that a production critical alert pages and everything else
notifies.

An alert raised because a rule's query failed (`DatasourceError`) or returned
nothing where a rule treats that as a fault (`DatasourceNoData`) carries none of
the query's labels, so it has no `stage`. It cannot be told apart from
production, so IRM should page on a critical alert with no `stage` as well as on
`stage = "prod"`.

A rule's `severity` says how soon someone has to act if it fires in
production. A rule has one severity for every stage, and it is routing, not
the label, that keeps staging from paging.

- **`critical`**: customers are affected now, or something will be lost for
  good before the next day unless someone acts: a proof set Curio is about to
  give up on, failures counting toward that, or work Piri is about to stop
  retrying. Pages in production, and when the alert has no `stage`.
- **`warning`**: needs action the same or the next working day. That includes
  a loss that grows while it lasts but stops once the cause is fixed, such as a
  missed proving period's payment: mainnet's period is 24 hours, so the next
  working day loses about one period. Weekends are a known gap
  ([FIL-1509](https://linear.app/filecoin-foundation/issue/FIL-1509)).
  Notifies.
- **`info`**: a trend to look at; nobody needs to act on it right away. IRM's
  routes can treat it more quietly than a warning.

A rule is `critical` only when a person paged now can do something about it and
waiting until the next day would cost something that can't be recovered.
Otherwise it is a `warning`, or `info` if nobody needs to act on it.

The rules watch staging and prod, the stages listed in `alert_stages` in
`terraform/envs/grafana/terraform.tfvars`. A Central rule matches the stage's
`fc-<stage>` names, and an appliance rule matches the `<stage>-<region>`
appliance label.

The rules that read absence, "Appliance has stopped reporting" and "Appliance
OpenBao snapshot is stale", watch only the live appliances listed in
`live_appliances`: every `<stage>-<region>` in the alert stages'
`appliances`. A retired appliance and a dead one both stop reporting,
and the list is what tells them apart. "Appliance has stopped reporting" goes
further and watches each machine in `live_machines`, as
`<stage>-<region>/<machine>`, by the `filone_machine` label that machine's Alloy
sets. It is not `machine`, which `node_uname_info` already uses for the CPU
architecture.
`live_machines` lists every machine of the `appliances` maps, so a listed
machine with no data alerts until it reports or leaves the list, including a
machine added to a map before it is built. The snapshot rule further keeps to the
stages in `appliance_backup_stages`, the alert stages whose platform root sets
`appliance_backups`. `scripts/check-appliance-regions.sh` and
`scripts/check-backup-stages.sh` fail `make check` when either list disagrees
with the platform roots, and `scripts/check-appliance-regions.sh` does the same
when `live_machines` disagrees with the machines of the `appliances` maps. The
three Postgres archive rules keep to `appliance_postgres_archive_appliances`,
the appliances whose infra-nodes `platform/versions.env` turns WAL archiving
on, and "Appliance Postgres base backup is stale" reads absence over that list.
An appliance joins it once its first base backup has reported, since the base
backup rule fires for a listed appliance without one, and leaves it before
archiving is turned off. While the list is empty their group, Forge Regions
Postgres archive, is left out, and a validation refuses an appliance that is not
in `live_appliances` or not in a backup stage.

The appliance rules on series every machine of a node sends (the reconcile
stamp, cAdvisor, OpenBao's log, host CPU, memory and filesystems) group by
`filone_machine` as well as the node, so a standby's series cannot stand in for
the active machine's. "Appliance OpenBao snapshot is stale" stays per node and reads the
node's newest stamp, because only the active machine takes snapshots. The three Postgres archive
rules stay per node too, because only the active machine archives WAL and takes base backups, and
"Appliance Postgres base backup is stale" likewise reads the node's newest stamp. "Appliance
ZFS pool health is not reporting" checks the pool state and report per machine,
but its "reconciles but sends neither" case per node, because a node's pool sits
on one machine (staging's A) and its other machines have none.

"Service has no healthy hosts" reads absence too, without a list. A Central
service with no tasks has no registered targets, and CloudWatch then stops
publishing `HealthyHostCount` for its target group instead of reporting 0. So
the rule counts any stage and service seen in the last day but silent now as 0
healthy hosts. It fires about ten minutes after the last sample. A service or
stage removed or renamed on purpose alerts until a day has passed, so silence it
on `stage` and `service` for that long.

The delegator's Postgres store needs no rule of its own. A delegator that cannot
reach or migrate its database exits at startup and never passes its health
check, which "Service has no healthy hosts" reports, and a failed query returns
a 5xx. An onboard run that cannot write the allow list fails its invocation,
which "Provision Lambda errors" reports.

An onboard run that fails writing a region's failure domains to hilt fails its
invocation the same way. The path and level are recorded in SSM before hilt is
told, so after such a failure central may hold a level hilt does not have. The
run's `performing the onboarding writes` line lists what it meant to send, its
error names the Ingot DID and the hilt call, and no `appliance onboarded` line
follows. Onboarding any of the region's Piri again with `LEVEL` sends hilt the
node set, every path and the level, which reconciles it
([appliance-onboarding.md](appliance-onboarding.md#failure-domains)):

```logql
{aws_log_group=~"/aws/lambda/fc-(staging|prod)-provision"} |~ "spreading stripes|hilt"
```

"Ingot volume free space below 10%" watches the filesystems that hold only
Ingot's cache, today prod-us-east-2's `/mnt/data/fil-one/ingot/blobs`. Ingot
keeps it near its byte budget by design, so "Appliance free disk space below
40%" leaves it out and watches every other local filesystem, including
prod-us-east-2's `/mnt/data/fil-one/ingot` and
`/mnt/data/fil-one/ingot/segments`. The 40% rule and the Forge Regions disk
panels skip `fuse.rclone` mounts, remote buckets such as staging-eu-central-3's
`/mnt/data/s3-smithsonian` that report a nominal size. On staging-eu-central-3
Ingot's data directory is on the shared root filesystem, so only the 40% rule
covers it. A node that gives Ingot a filesystem at a new path needs the path
added to `ingot_volume_mountpoint_regex` in `terraform/envs/grafana/alerts.tf`.

| Rule                                                 | Group                    | Source                        | Ticket   |
| ---------------------------------------------------- | ------------------------ | ----------------------------- | -------- |
| Service has no healthy hosts                         | Forge Central            | ALB, CloudWatch               | FIL-1151 |
| Service 5xx errors                                   | Forge Central            | ALB, CloudWatch               | FIL-1207 |
| Service is failing most requests                     | Forge Central            | ALB, CloudWatch               | FIL-1207 |
| Provision Lambda errors                              | Forge Central            | Lambda, CloudWatch            | FIL-1151 |
| Pandora VPN tunnel down                              | Forge Central            | VPN, CloudWatch, prod account | FIL-1436 |
| Pandora VPN both tunnels down                        | Forge Central            | VPN, CloudWatch, prod account | FIL-1436 |
| Prod KMS key changed                                 | Forge Central            | CloudTrail, Loki              | FIL-1445 |
| Prod KMS key change denied                           | Forge Central            | CloudTrail, Loki              | FIL-1445 |
| Prod KMS key admin role used or changed              | Forge Central            | CloudTrail, Loki              | FIL-1445 |
| Hilt grant renewal is failing                        | Forge Central            | Hilt's logs, Loki             | —        |
| Service response time is high                        | Forge Central latency    | ALB, CloudWatch               | FIL-1213 |
| Appliance has stopped reporting                      | Forge Regions outages    | deploy stamp                  | FIL-1163 |
| Appliance has stopped reconciling                    | Forge Regions            | deploy stamp                  | FIL-1163 |
| Appliance free disk space below 40%                  | Forge Regions            | node exporter                 | FIL-1209 |
| Ingot volume free space below 10%                    | Forge Regions            | node exporter                 | FIL-1616 |
| Piri's chain head is stale                           | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri is reporting but has no chain head              | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri's chain RPC is rejecting its credentials        | Forge Regions            | Piri's metrics                | FIL-1553 |
| Piri cannot connect to its chain RPC                 | Forge Regions            | Piri's logs, Loki             | FIL-1553 |
| Piri cannot reach its chain RPC                      | Forge Regions            | Piri's metrics                | FIL-1553 |
| Piri's chain RPC is rate limiting it                 | Forge Regions            | Piri's metrics                | FIL-1553 |
| Piri's chain RPC WebSocket keeps dropping            | Forge Regions            | Piri's metrics                | FIL-1553 |
| Piri's proving period has not advanced               | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri proving is failing                              | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri proof set is unrecoverable                      | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri's Prove task has not run in 1.5 proving periods | Forge Regions            | Piri's metrics                | FIL-1383 |
| Piri CommP claims have stalled                       | Forge Regions            | Piri's metrics                |          |
| Piri is not adding aggregates on chain               | Forge Regions            | Piri's metrics                | FIL-1578 |
| Appliance ZFS pool is not online                     | Forge Regions            | node exporter                 |          |
| Appliance ZFS pool has data errors                   | Forge Regions            | node textfile report          |          |
| Appliance ZFS pool health is not reporting           | Forge Regions            | node exporter, textfile       |          |
| Piri Postgres pool is saturated                      | Forge Regions            | Piri's metrics                | FIL-1281 |
| Piri's deletion drain is stuck                       | Forge Regions            | Piri's metrics                | FIL-1222 |
| Piri proof cache builds have stalled                 | Forge Regions            | Piri's metrics                | FIL-1449 |
| Piri has untracked add pieces                        | Forge Regions            | Piri's metrics                | FIL-1624 |
| Postgres is refusing connections                     | Forge Regions            | Postgres's logs, Loki         | FIL-1163 |
| Appliance 5xx rate too high                          | Forge Regions            | Caddy                         | FIL-1163 |
| Ingot multipart acceptance is stuck                  | Forge Regions            | Ingot's metrics               | —        |
| Ingot is not receiving revocations                   | Forge Regions            | Hilt's and Ingot's logs, Loki | FIL-1646 |
| Ingot catalog shipping has stalled                   | Forge Regions            | Ingot's metrics               | FIL-1596 |
| Ingot is not reporting usage                         | Forge Regions            | Ingot's metrics               |          |
| Piri CommP is not keeping up                         | Forge Regions            | Piri's metrics                |          |
| Piri's owner wallet is low on FIL                    | Forge Regions            | Piri's metrics                |          |
| Appliance OpenBao snapshot is stale                  | Forge Regions            | snapshot stamp                | FIL-1745 |
| Appliance Postgres base backup is stale              | Forge Regions Postgres archive | base backup stamp       | FIL-1599 |
| Appliance Postgres WAL archive is failing            | Forge Regions Postgres archive | archiver stamp          | FIL-1599 |
| Appliance Postgres WAL archive is switched off       | Forge Regions Postgres archive | off-switch stamp        | FIL-1599 |
| Appliance container is not running                   | Forge Regions containers | cAdvisor, active role stamp   | FIL-1163, sc-1547 |
| OpenBao cannot unseal                                | Forge Regions outages    | OpenBao's logs, Loki          | FIL-1164 |
| Appliance site is failing most requests              | Forge Regions outages    | Caddy                         | FIL-1164 |
| OpenBao peer certificate expires within 30 days      | Forge OpenBao peers      | OpenBao peer report           | sc-1544  |
| OpenBao peer does not serve the pinned certificate   | Forge OpenBao peers      | OpenBao peer report           | sc-1544  |
| OpenBao Raft does not have exactly one voter         | Forge OpenBao peers      | OpenBao peer report           | sc-1544  |
| OpenBao peer report is missing                       | Forge OpenBao peers      | OpenBao peer report, stamp    | sc-1544  |
| OpenBao seal token is not renewing                   | Forge OpenBao seal token | OpenBao seal token report     | sc-1552  |
| OpenBao seal token has not been renewed for two days | Forge OpenBao seal token | OpenBao seal token report     | sc-1552  |
| Caddy certificate is not being renewed               | Forge Caddy certificates | Caddy cert report             | —        |
| Caddy certificate is about to expire                 | Forge Caddy certificates | Caddy cert report             | —        |
| Caddy does not serve a certificate for a site        | Forge Caddy certificates | Caddy cert report             | —        |
| Caddy certificate report is stale                    | Forge Caddy certificates | Caddy cert report             | —        |
| Caddy certificate report is missing                  | Forge Caddy certificates | Caddy cert report, stamp      | —        |
| Postgres primary commits without its standby         | Forge Postgres replication | Postgres replication report   | sc-328   |
| Postgres standby is far behind its primary           | Forge Postgres replication | Postgres replication report   | sc-328   |
| Postgres replication slot is close to its limit      | Forge Postgres replication | Postgres replication report   | sc-328   |
| Postgres replication report is stale                 | Forge Postgres replication | the report's file age         | sc-328   |
| The standby's copy of the Piri blobs is behind       | Forge Piri blob sync     | Piri blob sync report         | sc-1553  |
| Postgres standby is not streaming from its primary   | Forge standby readiness  | standby readiness report      | sc-1547  |
| Standby cannot take over                             | Forge standby readiness  | standby readiness report      | sc-1547  |
| Standby readiness report is missing or stale         | Forge standby readiness  | the report's file age, role stamp | sc-1547  |
| Container runs an image other than its pin           | Forge pinned images      | pinned image report           | —        |
| Central service CPU high                             | Forge capacity           | ECS, CloudWatch               | FIL-1214 |
| Central service memory high                          | Forge capacity           | ECS, CloudWatch               | FIL-1214 |
| Central database CPU high                            | Forge capacity           | RDS, CloudWatch               | FIL-1214 |
| Central database failed over                         | Forge Central database   | RDS, CloudWatch, prod         | FIL-1291 |
| Central database reader lag is high                  | Forge Central database   | RDS, CloudWatch, prod         | FIL-1291 |
| Central database free storage low                    | Forge Central database   | RDS, CloudWatch, staging      | FIL-1291 |
| Central database local storage low                   | Forge Central database   | RDS, CloudWatch, prod         | FIL-1291 |
| Appliance container memory high                      | Forge capacity           | cAdvisor, staging             | FIL-1214 |
| Appliance container CPU high                         | Forge capacity           | cAdvisor, staging             | FIL-1214 |
| Appliance host memory low                            | Forge capacity           | node exporter                 | FIL-1214 |
| Appliance ZFS cache squeezed by other memory use     | Forge capacity           | node exporter                 | sc-1280  |
| Appliance host CPU high                              | Forge capacity           | node exporter                 | FIL-1214 |
| FWSS proxy has a pending migration plan              | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| FWSS proxy announced or ran a migration              | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| FWSS proxy implementation changed                    | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| FWSS proxy owner changed                             | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| FWSS proxy VERSION changed                           | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| FWSS proxy watch is not reporting                    | Forge FWSS proxy         | fwss-watch's log, Loki        | —        |
| Compatibility server data volume will fill within 6 hours | Forge compatibility server | node exporter                 | —        |
| Compatibility server shard process keeps restarting  | Forge compatibility server | Alloy process exporter        | —        |
| Compatibility server process metrics are missing     | Forge compatibility server | deploy stamp, process exporter | —        |

"Appliance host memory low" and the forge-regions "Memory used" panels count the ZFS ARC above its
minimum (`node_zfs_arc_size - node_zfs_arc_c_min`) as available memory, because ZFS shrinks the
ARC under pressure while `MemAvailable` counts all of it as used. A host that does not export the
ARC series falls back to `MemAvailable` alone.

"Appliance ZFS cache squeezed by other memory use" is a warning for the case that rule no longer
sees: free memory plus the ARC has stayed below the ARC's cap (`node_zfs_arc_c_max`) for an hour,
so processes and the kernel use more than the budget the cap was sized on. A host without the ARC
series returns nothing, so the rule never fires there.

The three "Appliance ZFS pool" rules watch prod/us-east-2's pool `data` and staging's machine A's
pool `sp-pool`. The two nodes ship the same signals with different labels. A's
`node_zfs_zpool_state` comes from the host's own Alloy, without `service_name` or `node`, so the
rules select it by `appliance` and derive `node` and `region` from that label. The pool report's
`file` label is `/metrics/zfs_pool.prom` on prod and the host path
`/mnt/data/fil-one/control/state/metrics/zfs_pool.prom` on A, so the rules match any path ending in
`zfs_pool.prom`. "Appliance ZFS pool health is not reporting" also fires for either appliance when
it reconciles but sends neither the pool state nor the report.

"Piri's Prove task has not run in 1.5 proving periods" stays paused until Piri's Curio dependency
parses `PiecesAddedV2` events (FIL-1222). Until then every Prove run fails with "no subpiece found".
The pull request that deploys the fix removes its `is_paused = true` in
`terraform/envs/grafana/alerts.tf`.

"Appliance OpenBao snapshot is stale" fires when an appliance's last OpenBao raft snapshot in the
backup bucket is over 26 hours old. It reads `openbao_snapshot_last_success_timestamp`, which
infra-nodes' snapshot job stamps after each upload. Every live appliance in a backup stage owes a
snapshot, so the rule also fires for one that reconciles but reports no stamp at all, and alerts on
no data when none of them reports anything.

"Appliance Postgres base backup is stale" has the same shape, on
`postgres_basebackup_last_success_timestamp`, which infra-nodes' `backup-postgres.sh` stamps after
each daily base backup, and also fires for a listed appliance that reports no stamp at all.
"Appliance Postgres WAL archive is failing" fires when a WAL segment has waited over 15 minutes to
be archived, and still has ten minutes later, so about 25 to 30 minutes after it became ready. It
reads `postgres_wal_archive_oldest_pending_timestamp`, which each reconcile pass writes;
infra-nodes' `docs/observability.md` says why it reads that and not the failure count.
"Appliance Postgres WAL archive is switched off" fires as soon as the node's off switch has been
set for over 15 minutes, so 15 to 20 minutes after it was set, from
`postgres_wal_archive_discarding_since_timestamp`. While it is set, Postgres
reports every segment archived and uploads none, so the other two rules stay quiet and the archive
has a gap. All three are [FIL-1599](https://linear.app/filecoin-foundation/issue/FIL-1599)'s. Whether the backup bucket and a region's writer are set up correctly is
checked by `scripts/check-appliance-backup-access.sh <stage> <region>`, described in
[appliance-onboarding.md](appliance-onboarding.md#what-the-node-does-with-the-backup-key).

"Prod KMS key changed" and "Prod KMS key change denied" read CloudTrail's record of a guarded call
on the prod Aurora or OpenBao seal key or a DR replica: disabling a key, scheduling its deletion,
changing its policy, deleting or moving its alias, or moving its primary region. "Prod KMS key admin
role used or changed" reads an assumption of the key admin role, or a change to its trust or
permissions. The guard and the role are in [region-loss.md](region-loss.md#the-guard). EventBridge
rules in the prod bootstrap root match the calls in us-east-2, the DR region and, for IAM,
us-east-1, and write them to `/forge-central/prod/kms-key-changes`, one line per event:

```logql
{aws_log_group="/forge-central/prod/kms-key-changes"} | json
```

### The FWSS proxy

Only the FWSS proxy's owner can announce a migration, transfer ownership or change what the proxy
runs, so a change nobody planned means someone else holds the owner key. Each stage runs a function,
`fc-<stage>-fwss-watch`, that reads the proxy and RPC in its platform root's `chain` block every five
minutes and logs one line: the owner, `VERSION()`, the ERC-1967 implementation slot, and the pending
plan in storage slot 19, its target and `afterEpoch`. The reads follow the release
`fwss/upstream.env` pins, and [fwss-upgrade.md](fwss-upgrade.md) is the procedure that changes these
values on purpose.

Those four values can miss a migration. The owner can announce with a one-epoch delay and migrate
within one five-minute run, and a migration clears the plan and keeps the implementation, so one that
keeps the `VERSION()` route leaves all four as they were. Each run therefore also reads the proxy's
`UpgradeAnnounced` and `DiamondDelegateCall` logs over the last 40 blocks, twenty minutes, and logs
each on a `fwss proxy migration event` line with the event, its target and its transaction. An event
appears in up to four runs.

```logql
{aws_log_group="/aws/lambda/fc-staging-fwss-watch"} | json | msg = "fwss proxy state"
{aws_log_group="/aws/lambda/fc-staging-fwss-watch"} | json | msg = "fwss proxy migration event"
```

"FWSS proxy has a pending migration plan" fires while the plan's target is not the zero address.
The three change rules count the distinct values a stage logged in the last day, so each fires once
the value changes and resolves a day later. A release upgrade fires the VERSION rule; a Forge build
that keeps `VERSION()` fires none of the three, and the pending-plan and migration rules show its
upgrade. "FWSS proxy announced or ran a migration" fires for each event's transaction for a day.
"FWSS proxy watch is not reporting" fires for each alerting stage whose watch has logged no state
line in the last twenty minutes, including one whose function never ran. The watch logs neither
line when it cannot read both the state and the events. Every rule is a warning: an
announced migration can run one epoch later, so a page would rarely stop it, and only the owner key
can replace the plan. Staging watches its calibration proxy and prod its mainnet proxy, so each alert
names the one stage whose proxy changed.

The function runs from the provision image, selected by its `FORGE_FUNCTION` environment variable,
under a role that can write its own log group and nothing else. An image published before the
function existed runs the provision handler instead, which fails for want of its environment, so
"FWSS proxy watch is not reporting" fires until `make publish` ships a newer image to the stage.

## Adding an alert or panel

What a change needs so that on-call hears when it breaks. Appliance services (Piri, Ingot and the
rest) export their own telemetry, which fil-forge/infra-nodes ships; their alerts and panels still
live here.

- **Alerts** go in the rule group whose evaluation interval and no-data handling fit; the
  appliance has four, one of them, Forge Regions Postgres archive, only for the WAL archive's rules
  and only while an appliance archives. The groups are in `terraform/envs/grafana/`: most in
  `alerts.tf`, the capacity, database and FWSS proxy groups in `alerts_capacity.tf`,
  `alerts_database.tf` and `alerts_fwss.tf`. Each rule needs:
  - `team_name = "forge"` and a `component` (`central`, `appliance` or `usage`);
  - a `severity` chosen by the severity definitions above;
  - `stage` when it watches a stage. A Central rule gets it from its query's labels, from a label
    template over them, or as a literal for a rule that watches one stage; an appliance rule uses
    `local.appliance_stage_label`;
  - `notification_settings { policy = local.forge_policy }`, which routes it through the `forge`
    tree described above;
  - a `runbook_url`. A Central rule links to its own section of [RUNBOOK.md](RUNBOOK.md),
    headed by the rule's name, through `local.central_runbook`; an appliance rule links to
    fil-forge/infra-nodes' runbook.

  CI's `scripts/check-alert-routing.sh` fails the Grafana plan when a rule isn't routed. Add new
  rules at the end of their group, because the provider keeps each rule's uid by its position. Add
  a row to the rule table above.
- **Dashboard panels** go in the JSON under `terraform/envs/grafana/dashboards/`. Edit the JSON, or
  export it from the UI, then run `scripts/normalise-dashboard.sh` and commit the result; `make
  check` rejects a file that isn't normalised. Link a rule to its panel with `dashboard_url`,
  `__dashboardUid__` and `__panelId__`, as the existing rules do.
- **Telemetry.** Application metrics don't ship yet (see [What ships](#what-ships)), so a feature
  whose health can only be seen from inside a service needs that service to export the metric
  first.

## Logs

One service:

```logql
{aws_log_group="/forge-central/staging/hilt"}
```

Everything a stage writes, services and OpenBao and the Lambda together:

```logql
{service_name="forge-central-staging"}
```

Only errors, across the stage:

```logql
{service_name="forge-central-staging"} | json | level=~"(?i)error|fatal"
```

Everything Forge Central ships from the non-prod account (the constants module lists both account
ids):

```logql
{account_id="654654381893", aws_log_group=~"/forge-central/.*"}
```

The provision Lambda, which uses the AWS-defined log group format:

```logql
{aws_log_group="/aws/lambda/fc-staging-provision"}
```

A key the seed phase could not replicate to the DR region, or whose replica did not reach InSync
within two minutes, fails the stage's platform apply, and the workflow's `notify-failure` job
reports the failed job in Slack. The vault phase does the same for OpenBao's root token and recovery
keys. The error names the key and, for a failed replica, the reason Secrets Manager gave. A
replication denied by IAM is retried for up to five minutes, shared by all the keys, because a
grant added in the same apply takes a few seconds to propagate; each retry logs a
`replication denied` warning, and a denial that outlasts the five minutes fails the apply as above:

```logql
{aws_log_group=~"/aws/lambda/fc-(staging|prod)-provision"} |= "replica"
```

Nothing checks between applies, so a replica removed by hand is noticed only on the next seed or
vault run. The README's "Backup replicas of the keys" section has the command to check one.

From OpenBao 2.7 each central OpenBao task downloads the awskms seal plugin from ghcr.io as it
starts, and a task that cannot download it exits before it unseals. ECS keeps the running tasks
until their replacements pass health checks, so a failed deployment leaves OpenBao serving on the
old tasks. The apps apply's wait for every service in the cluster to reach steady state then times
out, and `notify-failure` reports the failed job in Slack. The task log names the cause:

```logql
{aws_log_group=~"/forge-central/.+/openbao"} |= "Error downloading plugins"
```

OpenBao's audit log, one JSON entry per request and one per response, in the same group as its
server log. Secret values and tokens are HMACed; paths, operations and the caller's address are
not. The log driver drops entries rather than block OpenBao when CloudWatch falls behind:

```logql
{aws_log_group="/forge-central/staging/openbao"} | json | type=~"request|response"
```

Hilt's AppRole logins:

```logql
{aws_log_group="/forge-central/staging/openbao"} | json | type="response" | request_path="auth/approle/login"
```

### Who invoked the provision Lambda

Each account runs a trail, `forge-central-provision-invocations`, that records every `Invoke` of
its provision functions and nothing else. EventBridge copies each stage's invocations to
`/forge-central/<stage>/provision-invocations`, kept 30 days, and the trail's bucket,
`forge-central-cloudtrail-<account>-us-east-2`, keeps them a year. The organization trail both
accounts sit under records management events only, so this trail is the only record of who invoked
the function.

The Lambda request ID ties the three logs together. CloudTrail records it as the invocation's
`requestID`, the function tags every line it writes with it as `request_id`, and it sends it to
OpenBao as the `X-Correlation-Id` header, which OpenBao's audit log records. AWS does not document
that CloudTrail's `requestID` is the ID the function sees; [the staging
check](#checking-the-invocation-trail-on-staging) confirms it. If it ever differs, match the
CloudTrail event to the function's `START RequestId:` line by function and time.

To find who stored or replaced a region's appliance root credentials, start from OpenBao's audit
log and read the invocation's ID from the header. A plain `| json` skips arrays, and OpenBao records
each header as an array, so the query names the field:

```logql
{aws_log_group="/forge-central/prod/openbao"} | json type, request_path="request.path", correlation_id="request.headers[\"x-correlation-id\"][0]" | type="response" | request_path="forge-central/appliance-root/data/<region>"
```

The function's lines for that invocation, starting with its phase and region:

```logql
{aws_log_group="/aws/lambda/fc-prod-provision"} | json | request_id="<correlation_id>"
```

The line that reports the write also carries `openbao_request_id`, OpenBao's own ID for it. In the
audit log, `| json` names that ID `request_id`, so the same name means different IDs in the two
groups.

The invocation, and who made it:

```logql
{aws_log_group="/forge-central/prod/provision-invocations"} | json | detail_requestID="<correlation_id>"
```

`detail_userIdentity_arn` names the caller. CI's apply role shows as
`assumed-role/forge-central-ci-apply/gha-apply-prod-<run_id>` (`gha-apply-staging-<run_id>` on
staging), and the run id finds the workflow run. An operator shows as their SSO role session.
`detail_sourceIPAddress` and `detail_userAgent` say where the call came from.

### Checking the invocation trail on staging

Run this once the non-prod regional bootstrap root is applied and staging runs a provision image
that tags its log lines. It uses no credentials and writes no secret. First, invoke staging's
function with a phase it does not have, which fails before it touches anything:

```bash
aws lambda invoke --region us-east-2 --function-name fc-staging-provision \
  --cli-binary-format raw-in-base64-out --payload '{"phase":"noop"}' \
  --log-type Tail --query LogResult --output text /dev/null | base64 -d
```

The output starts with `START RequestId: <id>`, and the JSON line after it carries
`"request_id":"<id>"`. A line without it means staging runs an older image. A few minutes later the
invocation is in Grafana:

```logql
{aws_log_group="/forge-central/staging/provision-invocations"} | json | detail_requestID="<id>"
```

Expect one event, with your session in `detail_userIdentity_arn`. No event means the trail or the
rule is not delivering: `aws cloudtrail get-trail-status --name forge-central-provision-invocations`
reports whether the trail is logging, and the rule's `FailedInvocations` metric in `AWS/Events`
whether EventBridge failed to write to the group. An event with a different `requestID` means the
two IDs differ: the lookup above then falls back to function and time, and this page should say so.
The event must not carry the payload; this returns nothing when it does not:

```logql
{aws_log_group="/forge-central/staging/provision-invocations"} |= "noop"
```

Then check that OpenBao records the header, with the plan-only call of the root-credentials phase.
It reads OpenBao and stores nothing, though it creates the phase's mount if it is missing and
registers the header for auditing:

```bash
aws lambda invoke --region us-east-2 --function-name fc-staging-provision \
  --cli-binary-format raw-in-base64-out --payload '{"phase":"appliance-root-store","region":"eu-central-3"}' \
  --log-type Tail --query LogResult --output text /dev/null | base64 -d
```

```logql
{aws_log_group="/forge-central/staging/openbao"} | json type, request_path="request.path", correlation_id="request.headers[\"x-correlation-id\"][0]" | type="response" | correlation_id="<id>"
```

Expect entries for `forge-central/appliance-root/metadata/eu-central-3`. None means OpenBao is not
auditing the header: the invocation's log says whether registering it failed. Do not store
credentials on staging to test the `data/` path, because that adds a version over the region's real
copy.

Last, after the next staging apply re-runs the vault phase, its invocation shows in the same group
with a `gha-apply-staging-<run_id>` session. That confirms the trail's selector matches the calls
CI makes, which name the function's `$LATEST` version, before prod relies on the same selector.

### Log labels

| Label            | Example                       | Set by                                                                  |
| ---------------- | ----------------------------- | ----------------------------------------------------------------------- |
| `aws_log_group`  | `/forge-central/staging/hilt` | Grafana, from the CloudWatch envelope. The one that names a service.    |
| `service_name`   | `forge-central-staging`       | Loki, derived from `service`. One value per stage.                      |
| `service`        | `forge-central-staging`       | The stage's Firehose.                                                   |
| `environment`    | `staging`                     | The stage's Firehose.                                                   |
| `account_id`     | `654654381893`                | Grafana, from the envelope.                                             |
| `origin`, `job`  | `cloudwatch`, `cloud/aws`     | Grafana. Every Firehose-delivered line carries both.                    |
| `detected_level` | `info`                        | Loki, parsed from the line.                                             |
| `aws_log_stream` | `hilt/hilt/3f9c…`             | Grafana. Structured metadata, so it is shown on a line but not indexed. |

A few lines per stage carry no `aws_log_group` and read
`CWL CONTROL MESSAGE: Checking health of destination Firehose.` CloudWatch Logs sends one when a
subscription filter is created and again on occasion afterwards; they are not from any service and
can be ignored.

`service_name` is per stage rather than per service because one Firehose carries the whole stage
and Loki derives that label from the Firehose's fixed attributes. Select a service by
`aws_log_group`; the group name already carries the stage, so no second matcher is needed.
Appliance logs, shipped by Alloy from the node, use `service_name=appliance-<stage>-<region>-<service>`
and `node` and `region` labels instead.

## Metrics

Metric names follow `aws_<namespace>_<metric>_<statistic>`, with the CloudWatch name in snake case
and one series per statistic: `_sum`, `_average`, `_minimum`, `_maximum`, `_sample_count`.
A stream sends a percentile only for the metrics its `statistics_configuration` names.
`terraform/modules/telemetry` names the load balancer's `TargetResponseTime` with its p99, which
reaches Grafana once the bootstrap roots that use the module are applied.
CloudWatch dimensions arrive as labels prefixed `dimension_`, and every series carries
`account_id`, `region` and `namespace`.

CPU across a stage's services:

```promql
aws_ecs_cpuutilization_average{dimension_ClusterName="fc-staging"}
```

Postgres connections on each of the stage's database instances. Staging runs one RDS instance
named `fc-staging`; prod runs an Aurora cluster whose instances are `fc-prod-1` and
`fc-prod-2`:

```promql
aws_rds_database_connections_average{dimension_DBInstanceIdentifier=~"fc-staging(-[0-9]+)?"}
```

Server errors returned by the stage's services, per target group:

```promql
sum by (dimension_TargetGroup) (aws_applicationelb_httpcode_target_5_xx_count_sum{dimension_LoadBalancer=~"app/fc-staging.*", dimension_AvailabilityZone="", dimension_TargetGroup!=""})
```

Server errors per minute, per service, over a five-minute window:

```promql
sum by (service) (
  label_replace(
    sum_over_time(aws_applicationelb_httpcode_target_5_xx_count_sum{dimension_LoadBalancer=~"app/fc-staging.*", dimension_AvailabilityZone="", dimension_TargetGroup!=""}[5m]),
    "service", "$1", "dimension_TargetGroup", "targetgroup/fc-staging-(.*)/.*"
  )
) / 5
```

The load balancer publishes every HTTP code metric three times: once per availability zone, once
per target group and once for the whole balancer. The two extra matchers keep the per-target-group
series only. CloudWatch publishes a 5xx count only in minutes when a service returned one, so an
empty result means the service returned no server errors in the window. Each sample is one minute's
count, so the query adds samples with `sum_over_time`.

Provision Lambda errors, arriving through fil-one/infra's stream:

```promql
aws_lambda_errors_sum{dimension_FunctionName="fc-staging-provision"}
```

The compatibility server's VPN tunnels, through this repo's stream. Each VPN connection's series
is 1 with both tunnels up and 0.5 with one; the series per tunnel address carry
`dimension_TunnelIpAddress` instead:

```promql
aws_vpn_tunnel_state_minimum{dimension_VpnId!="", dimension_TunnelIpAddress=""}
```

The warning rule reads that minimum, and the critical rule reads `aws_vpn_tunnel_state_maximum`,
which is 0 only when no tunnel was up during the minute.

Metric names can be browsed in Explore with the metrics browser, or with a regex against the name
list, `aws_ecs_.*` for example.

### Which label names a stage

| Namespace            | Label that carries the stage                                          |
| -------------------- | --------------------------------------------------------------------- |
| `AWS/ECS`            | `dimension_ClusterName="fc-<stage>"`, `dimension_ServiceName`         |
| `AWS/ApplicationELB` | `dimension_LoadBalancer=~"app/fc-<stage>.*"`, `dimension_TargetGroup` |
| `AWS/RDS`            | `dimension_DBInstanceIdentifier=~"fc-<stage>(-[0-9]+)?"`              |
| `AWS/NATGateway`     | `dimension_NatGatewayId`; the id is in the platform root's state      |
| `AWS/Lambda`         | `dimension_FunctionName="fc-<stage>-provision"`                       |
| `AWS/Firehose`       | `dimension_DeliveryStreamName="fc-<stage>-logs"`                      |

## Is the pipeline itself healthy

Each Firehose reports how old its oldest undelivered record is. A healthy stream sits at about the
sixty-second buffering interval; a value that keeps climbing means Grafana is refusing batches:

```promql
aws_firehose_delivery_to_http_endpoint_data_freshness_maximum{dimension_DeliveryStreamName=~"fc-.*-logs|forge-central-metrics"}
```

Every `AWS/Firehose` series reaches Grafana through the `forge-central-metrics` stream, that
stream's own freshness included. When Grafana refuses its batches, the series above stops updating
for every stream at once instead of climbing. Read staleness off `forge-central-metrics` alone.
CloudWatch publishes metrics every minute, so that stream always has records and its series goes
stale only when the stream is stuck. A log stream for a quiet stage reports no freshness while it
has nothing to deliver, and the direct CloudWatch lookup below returns no datapoints for it either.
The live reading for the metrics stream is in CloudWatch. Times are UTC in the form
`2026-09-14T13:00:00Z`:

```bash
aws cloudwatch get-metric-statistics --region us-east-2 --namespace AWS/Firehose \
    --metric-name DeliveryToHttpEndpoint.DataFreshness \
    --dimensions Name=DeliveryStreamName,Value=forge-central-metrics \
    --start-time <fifteen minutes ago> --end-time <now> --period 60 --statistics Maximum
```

The success metric counts the delivery requests Grafana accepted per minute. Firehose holds
records for sixty seconds before delivering, so on a quiet stream the requests received in one
minute are often delivered in the next, and a single minute of incoming requests with no success
means nothing. Compare the two over a window longer than the buffer; a stream that keeps receiving
requests while accepting none, window after window, is the same fault seen from the other side:

```promql
sum_over_time(aws_firehose_incoming_put_requests_sum{dimension_DeliveryStreamName="fc-staging-logs"}[10m])
```

```promql
sum_over_time(aws_firehose_delivery_to_http_endpoint_success_sum{dimension_DeliveryStreamName="fc-staging-logs"}[10m])
```

A batch Grafana refuses is written to the `forge-central-firehose-backup-<account id>-<region>` bucket under
a prefix named for the stream, and the reason is in the `/forge-central/firehose` CloudWatch log
group, one stream per Firehose. An empty bucket is the healthy state.

From the AWS side, the authoritative list of what a stage forwards. CloudWatch lists subscription
filters per log group only, so the loop asks each of the stage's groups in turn:

```bash
for group in /aws/lambda/fc-<stage>-provision $(aws logs describe-log-groups --region us-east-2 \
    --log-group-name-prefix /forge-central/<stage>/ \
    --query "logGroups[].logGroupName" --output text); do
  aws logs describe-subscription-filters --region us-east-2 --log-group-name "$group" \
    --query "subscriptionFilters[].[logGroupName,destinationArn]" --output text
done
aws cloudwatch list-metric-streams --region us-east-2
```

## CI timing

How long this repository's `Check and deploy` runs take, from
[`telemetry.yml`](../.github/workflows/telemetry.yml). Once a run completes, the telemetry workflow
rebuilds it from the GitHub API and sends it over OTLP to this stack, under `job="infra-central-ci"`.
fil-one's CI arrives the same way under `job="filone-ci"`, and infra-nodes' under
`job="infra-nodes-ci"`. A rerun is reported again as its own attempt. A cancelled run and a fork's
pull request send nothing.

Three metrics in the Metrics data source, each labelled with `workflow_name` and `repository`, and
the job ones with `job_name` and `job_conclusion`:

- `github_workflow_duration_seconds`, how long the whole run took;
- `github_job_duration_seconds`, how long each job ran;
- `github_job_queued_duration_seconds`, how long each job waited for a runner.

Every reported run:

```promql
github_workflow_duration_seconds{job="infra-central-ci"}
```

Each job's longest run over the past week:

```promql
max by (job_name) (
  max_over_time(github_job_duration_seconds{job="infra-central-ci", workflow_name="Check and deploy"}[7d])
)
```

Every run is also a trace in Tempo, one span per job and step. These CI traces are the only traces
this repository sends; the stages send none.

```traceql
{ resource.service.name = "infra-central-ci" && resource.ci.pipeline.name = "Check and deploy" }
```

The export authenticates with the `OTEL_EXPORTER_OTLP_HEADERS` fil-forge organization secret,
`Authorization=Basic <base64 of instance-id:token>` for the stack's OTLP gateway with a token that
can write metrics and traces. A broken export shows up as failed `CI telemetry` runs in the Actions
tab and as gaps in the series above. Nothing operational reads these numbers, so there is no alert.
