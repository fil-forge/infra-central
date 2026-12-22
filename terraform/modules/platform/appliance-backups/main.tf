# Where regional appliances push their Postgres WAL and base backups and their
# OpenBao raft snapshots: one bucket per stage, one writer user per region.
#
# The bucket is locked in compliance mode, so no credential, an administrator's
# included, can delete or overwrite a backup until its retention ends. Each
# region's user can add objects under its own prefix and read nothing but two
# kinds of small file WAL-G checks before an upload: Postgres timeline history
# files and base backup stop sentinels. The bucket policy keeps the
# ReadOnlyAccess SSO role from reading any backup. Why it is shaped this way is
# in docs/decisions/2026-11-appliance-backup-target.md.
#
# The access keys are not created here. The provision Lambda's
# appliance-backup-key phase mints them, so no secret enters Terraform state.

locals {
  bucket_name = "forge-nodes-backups-${var.stage}-${var.account_id}"
  user_prefix = "forge-nodes-backup-${var.stage}-"
}

# A compliance-locked object cannot be deleted before its retention ends, so
# neither can the bucket holding it. prevent_destroy rejects a plan that would
# try, here and on the three resources below whose removal would change what
# is kept and for how long.
resource "aws_s3_bucket" "this" {
  bucket              = local.bucket_name
  object_lock_enabled = true

  tags = { Name = local.bucket_name }

  lifecycle {
    prevent_destroy = true

    precondition {
      condition     = length(local.bucket_name) <= 63
      error_message = "The bucket name ${local.bucket_name} is ${length(local.bucket_name)} characters; S3 allows 63."
    }
  }
}

# Object Lock requires versioning, and S3 turns it on with the lock. Declaring it
# keeps Terraform's view the same as the bucket's.
resource "aws_s3_bucket_versioning" "this" {
  bucket = aws_s3_bucket.this.id

  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_object_lock_configuration" "this" {
  bucket = aws_s3_bucket.this.id

  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = var.retention_days
    }
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [aws_s3_bucket_versioning.this]
}

# SSE-S3 rather than a KMS key. A multipart upload under SSE-KMS needs
# kms:Decrypt on the uploader, which would hand every appliance the key that
# was meant to gate reads.
resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket                  = aws_s3_bucket.this.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# An object's current version gets a delete marker once its retention ends, and
# the version behind it is deleted a day later, after its lock has lapsed. A
# backup is therefore gone a day after its retention ends, retention_days + 1
# days after it was written. A put to an existing key leaves the earlier version
# locked and noncurrent, and it goes the day after its own retention ends.
#
# Lifecycle rules apply to every object already in the bucket, so a change to
# retention_days reaches backups written before it. The lock each version took
# when it was written does not change: compliance mode cannot shorten it. After
# a cut, a backup older than the new retention gets its delete marker at the
# next lifecycle run, and its version stays, stored and billed, until the day
# after its original lock lapses.
resource "aws_s3_bucket_lifecycle_configuration" "this" {
  bucket = aws_s3_bucket.this.id

  rule {
    id     = "expire-backups"
    status = "Enabled"

    filter {}

    expiration {
      days = var.retention_days
    }
  }

  rule {
    id     = "delete-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }

  # Its own rule, because S3 refuses expired_object_delete_marker beside days.
  # Without it a key whose versions have all gone keeps its delete marker, and
  # the marker is listed forever.
  rule {
    id     = "remove-expired-delete-markers"
    status = "Enabled"

    filter {}

    expiration {
      expired_object_delete_marker = true
    }
  }

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [aws_s3_bucket_versioning.this]
}

data "aws_iam_policy_document" "bucket" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.this.arn, "${aws_s3_bucket.this.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # The AWS-managed ReadOnlyAccess policy grants s3:GetObject on every bucket,
  # and a Postgres backup holds table data and Piri's wallet key. A deny in the
  # bucket policy overrides that grant. The role can still list the bucket,
  # which the OpenBao root token runbook does to find a snapshot's key.
  statement {
    sid       = "DenyReadOnlySsoObjectReads"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = ["${aws_s3_bucket.this.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      # Identity Center puts its roles under /aws-reserved/sso.amazonaws.com/,
      # with a region segment in some accounts and none in others.
      values = ["arn:aws:iam::${var.account_id}:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_ReadOnlyAccess_*"]
    }
  }
}

resource "aws_s3_bucket_policy" "this" {
  bucket = aws_s3_bucket.this.id
  policy = data.aws_iam_policy_document.bucket.json

  # S3 rejects a policy write while the public access block is being applied.
  depends_on = [aws_s3_bucket_public_access_block.this]
}

# One writer per region. Moving a label to retired_appliance_regions removes it
# from var.regions, so the next apply deletes the user and, through
# force_destroy, the access key the provision Lambda minted for it. The node's
# uploads stop within seconds; the backups it already wrote expire on schedule.
resource "aws_iam_user" "writer" {
  for_each = toset(var.regions)

  name          = "${local.user_prefix}${each.key}"
  force_destroy = true

  tags = { Region = each.key }

  lifecycle {
    precondition {
      condition     = length("${local.user_prefix}${each.key}") <= 64
      error_message = "The user name ${local.user_prefix}${each.key} is ${length("${local.user_prefix}${each.key}")} characters; IAM allows 64. Shorten the region label."
    }
  }
}

data "aws_iam_policy_document" "writer" {
  for_each = toset(var.regions)

  # PutObject covers every step of a multipart upload. No DeleteObject: a writer
  # that cannot delete cannot leave a delete marker in front of a backup either.
  statement {
    sid       = "WriteOwnBackups"
    actions   = ["s3:PutObject", "s3:AbortMultipartUpload"]
    resources = ["${aws_s3_bucket.this.arn}/${each.key}/*"]
  }

  # WAL-G reads a timeline history file back before uploading one under the same
  # name, and refuses to overwrite it if the content differs. These files carry
  # timeline switch points and no table data.
  statement {
    sid       = "ReadOwnTimelineHistory"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this.arn}/${each.key}/postgres/*.history*"]
  }

  # From v3.0.10, WAL-G checks whether a base backup's stop sentinel already
  # exists before it uploads the backup, and goes ahead only on a 404. A
  # sentinel holds backup metadata (WAL positions, sizes, times, the host name
  # and data directory) and no table data.
  statement {
    sid       = "ReadOwnBackupStopSentinels"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this.arn}/${each.key}/postgres/*_backup_stop_sentinel.json"]
  }

  # Lets the reads above answer 404 for a file that does not exist yet, where
  # without ListBucket S3 answers 403 and WAL-G fails, and lets WAL-G list a
  # base backup's folder before it uploads one. The prefix keeps each appliance
  # from listing the key names of every other region's backups.
  statement {
    sid       = "ListOwnPrefix"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.this.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.key}/*"]
    }
  }
}

resource "aws_iam_user_policy" "writer" {
  for_each = aws_iam_user.writer

  name   = "write-backups"
  user   = each.value.name
  policy = data.aws_iam_policy_document.writer[each.key].json
}
