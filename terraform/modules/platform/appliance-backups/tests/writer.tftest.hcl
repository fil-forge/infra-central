# Plans the module against a mock AWS: no credentials.
mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
}

variables {
  stage          = "any-stage"
  account_id     = "000000000000"
  regions        = ["any-region"]
  retention_days = 1
}

# The onboarding doc relies on this: a node whose address changes keeps its
# backup key, because nothing in the writer's policy names an address.
run "grants_the_writer_access_from_any_source_address" {
  command = plan

  assert {
    condition = length([
      for statement in data.aws_iam_policy_document.writer["any-region"].statement : statement
      if anytrue([for condition in statement.condition : strcontains(lower(condition.variable), "sourceip")])
    ]) == 0
    error_message = "No statement in the writer's policy should be conditioned on the caller's source address."
  }
}

# The decision record's "no appliance can read a backup" rests on this: the
# writer reads only the two kinds of small file WAL-G checks before an upload,
# under its own region's prefix, lists only that prefix, and has no action
# beyond the four it needs.
run "lets_the_writer_read_only_history_files_and_stop_sentinels" {
  command = plan

  override_resource {
    target = aws_s3_bucket.this
    values = { arn = "arn:aws:s3:::any-bucket" }
  }

  assert {
    condition = toset(flatten([
      for statement in data.aws_iam_policy_document.writer["any-region"].statement : statement.resources
      if contains(statement.actions, "s3:GetObject")
      ])) == toset([
      "arn:aws:s3:::any-bucket/any-region/postgres/*.history*",
      "arn:aws:s3:::any-bucket/any-region/postgres/*_backup_stop_sentinel.json",
    ])
    error_message = "The writer should read only timeline history files and base backup stop sentinels under its own region's postgres/ prefix."
  }

  assert {
    condition = toset(flatten([
      for statement in data.aws_iam_policy_document.writer["any-region"].statement : statement.actions
      ])) == toset([
      "s3:PutObject", "s3:AbortMultipartUpload", "s3:GetObject", "s3:ListBucket",
    ])
    error_message = "The writer's policy should grant PutObject, AbortMultipartUpload, GetObject and ListBucket and nothing else."
  }

  assert {
    condition = [
      for statement in data.aws_iam_policy_document.writer["any-region"].statement : [
        for c in statement.condition : { test = c.test, variable = c.variable, values = toset(c.values) }
      ]
      if contains(statement.actions, "s3:ListBucket")
      ] == [[
        { test = "StringLike", variable = "s3:prefix", values = toset(["any-region/*"]) },
    ]]
    error_message = "The writer should list only under its own region's prefix."
  }
}

# The decision record's "Who can read the backups" rests on this: the AWS-managed
# ReadOnlyAccess policy grants s3:GetObject on every bucket, and the bucket
# policy takes this bucket's objects back out of it for the ReadOnlyAccess SSO
# role in the bucket's account.
run "denies_the_read_only_sso_role_object_reads" {
  command = plan

  override_resource {
    target = aws_s3_bucket.this
    values = { arn = "arn:aws:s3:::any-bucket" }
  }

  assert {
    condition = [
      for statement in data.aws_iam_policy_document.bucket.statement : {
        actions   = toset(statement.actions)
        resources = toset(statement.resources)
        principals = [
          for p in statement.principals : { type = p.type, identifiers = toset(p.identifiers) }
        ]
        conditions = [
          for c in statement.condition : { test = c.test, variable = c.variable, values = toset(c.values) }
        ]
      }
      if statement.sid == "DenyReadOnlySsoObjectReads" && statement.effect == "Deny"
      ] == [{
        actions    = toset(["s3:GetObject", "s3:GetObjectVersion"])
        resources  = toset(["arn:aws:s3:::any-bucket/*"])
        principals = [{ type = "*", identifiers = toset(["*"]) }]
        conditions = [{
          test     = "ArnLike"
          variable = "aws:PrincipalArn"
          values   = toset(["arn:aws:iam::000000000000:role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_ReadOnlyAccess_*"])
        }]
    }]
    error_message = "The bucket policy should deny GetObject and GetObjectVersion on every object to the ReadOnlyAccess SSO role of the bucket's account."
  }
}
