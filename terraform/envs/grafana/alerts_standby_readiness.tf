# Whether a node's standby could take over. On a node with two machines, the
# one without the active role checks every five minutes that it is ready to
# take the role (infra-nodes `appliancectl standby check`), and reports through
# its host exporter's textfile collector, with the filone_machine label:
#
#   filone_standby_ready            1 while every check passes
#   filone_standby_check_ok{check}  1 or 0 for each check: Postgres streams and
#                                   is the primary's synchronous standby,
#                                   OpenBao is unsealed, the tokens, images
#                                   and certificates are in place, storage is
#                                   healthy, the machines run the same commit,
#                                   the chain RPC and the registrar answer,
#                                   and the copy of the Piri blobs is complete
#
# The machine with the role removes its report, and so does a machine whose
# node.conf leaves the role switch off, so each rule sets no_data_state = OK.
# A check that stops running is caught by the report's age, and a machine
# without the role that never reported by its filone_active_role stamp.
#
# "Postgres primary commits without its standby" is the primary's view of a
# standby that stopped streaming, and fires first. The rule here is the
# standby's own view, which is still reported when the primary's machine is
# gone.
#
# Each comparison uses `bool`, so a series scores 1 where the rule's condition
# holds and 0 where it does not, and the threshold stage is `gt 0`.
#
# Its own group and file, so adding these rules moves no rule in another group.
resource "grafana_rule_group" "appliance_standby_readiness" {
  name             = "Forge standby readiness"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = local.standby_readiness_rules
    content {
      name           = rule.value.name
      condition      = "B"
      for            = rule.value.for
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = merge(rule.value.annotations, {
        runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/runbook/decide-failover.md"
      })

      # Warnings: the active machine keeps serving, and only a failover while
      # the standby is not ready would cost more than the failover itself.
      labels = {
        team_name = "forge"
        component = "appliance"
        stage     = local.appliance_stage_label
        severity  = "warning"
      }

      notification_settings {
        policy = local.forge_policy
      }

      data {
        ref_id         = "A"
        datasource_uid = var.prometheus_datasource_uid

        relative_time_range {
          from = 600
          to   = 0
        }

        model = jsonencode(merge(local.query_defaults, {
          refId        = "A"
          instant      = true
          range        = false
          legendFormat = "{{appliance}}/{{filone_machine}}"
          expr         = rule.value.expr
        }))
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

locals {
  # Three runs of the check, which rewrites its report every five minutes.
  standby_readiness_report_age_seconds = 900

  standby_readiness_rules = [
    {
      # The check samples every five minutes, so this fires 10 to 16 minutes
      # after the stream stops.
      name = "Postgres standby is not streaming from its primary"
      for  = "10m"
      annotations = {
        summary     = "Postgres on {{ $labels.appliance }} standby machine {{ $labels.filone_machine }} is not streaming from its primary"
        description = "The standby's own Postgres says it has no running WAL receiver, or is not a standby at all. Writes the primary commits now are on one machine only, and a failover would lose them. `appliancectl standby status` on the machine says what it sees, and infra-nodes docs/runbook/seed-postgres-standby.md says how to bring the standby back."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          filone_standby_check_ok{check="postgres_streaming", ${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # One alert for each check that fails, so the alert names it.
      name = "Standby cannot take over"
      for  = "1h"
      annotations = {
        summary     = "{{ $labels.appliance }} standby machine {{ $labels.filone_machine }} cannot take over: its {{ $labels.check }} check has failed for an hour"
        description = "The standby checks every five minutes that it could take the node's active role, and this check has failed for an hour. A failover now would fail or lose data. `appliancectl standby status` on the machine prints every check with what it found."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine, check) (
          filone_standby_check_ok{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # The second clause is a machine at role 0, on a node where more than one
      # machine reports a role, that sends no readiness report. A node's only
      # machine is no standby, whatever its role.
      name = "Standby readiness report is missing or stale"
      for  = "15m"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} is not reporting whether it could take over"
        description = "This machine does not hold the node's active role, and its readiness report is missing or has not been rewritten for 15 minutes, so the other rules in this group cannot watch it. Check `systemctl list-timers filone-standby-check.timer` and the journal of filone-standby-check.service on the machine."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          time() - node_textfile_mtime_seconds{file=~".*/standby_readiness[.]prom", ${local.appliance_matcher}} > bool ${local.standby_readiness_report_age_seconds}
        )
        or
        (
          max by (appliance, region, node, filone_machine) (
            filone_active_role{${local.appliance_matcher}} == bool 0
          )
          and on (node)
          (count by (node) (filone_active_role{${local.appliance_matcher}}) > 1)
          unless on (appliance, filone_machine)
          filone_standby_ready{${local.appliance_matcher}}
        )
      PROMQL
    },
  ]
}
