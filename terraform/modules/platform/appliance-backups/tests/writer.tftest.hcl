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
