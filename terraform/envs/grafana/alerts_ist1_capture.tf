# The IST-1 migration: the capture boxes that read the legacy store and upload
# packs through prod/us-east-2. A box that stops uploading breaks nothing
# customers use, so no other rule notices, and the migration stays stopped until
# someone looks.
#
# The boxes ship no telemetry of their own. Each sends its stage timings with its
# imports, and the import service exports them with the box's certificate name as
# `client` (infra-nodes docs/observability.md, "The import service"). The rule
# counts packs imported, the last stage, so it covers a fault anywhere before it:
# a box that is down, runners stopped by their own safety check, or an appliance
# or store that refuses uploads.
#
# Its own group and file: when the migration ends, delete the file, and
# no rule in another group moves.
locals {
  ist1_capture_clients = ["capture-2", "capture-3"]

  # A zero for each box, so one whose series are gone, as after an import service
  # restart while the box is stopped, counts as uploading nothing rather than
  # dropping out of the result.
  ist1_capture_zeros = join(" or ", [
    for client in local.ist1_capture_clients :
    "label_replace(vector(0), \"client\", \"${client}\", \"\", \"\")"
  ])
}

resource "grafana_rule_group" "ist1_capture" {
  name             = "Forge IST-1 capture"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  rule {
    name      = "IST-1 capture box has stopped uploading"
    condition = "B"
    # On top of the 20 minutes the query covers, so it fires about 25 minutes
    # after the last pack.
    for = "5m"
    # The zeros mean a working query always returns a series for each box.
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.client }} has uploaded nothing for 20 minutes"
      description = "The import service has imported no pack from {{ $labels.client }} for 20 minutes, so its part of the IST-1 migration has stopped. If both boxes fire, look first at what they share: the appliance, the store behind it, and the boxes' safety check, which stops the runners on both. Silence this rule for a planned stop."
      runbook_url = "${local.central_runbook}#ist-1-capture-box-has-stopped-uploading"
    }

    # A warning: nothing is lost while the boxes are stopped, only time.
    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = "prod"
      severity  = "warning"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.prometheus_datasource_uid

      relative_time_range {
        from = 1200
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{client}}"
        expr         = <<-PROMQL
          sum by (client) (
            increase(ist1_stage_packs_total{job="forge/import-service", stage="import", client=~"${join("|", local.ist1_capture_clients)}"}[20m])
            or ${local.ist1_capture_zeros}
          ) < bool 1
        PROMQL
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
