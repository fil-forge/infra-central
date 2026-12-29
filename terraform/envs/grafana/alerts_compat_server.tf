# The compatibility server, which runs on an appliance as its own Compose
# project (infra-nodes docs/observability.md, "The compatibility server"). Its
# containers are under "Appliance container is not running" and the capacity
# rules like any other, and its data volume under "Appliance free disk space
# below 40%". These rules cover what those cannot see:
#
#   - its data volume, the ZFS dataset at /mnt/data/fil-one/compat, filling
#     within hours. Each shard's scratch root, repository and commit queue is
#     on it, and an upload exists only there until it commits, so it fills
#     when commits stop draining it (Ingot or central unreachable, or
#     node_monitor stuck) while clients keep uploading.
#   - a shard process that keeps restarting. The server runs every shard's
#     processes under s6 inside one container, and s6 restarts a process about
#     a second after it exits, so the container's own series never change.
#     Alloy's process exporter groups the processes by shard and process name
#     (namedprocess_namegroup_*, with shard and process labels), and a
#     restart moves the group's oldest start time.
#   - those process series going missing while the server is deployed, which
#     would leave the restart rule blind.
#
# Every rule returns no series while all is well, so each sets
# no_data_state = OK. Absent host data is "Appliance metrics scrape is
# failing"'s to raise.
locals {
  compat_server_mountpoint = "/mnt/data/fil-one/compat"
  compat_server_volume     = "${local.appliance_matcher}, mountpoint=\"${local.compat_server_mountpoint}\""
  compat_server_processes  = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-compat-server\""
  # Each rule links to its own entry in infra-nodes' runbook, named after it.
  compat_server_runbook = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md"

  compat_server_labels = {
    team_name = "forge"
    component = "appliance"
    stage     = local.appliance_stage_label
  }

  compat_server_rules = [
    {
      # The regression over the last hour, so a climb that started half an
      # hour ago already sets the slope; a longer window would average it with
      # the flat hours before an outage and see it late. Six hours ahead is
      # time to bring Ingot or central back, or to drain the server, before
      # uploads fail. Slower growth is the 40% rule's to catch in working
      # hours. Under 75% free only: the shards' rotated logs reach about
      # 22 GiB, and commit churn on a nearly empty volume makes short climbs
      # that extrapolate to nothing. Critical, so it pages: a full volume fails
      # uploads at any hour. In GiB, so the value in a notification reads as
      # the shortfall.
      name      = "Compatibility server data volume will fill within 6 hours"
      runbook   = "compatibility-server-data-volume-will-fill-within-6-hours"
      for       = "15m"
      operator  = "lt"
      threshold = 0
      severity  = "critical"
      annotations = {
        summary     = "The compatibility server's data volume on {{ $labels.appliance }} machine {{ $labels.filone_machine }} will fill within six hours"
        description = "At the last hour's rate, ${local.compat_server_mountpoint} on {{ $labels.node }} runs out of space within six hours, and the server's uploads fail when it does. It fills when commits stop draining the shards' scratch: check that Ingot and central are reachable and that node_monitor is running commits (the reconcile journal and the server's logs, `{service_name=~\"appliance-.*-compat-server\"} |= \"node_monitor\"` in Loki). `zfs list -o name,used,avail,quota data/fil-one/compat` on the host shows where it stands."
      }
      expr = <<-PROMQL
        min by (appliance, region, node, filone_machine) (
          predict_linear(node_filesystem_avail_bytes{${local.compat_server_volume}}[1h], 6 * 3600)
          and on (appliance, filone_machine, mountpoint)
          (
            node_filesystem_avail_bytes{${local.compat_server_volume}}
            / node_filesystem_size_bytes{${local.compat_server_volume}}
            < 0.75
          )
        ) / 1024 ^ 3
      PROMQL
    },
    {
      # A restart moves the group's oldest start time to the new process's.
      # While a group is empty, between a drain or stop and the recreate, the
      # exporter reports a large negative placeholder instead, and the rule
      # drops those samples, so a deploy counts once and two deploys in an hour
      # twice. A process in a crash loop moves it on nearly every one-minute
      # sample. More than three in an hour is a loop. A single crash that s6
      # recovers stays quiet: its clients reconnect, and the query in the
      # description shows it. A warning: one shard's accounts cannot back up
      # while it loops, and the uploads it leaves in its scratch reach the
      # volume rule above if they matter before morning.
      name      = "Compatibility server shard process keeps restarting"
      runbook   = "compatibility-server-shard-process-keeps-restarting"
      for       = "5m"
      operator  = "gt"
      threshold = 3
      severity  = "warning"
      annotations = {
        summary     = "{{ with $labels.shard }}{{ . }} {{ end }}{{ $labels.process }} on {{ $labels.appliance }} machine {{ $labels.filone_machine }} has restarted more than three times in an hour"
        description = "s6 keeps restarting this process inside the compatibility server's container, which stays up. The process's own lines say why it exits: `{service_name=~\"appliance-.*-compat-server\"} |= \"{{ with $labels.shard }}{{ . }} {{ end }}{{ $labels.process }}: \"` in Loki. An exit with no error line before it is often the kernel's OOM killer, which picks shard processes first when the container reaches its memory limit. Restarts per process: `changes((namedprocess_namegroup_oldest_start_time_seconds{service_name=~\".*-compat-server\"} > 0)[1h:1m])`."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine, shard, process) (
          changes((namedprocess_namegroup_oldest_start_time_seconds{${local.compat_server_processes}} > 0)[1h:1m])
        )
      PROMQL
    },
    {
      # Keyed on the compat deploy stamp, which a successful deploy writes and
      # switching the project off removes, so it needs no list of machines and
      # cannot fire before the server is deployed. The stamp is the host
      # exporter's, so a machine that sends neither is "Appliance has stopped
      # reporting"'s.
      name      = "Compatibility server process metrics are missing"
      runbook   = "compatibility-server-process-metrics-are-missing"
      for       = "15m"
      operator  = "gt"
      threshold = 0
      severity  = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} runs the compatibility server but sends none of its process metrics"
        description = "The compat project's deploy stamp is present and no namedprocess_namegroup_* series is, so nothing sees a shard process restarting. Either Alloy's process exporter is failing (`docker logs filone-platform-alloy-1` on the host, and the `prometheus.exporter.process \"compat_server\"` block in infra-nodes' prod config.alloy), or the server's command lines no longer carry the `-X shard=so-shard-NN` tag the exporter matches."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          present_over_time(deploy_last_success_timestamp{project="compat", ${local.appliance_matcher}}[15m])
          unless on (appliance, filone_machine)
          present_over_time(namedprocess_namegroup_num_procs{${local.compat_server_processes}}[15m])
        )
      PROMQL
    },
  ]
}

# Its own group and file, so adding these rules moves no rule in another
# group: the provider keeps a rule's uid by its position in its group's list.
resource "grafana_rule_group" "compat_server" {
  name             = "Forge compatibility server"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.compat_server_rules

    content {
      name           = rule.value.name
      condition      = "B"
      for            = rule.value.for
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = merge(rule.value.annotations, {
        runbook_url = "${local.compat_server_runbook}#${rule.value.runbook}"
      })

      labels = merge(local.compat_server_labels, {
        severity = rule.value.severity
      })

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
          refId   = "A"
          instant = true
          range   = false
          expr    = rule.value.expr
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
            evaluator = { type = rule.value.operator, params = [rule.value.threshold] }
          }]
        })
      }
    }
  }
}
