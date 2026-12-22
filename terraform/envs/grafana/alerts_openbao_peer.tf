# The link between the OpenBao instances of one node's machines: the active
# machine's OpenBao is the Raft leader and only voter, and the standby's joins
# it as a non-voter over TLS, each side pinning the other's self-signed
# certificate (docs/decisions/2026-12-machines-per-node.md).
#
# Each machine reports three gauges through its host exporter's textfile
# collector (infra-nodes scripts/host/report-openbao-peer.sh), every one with
# the filone_machine label:
#
#   openbao_peer_tls_not_after_timestamp_seconds  the peer TLS certificate's
#                                                 expiry
#   openbao_peer_pin_match{peer}                  1 while the peer serves the
#                                                 pinned certificate, else 0
#   openbao_raft_voters                           the voters in the node's Raft
#                                                 configuration, as this
#                                                 machine sees it; normally 1
#
# A node with one machine has no peer and reports none of them. Every machine
# of a node with two or more is expected to report all three, and "OpenBao
# peer report is missing" fires for one that reports its reconcile stamp but
# not all three gauges. A machine that reports nothing at all is "Appliance
# has stopped reporting"'s to page, so a dead machine pages once. Each rule
# returns no series while all is well, so every rule sets no_data_state = OK.
# A reporter whose timer stops is not caught: the textfile collector keeps
# re-exporting the last file, so the gauges stay present with stale values.
#
# Each comparison uses `bool`, so a series that fails it scores 0 and one that
# passes scores 1, and the threshold stage is `gt 0`. A filter comparison would
# keep the series at its own value, and a value of 0 (no voters, a pin that does
# not match) would never cross `gt 0`.
#
# Its own group and file, so adding these rules moves no rule in another
# group: the provider keeps a rule's uid by its position in its group's list.
resource "grafana_rule_group" "appliance_openbao_peer" {
  name             = "Forge OpenBao peers"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.openbao_peer_rules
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
  # Thirty days, the lead time a certificate rotation needs: a new certificate
  # on each machine, both pins committed, and a reconcile on each.
  openbao_peer_cert_lead_seconds = 30 * 24 * 3600

  # The live machines of appliances with more than one, each of which runs
  # the peer reporter.
  openbao_peer_machines = [
    for machine in var.live_machines : machine
    if length([for other in var.live_machines : other if split("/", other)[0] == split("/", machine)[0]]) > 1
  ]

  # One clause per such machine, returning a series while the machine sends
  # its reconcile stamp but is missing any of the three gauges. The `or` of the
  # three absent_over_time terms is one series, since each carries only the
  # appliance and filone_machine of its equality matchers; the `and on` keeps it
  # only while the machine is otherwise reporting.
  openbao_peer_missing_expr = join("\nor\n", [
    for machine in local.openbao_peer_machines :
    <<-PROMQL
      label_replace(
        (
          absent_over_time(openbao_peer_tls_not_after_timestamp_seconds{appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m])
          or absent_over_time(openbao_peer_pin_match{appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m])
          or absent_over_time(openbao_raft_voters{appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m])
        )
        and on (appliance, filone_machine)
        present_over_time(deploy_last_success_timestamp{project="reconcile", appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m]),
        "region", "${trimprefix(split("/", machine)[0], "${split("-", machine)[0]}-")}", "", ""
      )
    PROMQL
  ])

  openbao_peer_rules = concat(local.openbao_peer_value_rules, length(local.openbao_peer_machines) > 0 ? [
    {
      # A warning: the link itself may be fine, but nothing watches it on this
      # machine until the report is back.
      name     = "OpenBao peer report is missing"
      for      = "15m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} is not reporting its OpenBao peer link"
        description = "This machine sends its reconcile stamp but not all three OpenBao peer gauges (certificate expiry, pin match, Raft voters), so the other rules in this group cannot watch its link. Check `systemctl list-timers` for the peer report timer and its service's journal on the machine."
      }
      expr = local.openbao_peer_missing_expr
    },
  ] : [])

  openbao_peer_value_rules = [
    {
      # A warning: the link keeps working until the certificate expires, and
      # thirty days is time to rotate it in working hours. It stays firing
      # after expiry.
      name     = "OpenBao peer certificate expires within 30 days"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "The OpenBao peer certificate of {{ $labels.appliance }} machine {{ $labels.filone_machine }} expires within 30 days"
        description = "The OpenBao peer certificate this machine reports expires in under thirty days, or has expired. An expired certificate fails the pinned TLS link between the node's OpenBao instances. Rotate it with infra-nodes scripts/host/openbao-peer-cert.sh, committing the new pin for the peer before the old certificate goes."
      }
      expr = <<-PROMQL
        min by (appliance, region, node, filone_machine) (
          openbao_peer_tls_not_after_timestamp_seconds{${local.appliance_matcher}}
        ) - time() < bool ${local.openbao_peer_cert_lead_seconds}
      PROMQL
    },
    {
      # A warning: the leader keeps serving the node while the link to its peer
      # is broken.
      name     = "OpenBao peer does not serve the pinned certificate"
      for      = "15m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} does not see its pinned certificate on peer {{ $labels.peer }}"
        description = "The certificate this machine reads from its OpenBao peer differs from the pin committed in infra-nodes, so the pinned TLS link between them fails. Either the peer's certificate was rotated without its new pin reaching this machine (check that this machine's reconcile has run since the pin was committed), or something other than the peer is answering on its address."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine, peer) (
          openbao_peer_pin_match{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # Exactly one voter is the design: the active machine votes and the
      # standby replicates. Two voters means quorum needs both machines, so
      # losing either one stops OpenBao on both; none means no machine can
      # lead. Per machine, so a standby that has lost sight of the leader
      # fires on its own. Critical, because either case can stop the node's
      # secrets at any hour.
      name     = "OpenBao Raft does not have exactly one voter"
      for      = "10m"
      severity = "critical"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} sees an OpenBao Raft configuration without exactly one voter"
        description = "This machine's OpenBao reports a Raft voter count other than one. With two, losing either machine takes OpenBao down on both; with none, no machine can lead and OpenBao serves nothing. `bao operator raft list-peers` on the leader shows who votes; the standby should be a non-voter."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          openbao_raft_voters{${local.appliance_matcher}} != bool 1
        )
      PROMQL
    },
  ]
}
