# The TLS certificates the appliances' Caddy instances serve. Caddy obtains and
# renews each site's certificate over ACME itself, and keeps serving the old
# one when it cannot, so a failed renewal shows nowhere until the certificate
# expires. Each machine that runs Caddy reports what its Caddy serves for each
# of its sites through its host exporter's textfile collector (infra-nodes
# scripts/host/report-caddy-certs.sh), read on the machine so that a machine
# whose public ports are closed to all but its peer is covered too. Each series
# carries a host label and the filone_machine label:
#
#   caddy_site_tls_probe_success             1 while Caddy answers a handshake
#                                            for the host with a certificate
#                                            that names it, else 0
#   caddy_site_tls_not_before_timestamp_seconds  when that certificate became
#   caddy_site_tls_not_after_timestamp_seconds   valid, and when it expires
#
# Caddy starts renewing when a third of a certificate's lifetime is left (about
# 30 days of 90) and retries for up to 30 days after a failure
# (infra-nodes docs/observability.md, "Caddy's certificates", cites where each
# comes from). The expiry rules compare what is left with a fraction of the
# certificate's own lifetime and not with a day count, so they stay right when
# the CA's certificates get shorter.
#
# Each value rule returns no series while all is well, so every rule sets
# no_data_state = OK. A reporter that stops leaves its last series in place
# with stale values, and the stale and missing rules read the report file's
# modification time for that.
#
# Each comparison uses `bool`, so a series that fails it scores 0 and one that
# passes scores 1, and the threshold stage is `gt 0`. A filter comparison would
# keep the series at its own value, and a value of 0 (a failed probe) would
# never cross `gt 0`.
variable "caddy_cert_machines" {
  description = "The machines whose Caddy has a certificate report, as <stage>-<region>/<machine>, each of them also in live_machines. \"Caddy certificate report is missing\" fires for one that sends its reconcile stamp and no report, so a machine goes on this list in the commit after its Caddy is up and its report timer is enabled, and a machine with no Caddy stays off it. The other rules in the group read whatever machines do report."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for machine in var.caddy_cert_machines : contains(var.live_machines, machine)])
    error_message = "Each caddy_cert_machines entry must also be in live_machines."
  }
}

# Its own group and file, so adding these rules moves no rule in another
# group: the provider keeps a rule's uid by its position in its group's list.
resource "grafana_rule_group" "appliance_caddy_certs" {
  name             = "Forge Caddy certificates"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  dynamic "rule" {
    for_each = local.caddy_cert_rules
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
            evaluator = { type = "gt", params = [0] }
          }]
        })
      }
    }
  }
}

