# What a failed deploy and the OpenBao peer firewall tell on-call, from two
# textfile-collector reports (infra-nodes docs/observability.md, "A failed pass"
# and "The OpenBao peer firewall"):
#
#   deploy_pass_failed{phase}                      1 for each phase in which the
#                                                  node's latest reconcile pass
#                                                  failed; there while it has
#                                                  and gone once a pass succeeds
#   openbao_firewall_ok{check}                     1 while the OpenBao peer
#                                                  firewall table matches git on
#                                                  that check, else 0
#   openbao_firewall_checked_timestamp_seconds     Unix time of that report
#
# "Appliance has stopped reconciling" stays the backstop: it fires on any pass
# that stops finishing, including one that cannot report, and a node that never
# reconciles. "Appliance deploy pass failed" fires sooner for a pass that fails
# and names the phase, so on-call reads the cause and not just the symptom.
#
# The firewall reports only on a machine on the OpenBao peer link, which is
# what the peer group's "report is missing" rule also assumes of every machine
# of an appliance with more than one. A machine off the link writes nothing and
# is covered by neither rule. Each rule returns no series while all is well, so
# every rule sets no_data_state = OK, and each comparison uses `bool` or a
# filter as the peer group's rules do, for the threshold stage's `gt 0`.
#
# The metrics come from infra-nodes, so a change there has to reach the nodes, and
# the firewall report timer be enabled on each machine of the peer link, before
# this applies; otherwise "OpenBao firewall report is missing or stale" fires
# for every one of them.
#
# Its own group and file, so adding these rules moves no rule in another
# group: the provider keeps a rule's uid by its position in its group's list.
resource "grafana_rule_group" "appliance_deploys" {
  name             = "Forge appliance deploys"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.appliance_deploy_rules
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
  # The timer runs every five minutes, so this is four runs missed in a row.
  openbao_firewall_report_max_age_seconds = 20 * 60

  # One clause per machine on the peer link, returning a series while the
  # machine sends its reconcile stamp and no firewall report, as the peer
  # group's does for its three gauges.
  openbao_firewall_missing_clauses = [
    for machine in local.openbao_peer_machines :
    <<-PROMQL
      label_replace(
        absent_over_time(openbao_firewall_ok{appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m])
        and on (appliance, filone_machine)
        present_over_time(deploy_last_success_timestamp{project="reconcile", appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m]),
        "region", "${trimprefix(split("/", machine)[0], "${split("-", machine)[0]}-")}", "", ""
      )
    PROMQL
  ]

  # A report whose timer has stopped keeps being exported, so its time is the
  # signal there; the clauses above are for one that never started.
  openbao_firewall_stale_clause = <<-PROMQL
    time() - max by (appliance, region, node, filone_machine) (
      openbao_firewall_checked_timestamp_seconds{${local.appliance_matcher}}
    ) > ${local.openbao_firewall_report_max_age_seconds}
  PROMQL

  appliance_deploy_rules = [
    {
      # A warning, like the stale stamp: the node keeps serving what it already
      # runs, and what it misses is the deploy. Ten minutes is two passes, so a
      # pass that failed once and then succeeded is not paged; the next pass
      # retries whatever failed, and a failure that persists is a real one.
      name     = "Appliance deploy pass failed"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.region }} ({{ $labels.node }}) machine {{ $labels.filone_machine }}: the reconcile pass failed in {{ $labels.phase }}"
        description = "The latest reconcile pass failed in the {{ $labels.phase }} phase, and the failure has lasted at least two passes. The node keeps what it already runs; this deploy is not reaching it. Read why in Loki: {node=\"{{ $labels.node }}\", unit=\"filone-reconcile.service\"} |= \"the reconcile pass failed in\" shows the pass, and the lines before it say what failed. The phases are listed in infra-nodes docs/observability.md, \"A failed pass\"."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine, phase) (
          deploy_pass_failed{${local.appliance_matcher}} == bool 1
        )
      PROMQL
    },
    {
      # A warning. The table fails open, but reconcile loads it again every five
      # minutes, so ten minutes of disagreement means loading it keeps failing,
      # and "Appliance deploy pass failed" fires for the peer-link phase too.
      # What is exposed is OpenBao's ports to addresses that are not the node's
      # machines; its own TLS and tokens still stand in front of the data.
      name     = "OpenBao peer firewall is not in the expected state"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }}: the OpenBao peer firewall fails the {{ $labels.check }} check"
        description = "The nftables table that limits OpenBao's published ports to the node's other machines differs from the one git calls for, on the {{ $labels.check }} check: table is not loaded, drop_rule has lost its rule, peers admits other addresses than the machines in git, ports guards other ports than the script would. With the table or its rule gone, the ports admit every address. Run scripts/host/openbao-firewall.sh status on the machine to see what is loaded, and the script as root to load it again; if that fails, its output says why."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine, check) (
          openbao_firewall_ok{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # A warning: nothing watches the firewall on this machine until the report
      # is back, and a run that cannot make its checks leaves its last file.
      name     = "OpenBao firewall report is missing or stale"
      for      = "15m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} is not reporting the state of its OpenBao peer firewall"
        description = "This machine is on the OpenBao peer link but has no fresh firewall report, so \"OpenBao peer firewall is not in the expected state\" cannot watch it. Either the report timer was never enabled (see infra-nodes docs/runbook/add-machine-to-node.md), or it stopped, or its run fails: check `systemctl list-timers` and the journal of filone-openbao-firewall-report.service on the machine."
      }
      expr = join("\nor\n", concat(local.openbao_firewall_missing_clauses, [local.openbao_firewall_stale_clause]))
    },
  ]
}
