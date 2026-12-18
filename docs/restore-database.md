# Repairing a stage's database from a point in time

A stage's database holds the data of sprue, hilt, swarf, delegator and plc, and OpenBao's storage.
When some of that data is damaged, by a bad migration, a bug or a mistaken write, this runbook
restores an earlier copy of the database into a scratch cluster, works out what the damage changed,
and applies the repair to the live database
([FIL-1149](https://linear.app/filecoin-foundation/issue/FIL-1149)).

The live database is never restored in place. It always stays at its latest point, and only the
repair is written to it.

| Stage | Engine | Point-in-time window |
|---|---|---|
| prod | Aurora PostgreSQL 18, cluster `fc-prod`, members `fc-prod-1` and `fc-prod-2` | 35 days |
| staging | RDS PostgreSQL 18, instance `fc-staging` | 7 days |

## Why the live database is never rolled back

Rolling the live database back to a time T would lose everything written after T that is still
needed, not only the damage:

- The services lose their writes after T, while S3, the chain, the appliances and FilOne keep
  theirs. Central would no longer know tenants, buckets, keys and appliances that exist everywhere
  else, and would know again those that were deleted.
- OpenBao loses the unseal tokens and hilt credentials it issued after T, and the ones it revoked
  after T work again. A transit key created after T is gone for good, and so is every appliance
  disk sealed with it.

The steps are written for prod's Aurora cluster. Staging runs an RDS instance and follows
[the RDS variant](#staging-rds) for steps 1, 2 and 6.

## 1. Choose T

T is the last time the damaged data was still good: just before the bad deploy, migration or
write. Read the restore window from the cluster:

```bash
aws rds describe-db-clusters --db-cluster-identifier fc-prod \
  --query 'DBClusters[0].[EarliestRestorableTime,LatestRestorableTime]'
```

Write down which databases, and which tables in them, the damage reached. The repair touches only
those.

## 2. Restore into a scratch cluster

Restore the cluster to T under a scratch name, give it one member, and give it a managed master
secret. Nothing points at it, and the services keep running on the live cluster throughout. `TS`
names the scratch cluster; step 6 deletes it by the same name, so note its value.

```bash
TS="$(date -u +%Y%m%d%H%M)"
key="$(aws kms describe-key --key-id alias/fc-prod-aurora --query KeyMetadata.Arn --output text)"
sg="$(aws ec2 describe-security-groups --filters Name=group-name,Values=fc-prod-database \
  --query 'SecurityGroups[0].GroupId' --output text)"
aws rds restore-db-cluster-to-point-in-time \
  --source-db-cluster-identifier fc-prod --db-cluster-identifier fc-prod-scratch-$TS \
  --restore-to-time $T --kms-key-id "$key" \
  --db-subnet-group-name fc-prod --vpc-security-group-ids "$sg" \
  --db-cluster-parameter-group-name fc-prod-aurora-postgresql18
aws rds wait db-cluster-available --db-cluster-identifier fc-prod-scratch-$TS
aws rds create-db-instance --db-cluster-identifier fc-prod-scratch-$TS \
  --db-instance-identifier fc-prod-scratch-$TS-1 --engine aurora-postgresql \
  --db-instance-class db.r8g.large --no-publicly-accessible
aws rds wait db-instance-available --db-instance-identifier fc-prod-scratch-$TS-1
aws rds modify-db-cluster --db-cluster-identifier fc-prod-scratch-$TS \
  --manage-master-user-password --apply-immediately
aws rds describe-db-clusters --db-cluster-identifier fc-prod-scratch-$TS \
  --query 'DBClusters[0].[Status,Endpoint,MasterUserSecret.SecretArn,MasterUserSecret.SecretStatus]'
```

The restore takes no managed-password setting, so the secret comes from the last call. Go on once
the cluster is `available` and its secret is `active`.

## 3. Open a session to both databases

Both clusters accept connections only from inside the stage's VPC, from the service tasks' and the
provision Lambda's security groups. The repo has no ready-made session for an operator yet. Until it
has one, run `psql` from a one-off Fargate task in the stage's ECS cluster, in the private subnets
with the service tasks' security group, and give it the master secrets of both clusters.

Connect to the live cluster with a role that can read and write the damaged database, and to the
scratch cluster read-only.

## 4. Work out the repair

For each damaged table, compare the scratch copy, which holds the data as it was at T, with the live
one, which holds the damage and every valid write since. The repair puts back what the damage
changed and keeps the valid writes made after T, such as objects uploaded since. How that is decided
depends on the table and the damage, so write it as SQL against both copies and have a second person
review it before it runs.

OpenBao's storage is one table, `openbao_kv_store`, keyed by path. Its rows are encrypted with
OpenBao's own keyring, which the scratch copy shares, so a row copied back for a damaged path reads
as it did at T. Copy back only the paths the damage reached: a token, key or credential outside
them keeps its live state.

## 5. Apply the repair

An apply that restarts the affected service while the repair runs can let it write over the repair.
Block merges to `main` with a temporary repository ruleset that restricts updates to the default
branch and lets repository admins bypass it through a pull request. Then disable the workflows that
apply, merge or push on their own:

```bash
for wf in check-and-deploy promote auto-merge-dependabot bump-deployed-image refresh-bump-prs; do
  gh workflow disable $wf.yml --repo fil-forge/infra-central
done
```

Disabling a workflow leaves the runs it has already created. `check-and-deploy.yml` queues a run
behind the one in progress instead of cancelling it, so an apply can be waiting to start. List every
run that has not completed, whatever its status:

```bash
gh run list --repo fil-forge/infra-central --limit 200 --json databaseId,workflowName,status \
  --jq '.[] | select(.status != "completed") | "\(.databaseId) \(.workflowName) \(.status)"'
```

Cancel each run that has not started (`queued`, `requested`, `waiting`, `pending` or
`action_required`) with `gh run cancel <id>`. Let a run that is `in_progress` finish, because
cancelling an apply partway can leave resources and state disagreeing. Go on once the list is empty.
One workflow applies both stages, so the freeze holds staging too.

Stop the service whose database the repair touches, apply the repair in one transaction, and start
the service again:

```bash
aws ecs update-service --cluster fc-prod --service fc-prod-$SERVICE --desired-count 0 >/dev/null
scripts/wait-services-stable.sh fc-prod
# apply the reviewed SQL to the live database in one transaction
aws ecs update-service --cluster fc-prod --service fc-prod-$SERVICE --desired-count 1 >/dev/null
scripts/wait-services-stable.sh fc-prod
make smoke STAGE=prod
```

OpenBao runs three tasks; start it again with `--desired-count 3`. The other services keep running
throughout.

Re-enable the workflows and delete the ruleset once the smoke test passes.

## 6. Delete the scratch cluster

The scratch cluster holds a full copy of the stage's data. Delete it once the repair is confirmed:

```bash
aws rds delete-db-instance --db-instance-identifier fc-prod-scratch-$TS-1
aws rds wait db-instance-deleted --db-instance-identifier fc-prod-scratch-$TS-1
aws rds delete-db-cluster --db-cluster-identifier fc-prod-scratch-$TS --skip-final-snapshot
```

## Staging (RDS)

Staging runs one RDS instance, `fc-staging`. Steps 4 and 5 are the same with `staging` in place
of `prod`.

In step 1, read the window from the instance's automated backups:

```bash
aws rds describe-db-instance-automated-backups --db-instance-identifier fc-staging \
  --query 'DBInstanceAutomatedBackups[0].RestoreWindow.[EarliestTime,LatestTime]'
```

In step 2, restore under a scratch name with the live instance's class and parameter group, which
`describe-db-instances` shows:

```bash
aws rds describe-db-instances --db-instance-identifier fc-staging \
  --query 'DBInstances[0].[DBInstanceClass,DBParameterGroups[0].DBParameterGroupName]'
TS="$(date -u +%Y%m%d%H%M)"
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier fc-staging \
  --target-db-instance-identifier fc-staging-scratch-$TS \
  --restore-time $T \
  --db-instance-class <class> --db-subnet-group-name fc-staging \
  --vpc-security-group-ids <fc-staging-database> --db-parameter-group-name <group> \
  --no-multi-az --no-publicly-accessible
aws rds modify-db-instance --db-instance-identifier fc-staging-scratch-$TS \
  --manage-master-user-password --apply-immediately
```

RDS refuses `--manage-master-user-password` on a PostgreSQL restore, which is why it is a separate
call once the instance is available. RDS takes a first automated backup of the restored instance
before it reports `available`. `aws rds wait db-instance-available` gives up after 30 minutes, so
poll the status when the restore and the backup together may run longer.

In step 6, delete it with `aws rds delete-db-instance --db-instance-identifier fc-staging-scratch-$TS
--skip-final-snapshot`.

## Timings

These come from a rehearsal of an earlier version of this runbook, which restored in place, on
2026-11-12 on a throwaway Aurora cluster with `db.r8g.large` members. The restore it timed is the
same as step 2 here.

| Step | Aurora, 2026-11-12 |
|---|---|
| Restore to T | 4 min |
| Members | 9 min |
| Managed master secret | 2 min |

## Copying the data to the DR region

This copy is for when the stage's region is unavailable, not for repairs: the services come up in
the DR region against it, which the region-loss runbook
([FIL-1297](https://linear.app/filecoin-foundation/issue/FIL-1297)) covers. The snapshot and the
copy need the stage's region, so they must have run before it went down; during the outage only
the restore runs.

To get a copy of the cluster's data into the DR region (`dr_region` in
`terraform/modules/shared/constants`), take a snapshot in the stage's region, copy it across, and
restore the copy there as a new cluster with one member, as the commands below do. `$REGION` is the
stage's region and `$DR` the DR region. The copy is encrypted
under the DR region's replica of `alias/fc-prod-aurora`, which
[#355](https://github.com/fil-forge/infra-central/pull/355) adds, so it needs no re-encryption step.
The restore needs a DB subnet group and a security group in the DR region.

```bash
TS="$(date -u +%Y%m%d%H%M)"
aws rds create-db-cluster-snapshot --region $REGION \
  --db-cluster-identifier fc-prod --db-cluster-snapshot-identifier fc-prod-dr-$TS
aws rds wait db-cluster-snapshot-available --region $REGION \
  --db-cluster-snapshot-identifier fc-prod-dr-$TS
key="$(aws kms describe-key --region $DR --key-id alias/fc-prod-aurora \
  --query KeyMetadata.Arn --output text)"
aws rds copy-db-cluster-snapshot --region $DR --source-region $REGION \
  --source-db-cluster-snapshot-identifier \
    "arn:aws:rds:$REGION:<account>:cluster-snapshot:fc-prod-dr-$TS" \
  --target-db-cluster-snapshot-identifier fc-prod-dr-$TS --kms-key-id "$key"
aws rds wait db-cluster-snapshot-available --region $DR \
  --db-cluster-snapshot-identifier fc-prod-dr-$TS
aws rds restore-db-cluster-from-snapshot --region $DR \
  --db-cluster-identifier fc-prod-dr-$TS --snapshot-identifier fc-prod-dr-$TS \
  --engine aurora-postgresql --kms-key-id "$key" \
  --db-subnet-group-name <subnet group> --vpc-security-group-ids <security group>
aws rds wait db-cluster-available --region $DR --db-cluster-identifier fc-prod-dr-$TS
aws rds create-db-instance --region $DR --db-cluster-identifier fc-prod-dr-$TS \
  --db-instance-identifier fc-prod-dr-$TS-1 --engine aurora-postgresql \
  --db-instance-class db.r8g.large --no-publicly-accessible
aws rds wait db-instance-available --region $DR --db-instance-identifier fc-prod-dr-$TS-1
aws rds modify-db-cluster --region $DR --db-cluster-identifier fc-prod-dr-$TS \
  --manage-master-user-password --apply-immediately
```

The copy holds the data as it was shortly after the snapshot was requested, not at
`SnapshotCreateTime`, which reports when the snapshot finished, minutes later. Judge what the copy
holds by its newest data.

A rehearsal on a throwaway cluster with about 5 GB of data timed it at 19 minutes from the snapshot
to a usable cluster, and every row matched the source:

| Step | Time |
|---|---|
| Snapshot | 3 min |
| Copy to the DR region | 6 min |
| Restore the cluster | 4 min |
| Add a `db.r8g.large` member | 5 min |
| Managed master secret | 1 min |
