# Backup writers can read WAL-G's base backup stop sentinels

Appliances archive Postgres's WAL and take base backups with WAL-G v3.0.10, pinned in
[infra-nodes#494](https://github.com/fil-forge/infra-nodes/pull/494). Before that version uploads a
base backup, it checks whether the backup's stop sentinel already exists, and fails the backup on any
answer but the object or a 404. The writer's policy in [Appliance backups go to a compliance-locked
bucket in central](2026-11-appliance-backup-target.md#what-a-writer-can-do) lets a writer read only
timeline history files, so S3 refuses the check with a 403 and every base backup fails. WAL pushes
are not affected.

Each region's writer can now also read its own stop sentinels: `s3:GetObject` on
`<region>/postgres/*_backup_stop_sentinel.json`.

## What a writer can do

| Action | On | Why |
| --- | --- | --- |
| `s3:PutObject`, `s3:AbortMultipartUpload` | `<region>/*` | Every backup upload, multipart included |
| `s3:GetObject` | `<region>/postgres/*.history*` | WAL-G's overwrite check |
| `s3:GetObject` | `<region>/postgres/*_backup_stop_sentinel.json` | WAL-G's check before a base backup |
| `s3:ListBucket` | the bucket, with `s3:prefix` like `<region>/*` | So those checks see 404 for a missing file |

A stop sentinel records the backup's name, WAL positions, sizes and timestamps, and no table data.
Like the history file read, it is an exception to "no appliance can read a backup" that reveals no
data. The pattern matches only under the region's own prefix, so no appliance can read another
region's sentinels.

## What v3.0.10 does before a base backup

1. It reserves the backup's name by putting a small marker at
   `<region>/postgres/<archive>/backup_reservations/basebackups_005/<name>.json` with
   `If-None-Match: *`, which succeeds only where nothing is stored yet. The marker stays in place.
   `s3:PutObject` already covers it.
2. It sends a `HeadObject` for `<region>/postgres/<archive>/basebackups_005/<name>_backup_stop_sentinel.json`,
   which needs `s3:GetObject`. This is the check the grant is for.

## Pinning v3.0.9 instead

v3.0.9 makes neither request and works under the earlier policy. Pinning it would hold both nodes on
an older release, and a later move to v3.0.10 or after would meet the same check. The grant reads
nothing but metadata, so it costs less than the pin.

## What is not shown yet

Two things this rests on have been tried only against MinIO, not S3:

- **The 404.** For a key that does not exist, S3 answers 404 only to a caller holding
  `s3:ListBucket`, and 403 otherwise. The writer's `s3:ListBucket` is limited by an `s3:prefix`
  condition, and a request for an object carries no `s3:prefix`, so whether the conditioned grant
  counts for that answer is unconfirmed. The history file read relies on the same answer.
- **The reservation.** Whether S3 honours `If-None-Match: *` on a bucket with Object Lock.

`scripts/check-appliance-backup-access.sh <stage> <region>` checks both against the live bucket: a
missing history file and a missing sentinel must answer 404, and a second conditional put to the
same key must be refused. Run it on staging once this applies, before staging's first base backup is
expected to work. If the 404 fails, the choice is between an unconditioned `s3:ListBucket`, which
lets each appliance list the key names of every region's backups, and another way past the check.
