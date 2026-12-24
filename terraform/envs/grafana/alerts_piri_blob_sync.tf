# The standby's copy of a node's Piri blobs. On a node with two machines whose
# Piris keep blobs on local disk, the machine without the active role pulls the
# blob files from the active one every few seconds (infra-nodes `appliancectl
# blob-sync pull`), so that a failover finds them on the standby.
#
# The job reports each pass through the host exporter's textfile collector,
# with the filone_machine label:
#
#   piri_blob_sync_last_pass_timestamp_seconds       when the last pass ended,
#                                                    successful or not
#   piri_blob_sync_complete_until_timestamp_seconds  what time the copy is
#                                                    complete up to; absent
#                                                    until a pass has succeeded
#
# The machine with the role removes its report, and a node with one machine or
# with its blobs in object storage never has one, so the rule sets
# no_data_state = OK. A timer that stops is caught, because the textfile
# collector keeps re-exporting the last file and the timestamp in it ages. A
# standby whose job has never run sends no report and is not caught.
#
# Its own group and file, so adding this rule moves no rule in another group.
resource "grafana_rule_group" "appliance_piri_blob_sync" {
  name             = "Forge Piri blob sync"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  # A warning: the active machine keeps serving, and only a failover while the
  # copy is behind would miss blobs.
  rule {
    name      = "The standby's copy of the Piri blobs is behind"
    condition = "B"
    # Ten minutes behind for five, so that it fires at fifteen.
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "The Piri blobs on {{ $labels.appliance }} standby machine {{ $labels.filone_machine }} {{ if gt $values.A.Value 1e9 }}have never been copied in full{{ else }}are {{ humanizeDuration $values.A.Value }} behind the active machine{{ end }}"
      description = "The standby pulls the Piri blob files from the active machine every few seconds, but its last complete copy is over 15 minutes old, or it has never completed one. A failover now could leave Piri without the blobs written since. The first copy of a large node takes hours and fires this rule until it completes. Otherwise the timer has stopped or every pass fails: `piri_blob_sync_last_pass_exit_code` has rsync's exit code for the last pass, and the runbook says how to check the job."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/runbook/sync-piri-blobs.md"
    }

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

      # The value is the copy's age in seconds or, for a machine that has never
      # completed a pass, the Unix time of its last one. The summary tells the
      # two apart by size.
      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}/{{filone_machine}}"
        expr         = <<-PROMQL
          time() - max by (appliance, region, node, filone_machine) (
            piri_blob_sync_complete_until_timestamp_seconds{${local.appliance_matcher}}
          ) > 600
          or
          (
            max by (appliance, region, node, filone_machine) (
              piri_blob_sync_last_pass_timestamp_seconds{${local.appliance_matcher}}
            )
            unless on (appliance, region, node, filone_machine)
            piri_blob_sync_complete_until_timestamp_seconds{${local.appliance_matcher}}
          )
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
