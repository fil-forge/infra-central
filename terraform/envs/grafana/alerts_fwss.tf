# Forge's FWSS proxy: its pending migration plan, owner, VERSION and ERC-1967
# implementation. Only the proxy's owner can change any of them, so a change
# nobody planned means the owner key is in someone else's hands, and upstream's
# UPGRADE-CHECKLIST.md treats an unplanned announcement as an incident.
#
# Each stage's fc-<stage>-fwss-watch function reads the proxy in its chain block
# every five minutes and logs one "fwss proxy state" line, which reaches Loki
# under the function's log group with the stage in the environment label
# (modules/platform/provision/fwss_watch.tf). Staging and prod run calibration's
# proxy today, so both stages alert on the same change.
#
# Every rule is a warning. A migration can run one epoch after it is announced,
# so a page would rarely arrive in time to stop it, and the remedy is the owner
# key's to apply: announce again to replace the plan, or move the stages to a
# new proxy.
#
# The change rules count the distinct values seen in a day, so each fires on the
# first evaluation after a change and resolves a day later. A planned upgrade
# fires them too; silence them on stage for the day. They read no data while no
# state line arrives, which "FWSS proxy watch is not reporting" raises.
locals {
  fwss_watch_matcher = "aws_log_group=~\"/aws/lambda/fc-(${local.stages})-fwss-watch\""
  fwss_state_line    = "{${local.fwss_watch_matcher}} | json msg=\"msg\", proxy=\"proxy\", value=\"%s\" | msg = \"fwss proxy state\" | value != \"\""

  fwss_labels = {
    team_name = "forge"
    component = "central"
    stage     = "{{ $labels.environment }}"
    severity  = "warning"
  }

  fwss_changes = {
    owner          = { name = "FWSS proxy owner changed", what = "owner" }
    version        = { name = "FWSS proxy VERSION changed", what = "VERSION()" }
    implementation = { name = "FWSS proxy implementation changed", what = "ERC-1967 implementation" }
  }

  fwss_rules = concat(
    [{
      name          = "FWSS proxy has a pending migration plan"
      window        = 900
      no_data_state = "OK"
      annotations = {
        summary     = "FWSS proxy {{ $labels.proxy }} on {{ $labels.environment }} has a migration to {{ $labels.value }} announced"
        description = "The owner of FWSS proxy {{ $labels.proxy }} announced a migration to {{ $labels.value }}, which may run from epoch {{ printf \"%.0f\" $values.A.Value }}. Check that it is a planned upgrade in docs/fwss-upgrade.md. If nobody planned it, treat the owner key as compromised: the owner can replace the plan with another announcement."
        runbook_url = "${local.central_runbook}#fwss-proxy-has-a-pending-migration-plan"
      }
      # The plan's target is a label, and afterEpoch is the value. A cleared
      # plan logs the zero address, which the filter drops.
      expr = <<-LOGQL
        max by (environment, proxy, value) (
          max_over_time(
            {${local.fwss_watch_matcher}}
              | json msg="msg", proxy="proxy", value="pending_target", after="pending_after_epoch"
              | msg = "fwss proxy state"
              | value != "" and value != "0x0000000000000000000000000000000000000000"
              | unwrap after
              | __error__ = ""
            [15m]
          )
        )
      LOGQL
    }],
    [for field, change in local.fwss_changes : {
      name          = change.name
      window        = 86400
      no_data_state = "OK"
      annotations = {
        summary     = "The ${change.what} of FWSS proxy {{ $labels.proxy }} on {{ $labels.environment }} changed in the last day"
        description = "The proxy's ${change.what} changed in the last day. Check that it is a planned upgrade in docs/fwss-upgrade.md. If nobody planned it, treat the owner key as compromised. The runbook has the query that shows each value and when it was seen."
        runbook_url = "${local.central_runbook}#${replace(lower(change.name), " ", "-")}"
      }
      expr = <<-LOGQL
        count by (environment, proxy) (
          count by (environment, proxy, value) (
            count_over_time(${format(local.fwss_state_line, field)} [1d])
          )
        ) > 1
      LOGQL
    }],
    [{
      # A stage seen in the last day but silent for 20 minutes, four missed
      # runs. With no state line from any stage in a day, the rule reads no data
      # and alerts on that, which covers a stage whose function never ran.
      name          = "FWSS proxy watch is not reporting"
      window        = 86400
      no_data_state = "Alerting"
      annotations = {
        summary     = "The FWSS proxy watch on {{ $labels.environment }} has logged no state for 20 minutes"
        description = "fc-{{ $labels.environment }}-fwss-watch has logged no FWSS proxy state for 20 minutes, so the other FWSS proxy rules cannot fire for this stage. With no stage label, no stage has logged one in a day. The function's log says why: usually the chain RPC, or an image published before the watch existed."
        runbook_url = "${local.central_runbook}#fwss-proxy-watch-is-not-reporting"
      }
      expr = <<-LOGQL
        sum by (environment) (
          count_over_time({${local.fwss_watch_matcher}} |= `"msg":"fwss proxy state"` [1d])
        )
          unless
        sum by (environment) (
          count_over_time({${local.fwss_watch_matcher}} |= `"msg":"fwss proxy state"` [20m])
        )
      LOGQL
    }],
  )
}

# Five minutes, the watch's schedule.
resource "grafana_rule_group" "fwss" {
  name             = "Forge FWSS proxy"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.fwss_rules

    content {
      name           = rule.value.name
      condition      = "B"
      for            = "0s"
      no_data_state  = rule.value.no_data_state
      exec_err_state = "Error"

      annotations = rule.value.annotations
      labels      = local.fwss_labels

      notification_settings {
        policy = local.forge_policy
      }

      data {
        ref_id         = "A"
        datasource_uid = var.loki_datasource_uid

        relative_time_range {
          from = rule.value.window
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          editorMode    = "code"
          queryType     = "instant"
          intervalMs    = 1000
          maxDataPoints = 43200
          expr          = rule.value.expr
        })
      }

      data {
        ref_id         = "B"
        query_type     = "expression"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId         = "B"
          type          = "threshold"
          expression    = "A"
          datasource    = { type = "__expr__", uid = "__expr__" }
          intervalMs    = 1000
          maxDataPoints = 43200
          conditions = [{
            type      = "query"
            operator  = { type = "and" }
            query     = { params = ["B"] }
            reducer   = { type = "last", params = [] }
            evaluator = { type = "gt", params = [0] }
          }]
        })
      }
    }
  }
}
