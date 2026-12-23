# The token each machine's OpenBao unseals with. A machine unseals through the
# transit key at Central, which it reaches with its own seal token, and OpenBao
# renews that token itself only while it runs. A daily timer renews it from the
# host as well (infra-nodes scripts/host/renew-seal-token.sh), for the days the
# container is stopped. If central refuses that renewal, the machine keeps
# running on the token it has until something restarts OpenBao, and then cannot
# unseal ("OpenBao cannot unseal" is the alert for that moment, too late for
# anyone to fix it at leisure).
#
# The renewal reports each run through the host exporter's textfile collector,
# with the filone_machine label:
#
#   openbao_seal_token_renew_success                       1 while the last run
#                                                          renewed the token,
#                                                          else 0
#   openbao_seal_token_renew_last_success_timestamp_seconds  when a run last
#                                                          renewed it
#
# so a renewal that fails pages the day it fails, naming the machine. Both rules
# read one series per machine and return none while all is well, so each sets
# no_data_state = OK. Like the peer rules, neither catches a machine whose timer
# was never enabled: it sends no file, and nothing here lists the machines
# that should. The age rule catches a timer that stops later, because the
# textfile collector keeps re-exporting the last file.
#
# Each comparison uses `bool`, for the reason alerts_openbao_peer.tf gives.
#
# Its own group and file, so adding these rules moves no rule in another group.
resource "grafana_rule_group" "appliance_openbao_seal_token" {
  name             = "Forge OpenBao seal token"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.openbao_seal_token_rules
    content {
      name           = rule.value.name
      condition      = "B"
      for            = rule.value.for
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = merge(rule.value.annotations, {
        runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/runbook/recover-expired-unseal-token.md"
      })

      labels = {
        team_name = "forge"
        component = "appliance"
        stage     = local.appliance_stage_label
        severity  = rule.value.severity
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
  # Two missed daily runs, with the timer's random delay on top. A machine
  # whose renewals succeed is never this old, and one whose timer has stopped
  # is found within a day of that.
  openbao_seal_token_max_age_seconds = 2 * 24 * 3600

  openbao_seal_token_rules = [
    {
      # A warning: the machine keeps running on the token it has, so the time
      # to act is before its next restart, and the next run of the timer clears
      # it once central renews the token again. `systemctl start
      # filone-seal-token-renew.service` on the machine runs it now.
      name     = "OpenBao seal token is not renewing"
      for      = "5m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} could not renew its OpenBao seal token"
        description = "The last daily renewal of this machine's seal token failed. Central refused it (the token has expired or been revoked) or could not be reached. OpenBao keeps running, but if it restarts before a renewal works it cannot unseal. The reason is in the journal of `filone-seal-token-renew.service` on the machine; if the token is gone, follow the expired unseal token runbook to mint a new one before anything restarts OpenBao."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          openbao_seal_token_renew_success{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # A warning, for a timer that has stopped, which the rule above cannot see:
      # the last file stays and still says the last run worked.
      name     = "OpenBao seal token has not been renewed for two days"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} has not renewed its OpenBao seal token for two days"
        description = "No renewal of this machine's seal token has succeeded for two days, and the timer runs daily, so it has stopped running or has failed every time. `systemctl status filone-seal-token-renew.timer` on the machine says which; the timer is enabled by hand after provisioning. OpenBao renews the token itself while it runs, so the machine is fine until it restarts."
      }
      expr = <<-PROMQL
        time() - max by (appliance, region, node, filone_machine) (
          openbao_seal_token_renew_last_success_timestamp_seconds{${local.appliance_matcher}}
        ) > bool ${local.openbao_seal_token_max_age_seconds}
      PROMQL
    },
  ]
}
