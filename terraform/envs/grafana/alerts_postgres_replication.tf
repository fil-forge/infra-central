# Postgres replication between the machines of one node: the active machine's
# Postgres is the primary, and the standby's streams from it. While the standby
# keeps up the primary is synchronous, so a commit returns only once the
# standby has it; while the standby is away the primary falls back to
# asynchronous replication and commits alone (infra-nodes
# docs/decisions/2026-12-machines-of-a-node.md, "Postgres on the peer link").
#
# Each machine runs infra-nodes scripts/host/postgres-sync.sh every five seconds
# and reports through its host exporter's textfile collector, every series
# with the filone_machine label:
#
#   postgres_replication_primary               1 on the primary, 0 on a standby
#   postgres_replication_synchronous           1 while the primary waits for
#                                              its standby, 0 while it commits
#                                              alone
#   postgres_replication_standby_lag_bytes     how far the standby's disk is
#                                              behind, while it is connected
#   postgres_replication_slot_retained_bytes   the WAL the standby's slot holds
#                                              back on the primary
#   postgres_replication_slot_limit_bytes      max_slot_wal_keep_size, past
#                                              which the slot is lost
#
# A standby reports the first alone, and a node with one machine reports none,
# so each rule returns no series while all is well or nothing replicates, and
# every rule sets no_data_state = OK. The textfile collector keeps re-exporting
# a file whose writer has stopped, so the last rule reads the file's age.
#
# Each comparison uses `bool`, so a series that fails it scores 0 and one that
# passes scores 1, and the threshold stage is `gt 0`, as in
# alerts_openbao_peer.tf.
#
# Its own group and file, so adding these rules moves no rule in another
# group: the provider keeps a rule's uid by its position in its group's list.
# Evaluated every minute, since the first rule is how an operator learns that
# the standby no longer holds every acknowledged write.
resource "grafana_rule_group" "appliance_postgres_replication" {
  name             = "Forge Postgres replication"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = local.postgres_replication_rules
    content {
      name           = rule.value.name
      condition      = "B"
      for            = rule.value.for
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = merge(rule.value.annotations, {
        runbook_url = local.appliance_runbook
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
  # A standby this far behind while it streams is catching up after an outage,
  # or cannot keep up with the primary's writes.
  postgres_replication_lag_bytes = 1024 * 1024 * 1024

  # The share of max_slot_wal_keep_size at which the slot is close to lost.
  postgres_replication_slot_share = 0.8

  # The watcher rewrites its file every five seconds. Five minutes without a
  # rewrite is sixty missed runs.
  postgres_replication_report_age_seconds = 300

  postgres_replication_rules = [
    {
      # A warning: the node keeps serving, and the primary returns to
      # synchronous replication by itself. What changes is what a failover
      # would cost, which the operator has to know before promoting. No `for`:
      # the watcher has already waited out its own thirty seconds, and the
      # alert resolving is the notice that the standby is back.
      name     = "Postgres primary commits without its standby"
      for      = "0s"
      severity = "warning"
      annotations = {
        summary     = "The Postgres primary on {{ $labels.appliance }} machine {{ $labels.filone_machine }} has fallen back to asynchronous replication"
        description = "The standby was silent for thirty seconds, so the primary stopped waiting for it and commits alone. Writes made now are on this machine only: if it is lost, promoting the standby loses them unless the WAL archive is replayed first. Find why the standby is away (its Postgres container, the link between the machines). The primary returns to synchronous replication by itself once the standby has been healthy for thirty seconds, and this alert resolves. See \"When the primary commits alone\" in infra-nodes docs/runbook/seed-postgres-standby.md."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          postgres_replication_synchronous{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # A warning: a standby that streams this far behind for ten minutes is
      # not keeping up, and the primary stays asynchronous until it does.
      name     = "Postgres standby is far behind its primary"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "The Postgres standby of {{ $labels.appliance }} is more than 1 GiB behind the primary on machine {{ $labels.filone_machine }}"
        description = "The standby is connected and more than 1 GiB of WAL behind for ten minutes. It is catching up after an outage, or it cannot keep up with the primary's writes: check its disk and CPU, and the link between the machines. The primary stays in asynchronous replication until the standby has caught up."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          postgres_replication_standby_lag_bytes{${local.appliance_matcher}} > bool ${local.postgres_replication_lag_bytes}
        )
      PROMQL
    },
    {
      # A warning: at the limit the slot is lost and the standby has to be
      # seeded again, which takes an operator; before it, the standby catches
      # up by itself once it is back.
      name     = "Postgres replication slot is close to its limit"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "The standby's replication slot on {{ $labels.appliance }} machine {{ $labels.filone_machine }} retains over 80% of its limit"
        description = "The primary keeps the WAL its standby has not received, up to max_slot_wal_keep_size. The standby has been away or behind long enough to use over 80% of that. Past the limit the slot is lost and the standby cannot catch up by streaming: it is seeded again, as \"A standby that fell too far behind\" in infra-nodes docs/runbook/seed-postgres-standby.md describes. Bring the standby back before then."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          postgres_replication_slot_retained_bytes{${local.appliance_matcher}}
          / on (appliance, region, node, filone_machine)
          postgres_replication_slot_limit_bytes{${local.appliance_matcher}}
          > bool ${local.postgres_replication_slot_share}
        )
      PROMQL
    },
    {
      # A warning: replication itself may be fine, but nothing switches the
      # primary to asynchronous replication on this machine while the watcher
      # is not running, so a lost standby would stop every write. It also
      # fires while Postgres is stopped or does not answer, when the watcher
      # leaves its file alone.
      name     = "Postgres replication report is stale"
      for      = "5m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} has not reported its Postgres replication for over five minutes"
        description = "The replication watcher rewrites its report every five seconds, and this machine's is over five minutes old. Either its timer is not running (`systemctl list-timers filone-postgres-sync.timer` and the service's journal on the machine), or Postgres is stopped or not answering. While the watcher does not run on the primary, a standby that goes away stops every write on the node."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          time() - node_textfile_mtime_seconds{file=~".*/postgres_replication\\.prom", ${local.appliance_matcher}}
          > bool ${local.postgres_replication_report_age_seconds}
        )
      PROMQL
    },
  ]
}