locals {
  # Labels that identify one site on one machine. The textfile series have the
  # machine's own labels and the host; the aggregation drops the rest, so two
  # series that differ only in a label left out here make one alert.
  caddy_cert_by = "appliance, region, node, filone_machine, host"

  # The fraction of a certificate's lifetime left below which each expiry rule
  # fires. Renewal starts at a third. A quarter is a twelfth of the lifetime
  # past that, which a healthy renewal, done within minutes of the start,
  # never reaches. The critical rule's 8% is about a week of a 90-day
  # certificate, the last working week for a fix.
  caddy_cert_warning_fraction  = 0.25
  caddy_cert_critical_fraction = 0.08

  # The report file's series, as the zfs rules select theirs: the file label
  # is the path the collector reads: /metrics/caddy_certs.prom inside a compose
  # Alloy container, and under the control volume's state/metrics on a machine
  # whose Alloy runs on the host.
  caddy_cert_report_matcher = "${local.appliance_matcher}, file=~\".*/caddy_certs[.]prom\""

  # One clause per machine in caddy_cert_machines, returning a series only
  # while that machine sends its reconcile stamp and no report file. Per
  # machine because every machine of a node stamps a reconcile, so one
  # machine's stamp would hide another going without a report. absent_over_time
  # keeps the labels of the equality matchers and nothing else, so appliance
  # and filone_machine come through and label_replace adds the region that the
  # summary reads. A machine that sends no stamp either is "Appliance has
  # stopped reporting"'s to page.
  caddy_cert_missing_expr = join("\nor\n", [
    for machine in var.caddy_cert_machines :
    <<-PROMQL
      label_replace(
        absent_over_time(node_textfile_mtime_seconds{appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host", file=~".*/caddy_certs[.]prom"}[15m])
        and on (appliance, filone_machine)
        present_over_time(deploy_last_success_timestamp{project="reconcile", appliance="${split("/", machine)[0]}", filone_machine="${split("/", machine)[1]}", service_name=~"appliance-.*-host"}[15m]),
        "region", "${trimprefix(split("/", machine)[0], "${split("-", machine)[0]}-")}", "", ""
      )
    PROMQL
  ])

  # What is left of a certificate, as a share of its lifetime. Both gauges come
  # from the same handshake, so they carry the same labels and match one to one.
  caddy_cert_expiry_expr = <<-PROMQL
    (
      max by (${local.caddy_cert_by}) (caddy_site_tls_not_after_timestamp_seconds{${local.appliance_matcher}}) - time()
    ) < bool %s * (
      max by (${local.caddy_cert_by}) (caddy_site_tls_not_after_timestamp_seconds{${local.appliance_matcher}})
      - max by (${local.caddy_cert_by}) (caddy_site_tls_not_before_timestamp_seconds{${local.appliance_matcher}})
    )
  PROMQL

  caddy_cert_rules = concat([
    {
      # A warning: the site keeps working until the certificate expires, and
      # three weeks is time to find out why Caddy cannot renew. It stays firing
      # after expiry, when the probe still reads the expired certificate.
      name     = "Caddy certificate is not being renewed"
      for      = "30m"
      severity = "warning"
      annotations = {
        summary     = "Caddy on {{ $labels.appliance }} machine {{ $labels.filone_machine }} has not renewed the certificate for {{ $labels.host }}"
        description = "The certificate this machine's Caddy serves for {{ $labels.host }} has a quarter of its lifetime or less left, which is a twelfth of its lifetime past the point where Caddy starts renewing, so renewal has been failing. Caddy keeps retrying for up to 30 days, but nothing else will say it is failing. The ACME errors are in Caddy's log: `{service_name=~\"appliance-.*-caddy\"} | json | level=\"error\" | logger =~ \"tls.(obtain|renew).*|tls.cache.maintenance\"` in Loki. If the challenge for this site has to reach Caddy through another machine, check that machine too."
      }
      expr = format(local.caddy_cert_expiry_expr, local.caddy_cert_warning_fraction)
    },
    {
      # Critical: the last stretch for a fix, and clients fail TLS from the day
      # it passes. The warning above keeps firing alongside it.
      name     = "Caddy certificate is about to expire"
      for      = "30m"
      severity = "critical"
      annotations = {
        summary     = "The certificate Caddy on {{ $labels.appliance }} machine {{ $labels.filone_machine }} serves for {{ $labels.host }} is about to expire"
        description = "Less than 8% of the certificate's lifetime is left, about a week of 90 days, or it has expired. When it expires, clients stop being able to connect to {{ $labels.host }}. Renewal has been failing for most of its window. Caddy's ACME errors say why: `{service_name=~\"appliance-.*-caddy\"} | json | level=\"error\" | logger =~ \"tls.(obtain|renew).*|tls.cache.maintenance\"` in Loki."
      }
      expr = format(local.caddy_cert_expiry_expr, local.caddy_cert_critical_fraction)
    },
    {
      # A warning: a site Caddy has no certificate for yet is a first issuance
      # that has not worked, a new Piri's for one, and a Caddy that is down
      # fails every site at once. The container rule says the second faster.
      name     = "Caddy does not serve a certificate for a site"
      for      = "30m"
      severity = "warning"
      annotations = {
        summary     = "Caddy on {{ $labels.appliance }} machine {{ $labels.filone_machine }} does not serve a certificate for {{ $labels.host }}"
        description = "A handshake for {{ $labels.host }} against this machine's Caddy gets no certificate, or one that does not name the site. Either Caddy has not obtained a certificate for it, as for a site added to the Caddyfile whose ACME challenge fails, or Caddy is not running. `journalctl -u filone-caddy-certs.service` on the machine says what the probe saw."
      }
      expr = <<-PROMQL
        max by (${local.caddy_cert_by}) (
          caddy_site_tls_probe_success{${local.appliance_matcher}} == bool 0
        )
      PROMQL
    },
    {
      # A warning: while the report is stale the rules above read values from
      # before it stopped. The timer runs every fifteen minutes, so an hour
      # without a write is about four missed runs, and a failing run, which
      # leaves the last file in place, ages it the same way.
      name     = "Caddy certificate report is stale"
      for      = "10m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} has not written its Caddy certificate report for an hour"
        description = "caddy_certs.prom is more than an hour old, so the Caddy certificate rules are reading values from before it stopped. `systemctl list-timers filone-caddy-certs.timer` shows whether the timer runs, and `journalctl -u filone-caddy-certs.service` why a run failed."
      }
      expr = <<-PROMQL
        max by (appliance, region, node, filone_machine) (
          time() - node_textfile_mtime_seconds{${local.caddy_cert_report_matcher}}
        ) > bool 3600
      PROMQL
    },
    ], length(var.caddy_cert_machines) > 0 ? [
    {
      # A warning: nothing watches the machine's certificates until the report
      # is back. Covers a timer that was never enabled, which the stale rule
      # has no file to age for, and a report removed because the machine's
      # Caddy configuration names no site.
      name     = "Caddy certificate report is missing"
      for      = "15m"
      severity = "warning"
      annotations = {
        summary     = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} is not reporting its Caddy certificates"
        description = "This machine sends its reconcile stamp but no caddy_certs.prom, so no rule can see when its Caddy certificates expire. Either filone-caddy-certs.timer was never enabled (`systemctl enable --now filone-caddy-certs.timer`; infra-nodes docs/RUNBOOK.md, \"The timers\"), or the checkout's Caddy configuration for the machine names no site. `systemctl list-timers` and the service's journal on the machine say which."
      }
      expr = local.caddy_cert_missing_expr
    },
  ] : [])
}
