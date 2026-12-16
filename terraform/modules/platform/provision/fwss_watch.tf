# The FWSS proxy watch.
#
# Every five minutes a second function, built from the provision image, reads
# the stage's FWSS proxy and logs its owner, VERSION, ERC-1967 implementation
# and pending migration plan on one line. The line ships to Loki with the rest
# of the stage's logs, and Grafana's "Forge FWSS proxy" rules compare it over
# time (terraform/envs/grafana/alerts_fwss.tf, docs/observability.md).
#
# It reads the proxy and RPC from var.chain, the same block the fund phase and
# the services use, so the watch follows the stage onto a new proxy in the
# commit that moves it.
#
# A function of its own, rather than a phase of the provision function, for
# two reasons. Its role writes its log and can do nothing else, where the
# provision role reads every key in the stage. And the trail in
# modules/provision-invocations records each Invoke of the provision function
# so that an investigation can find who wrote a credential; a scheduled read
# every five minutes would bury those few calls a day.
#
# Outside the VPC: it needs nothing there, and a function outside a VPC reaches
# the public RPC directly.

locals {
  fwss_watch_name = "fc-${var.stage}-fwss-watch"
}

resource "aws_lambda_function" "fwss_watch" {
  function_name = local.fwss_watch_name
  role          = aws_iam_role.fwss_watch.arn
  package_type  = "Image"
  image_uri     = "${var.image_repository_url}@${var.image_digest}"
  architectures = ["arm64"]

  # The function gives the RPC 45 seconds and logs the error when it runs out.
  timeout     = 60
  memory_size = 128

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.fwss_watch.name
  }

  environment {
    variables = {
      # Selects the watch's handler in cmd/provision.
      FORGE_FUNCTION      = "fwss-watch"
      FORGE_STAGE         = var.stage
      FORGE_CHAIN_RPC_URL = var.chain.rpc_url
      FORGE_CHAIN_ID      = tostring(var.chain.chain_id)
      FORGE_FWSS_ADDRESS  = var.chain.contracts.fwss
    }
  }

  tags = { Name = local.fwss_watch_name }
}

resource "aws_cloudwatch_log_group" "fwss_watch" {
  name              = "/aws/lambda/${local.fwss_watch_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_log_subscription_filter" "fwss_watch_grafana" {
  count = var.log_forwarding == null ? 0 : 1

  name            = "grafana-loki"
  log_group_name  = aws_cloudwatch_log_group.fwss_watch.name
  filter_pattern  = ""
  destination_arn = var.log_forwarding.firehose_arn
  role_arn        = var.log_forwarding.role_arn
}

resource "aws_iam_role" "fwss_watch" {
  name               = local.fwss_watch_name
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

data "aws_iam_policy_document" "fwss_watch" {
  statement {
    sid       = "WriteOwnLog"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.fwss_watch.arn}:*"]
  }
}

resource "aws_iam_role_policy" "fwss_watch" {
  name   = local.fwss_watch_name
  role   = aws_iam_role.fwss_watch.id
  policy = data.aws_iam_policy_document.fwss_watch.json
}

# Five minutes, the "Forge FWSS proxy" group's evaluation interval. Each run
# makes six requests to the public RPC.
resource "aws_cloudwatch_event_rule" "fwss_watch" {
  name                = local.fwss_watch_name
  description         = "Reads the stage's FWSS proxy for the Forge FWSS proxy alerts."
  schedule_expression = "rate(5 minutes)"
}

resource "aws_cloudwatch_event_target" "fwss_watch" {
  rule = aws_cloudwatch_event_rule.fwss_watch.name
  arn  = aws_lambda_function.fwss_watch.arn
}

resource "aws_lambda_permission" "fwss_watch" {
  statement_id  = "AllowScheduledRead"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.fwss_watch.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.fwss_watch.arn
}
