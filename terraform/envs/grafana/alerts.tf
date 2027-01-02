# Grafana alert rules for Forge, in their own folder. folders.tf sets out why
# these are git only where the dashboards beside them are not.
#
# Writing a rule needs more on forge-terraform than folder Admin. Each of these
# is necessary and none is sufficient alone:
#
#   - `alert.provisioning.provenance:write`, carried by the fixed role
#     `fixed:alerting.provisioning.provenance:writer` and shown in the UI as
#     "Alerting:Set provisioning status". Unscoped. It satisfies the routing
#     middleware, which demands a permission no folder grant can confer
#     (ngalert/api/authorization.go, the PUT rule-groups case).
#
#   - `datasources:query` on every data source the group's rules read, granted
#     on each data source's own Permissions tab rather than through a role. Once
#     past the middleware the handler checks every data source the rules read
#     (ngalert/accesscontrol/rules.go, getRulesQueryEvaluator), and a group with
#     one it cannot query is refused whole, as a 403 putAlertRuleGroupForbidden.
#     So a rule on a new data source needs that grant before it merges.
#     Expression nodes are skipped, which is why the folders and dashboards in
#     this root apply without it.
#
# Every rule sets notification_settings.policy to local.forge_policy, the tree
# in routing.tf.

variable "alert_stages" {
  description = "Stages the rules alert on, as they appear in the appliance label's <stage>-<region> prefix and in Central's fc-<stage> cluster and target group names. Every ticket says production only; terraform.tfvars adds staging, which is what the hand-built rules these replace were watching."
  type        = list(string)
  default     = ["prod"]
}

variable "live_appliances" {
  description = "The live appliances of the alert stages, as <stage>-<region> appliance labels: every label in each stage's appliance_regions. A machine of an appliance on this list that is not reporting pages about nine minutes after its last sample. A retired region leaves this list in the commit that retires it. scripts/check-appliance-regions.sh fails the build when this disagrees with the platform roots."
  type        = list(string)

  validation {
    condition     = length(var.live_appliances) > 0
    error_message = "live_appliances is empty. \"Appliance has stopped reporting\" builds its query from this list and cannot be created from an empty one."
  }
}

variable "live_machines" {
  description = "The machines of the live appliances that report, as <stage>-<region>/<machine>, where <machine> is the letter in the stage's appliances map and in the filone_machine label of every series the machine sends. \"Appliance has stopped reporting\" watches each one, so every listed machine is expected to report. scripts/check-appliance-regions.sh fails the build when this disagrees with the machines of the platform roots' appliances maps."
  type        = list(string)

  validation {
    condition     = alltrue([for machine in var.live_machines : can(regex("^[a-z0-9-]+/[a-z]$", machine))])
    error_message = "Each live_machines entry is <stage>-<region>/<machine>, with the machine a single lowercase letter."
  }

  validation {
    condition     = toset([for machine in var.live_machines : split("/", machine)[0]]) == toset(var.live_appliances)
    error_message = "live_machines must name at least one machine of every live appliance, and no appliance that is not live."
  }
}

variable "appliance_backup_stages" {
  description = "Stages whose appliances push backups to central, the alert_stages whose platform root sets appliance_backups. Every appliance in one of them is expected to report its OpenBao snapshot stamp. scripts/check-backup-stages.sh fails the build when this disagrees with the platform roots."
  type        = list(string)
  default     = []
}

variable "appliance_postgres_archive_appliances" {
  description = "The live appliances whose Postgres archives its WAL, as <stage>-<region> appliance labels: those whose infra-nodes platform/versions.env sets POSTGRES_ARCHIVE_MODE=on. Each is expected to report a base backup stamp, and the WAL archive rules watch its archiver. Add an appliance once archiving is on and its first base backup has reported, since the base backup rule fires for a listed appliance without one; remove it before archiving is turned off. Empty leaves out the Postgres archive rule group."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for appliance in var.appliance_postgres_archive_appliances : contains(var.live_appliances, appliance) && contains(var.appliance_backup_stages, split("-", appliance)[0])])
    error_message = "Every appliance in appliance_postgres_archive_appliances must be in live_appliances, in a stage listed in appliance_backup_stages: the archive goes to that stage's backup bucket."
  }
}

variable "prometheus_datasource_uid" {
  description = "UID of the grafanacloud-prom data source. Alert rules address a data source by uid where a dashboard can use its name. It is in the URL of the data source's settings page, and it is not a secret."
  type        = string
}

variable "loki_datasource_uid" {
  description = "UID of the grafanacloud-filecoinfoundation-logs data source, the stack's Loki. Addressed by uid for the same reason as the Prometheus one. It is in the URL of the data source's settings page, and it is not a secret."
  type        = string
}

variable "usage_datasource_uid" {
  description = "UID of the grafanacloud-usage data source, where Grafana Cloud publishes the stack's own ingestion rates. It is the last segment of the data source's settings page URL, and it is not a secret. Null leaves the trace volume rule out."
  type        = string
  default     = null
}

variable "trace_spans_alert_threshold" {
  description = "Spans per second, averaged over six hours, above which the trace volume rule fires. A multiple of the rate Explore shows today is a reasonable start. Null leaves the trace volume rule out."
  type        = number
  default     = null
}

variable "central_response_time_threshold_seconds" {
  description = "Mean response time, in seconds over five minutes, above which a Central service's response time rule fires. Provisional: FIL-1242 defines the SLO this should match. Prod's slowest service, plc, peaked near 0.2s in the week the rule was written."
  type        = number
  default     = 1
}

locals {
  stages = join("|", var.alert_stages)

  # The appliance label is <stage>-<region>, so one regex covers every region of
  # every alerting stage and a new region needs no edit here. Templating a rule
  # by node label is a requirement; it happens in Terraform because a Grafana
  # alert rule has no template variables of its own.
  appliance_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-host\""

  # Every appliance's node_zfs_zpool_state, with node and region on each
  # series. appliance_matcher cannot be reused. On staging's machine A the
  # FilOne host series, those with service_name and node, have no zfs
  # collector, so the pool state comes only from the host owner's own
  # exporter, which carries appliance and filone_machine but neither
  # service_name nor node (infra-nodes docs/observability.md says why A ships
  # every host series twice). The selector therefore matches on appliance
  # alone. job would not narrow it: integrations/unix is the default job of
  # Alloy's unix exporter, and both copies carry it. node and region follow
  # from appliance, as <stage>/<region> and <region>, so label_replace sets
  # them on every series; prod-us-east-2's own values are the same, and a
  # second copy of a node's state merges into the first under max or count
  # by node. Format it with the selector's extra matchers, or "" for none.
  zfs_pool_state_expr = "label_replace(label_replace(node_zfs_zpool_state{appliance=~\"(${local.stages})-.*\"%s}, \"node\", \"$1/$2\", \"appliance\", \"([^-]+)-(.+)\"), \"region\", \"$2\", \"appliance\", \"([^-]+)-(.+)\")"

  # The pool report's textfile series. The file label is the path the
  # collector reads: /metrics/zfs_pool.prom inside prod-us-east-2's Alloy
  # container, /mnt/data/fil-one/control/state/metrics/zfs_pool.prom on
  # staging's machine A.
  zfs_pool_report_matcher = "${local.appliance_matcher}, file=~\".*/zfs_pool[.]prom\""

  # The appliances that keep their state on a ZFS pool, so a missing pool
  # state and report there is itself a fault.
  zfs_pool_appliances = "prod-us-east-2|staging-eu-central-3"

  # One clause per live machine, each returning a series only while that
  # machine's reconcile stamp is missing. Per machine rather than per appliance
  # because every machine of a node stamps a reconcile, so one machine's stamp
  # would hide another going dark. absent_over_time keeps the labels of the
  # equality matchers and nothing else, so appliance and filone_machine come
  # through and label_replace adds the region that the summary and the
  # dashboard link read.
  stopped_reporting_expr = join("\nor\n", [
    for machine in var.live_machines :
    "label_replace(absent_over_time(deploy_last_success_timestamp{project=\"reconcile\", appliance=\"${split("/", machine)[0]}\", filone_machine=\"${split("/", machine)[1]}\", service_name=~\"appliance-.*-host\"}[5m]), \"region\", \"${trimprefix(split("/", machine)[0], "${split("-", machine)[0]}-")}\", \"\", \"\")"
  ])

  # The live appliances in the stages that push backups, each of which owes an
  # OpenBao snapshot. Empty when no stage takes backups or none of their regions
  # is live, and then the rule that uses it is not created: an empty
  # alternation matches nothing, and a rule that alerts on no data would fire
  # forever.
  backup_appliances = [
    for appliance in var.live_appliances : appliance
    if contains(var.appliance_backup_stages, split("-", appliance)[0])
  ]
  backup_appliance_matcher = "appliance=~\"(${join("|", local.backup_appliances)})\", service_name=~\"appliance-.*-host\""

  # The appliances that archive Postgres's WAL, which the Postgres archive rules
  # watch. A list of its own rather than backup_appliances: the archive is
  # turned on per appliance, after its base backups can run, and an appliance
  # with archiving off reports none of the series. Empty leaves their group
  # out, for the reason backup_appliances gives.
  postgres_archive_appliance_matcher = "appliance=~\"(${join("|", var.appliance_postgres_archive_appliances)})\", service_name=~\"appliance-.*-host\""

  # The load balancer publishes each metric three times: once per availability
  # zone, once per target group and once for the whole balancer. The two extra
  # matchers keep the per-target-group series only, as infra-central's
  # docs/observability.md sets out.
  elb_matcher = "dimension_LoadBalancer=~\"app/fc-(${local.stages})/.*\", dimension_AvailabilityZone=\"\", dimension_TargetGroup!=\"\""

  # Non-capturing group on the stage so $1 stays the service name. RE2 supports
  # (?:...) -- google/re2 doc/syntax.txt lists it as "non-capturing group" -- so
  # this parses in a Prometheus label matcher and in label_replace.
  target_group_regex = "targetgroup/fc-(?:${local.stages})-(.*)/.*"

  # The stage, captured from the same target group name. It is its own label so
  # the Central rules can group by it: without it, a rule watching more than one
  # stage sums their series together, which can cross a threshold neither stage
  # crosses alone and leaves the alert unable to say which stage it means.
  target_group_stage_regex = "targetgroup/fc-(${local.stages})-.*"

  # The filesystems that hold only Ingot's cache. Ingot keeps each near its
  # byte budget by design, so they get their own, lower threshold. A regex for
  # =~ and !~, which Prometheus anchors at both ends, so a new layout's path is
  # one more alternative.
  #
  # prod-us-east-2's is the ZFS dataset /mnt/data/fil-one/ingot/blobs, with a
  # quota (infra-nodes scripts/host/bootstrap-prod-us-east-2.sh). Its parent
  # /mnt/data/fil-one/ingot and the catalog log's own dataset,
  # /mnt/data/fil-one/ingot/segments, are not kept near a budget and stay under
  # the 40% rule.
  #
  # staging-eu-central-3 has no such filesystem: Ingot's data directory,
  # /var/lib/fil-one/ingot, is on the host's root filesystem, and its budget is
  # sized to keep the 40% rule quiet there.
  ingot_volume_mountpoint_regex = "/mnt/data/fil-one/ingot/blobs"

  # The same filesystem filter the dashboards use, less Ingot's volumes. What
  # wants watching is the control and Piri volumes, but their mountpoints differ
  # between node layouts, so this covers every real filesystem instead -- a
  # superset, and one that needs no per-node edit. fuse.rclone is a remote
  # bucket mounted with rclone, such as staging-eu-central-3's
  # /mnt/data/s3-smithsonian: it reports a nominal 1 PiB size and no local disk.
  filesystem_matcher = "${local.appliance_matcher}, fstype!~\"tmpfs|vfat|squashfs|overlay|fuse.rclone\", mountpoint!~\"/boot.*|${local.ingot_volume_mountpoint_regex}\""

  ingot_volume_matcher = "${local.appliance_matcher}, mountpoint=~\"${local.ingot_volume_mountpoint_regex}\""

  # Ingot's OTLP metrics. Alloy names them appliance-<stage>-<region>-ingot
  # from Ingot's service.name and stamps appliance, region and node on them,
  # the same as Piri's (infra-nodes docs/observability.md).
  ingot_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-ingot\""

  # Piri's OTLP metrics, and the target_info series that carries its resource
  # attributes. Alloy's OTLP conversion sets job to service.namespace/
  # service.name, forge/piri since Piri reports the forge namespace, and the
  # remote writer's external_labels stamp appliance, region and node on every
  # series it sends, target_info included (infra-nodes
  # nodes/prod/us-east-2/platform/config/alloy/config.alloy). appliance_matcher
  # cannot be reused: its service_name is the host exporter's.
  piri_metric_matcher = "appliance=~\"(${local.stages})-.*\", job=\"forge/piri\""

  # Piri's container log stream, same scheme as Postgres's below. Each Piri on
  # a node has its own stream, and its instance label, <node>/piri-<n>, is the
  # one Piri's metrics carry.
  piri_log_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-piri\""

  # Postgres's container log stream. Alloy names each container's stream
  # appliance-<stage>-<region>-<service> from the Compose service and stamps
  # appliance, region and node on it (infra-nodes
  # nodes/prod/us-east-2/platform/config/alloy/config.alloy). Anchored, so this
  # is the postgres service and not postgres-init.
  postgres_log_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-postgres\""

  # OpenBao's container log stream, same scheme.
  openbao_log_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-openbao\""

  # Ingot's container log stream, same scheme.
  ingot_log_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-ingot\""

  # Hilt's log, which reaches Loki from CloudWatch under its ECS log group,
  # /forge-central/<stage>/hilt, with the stage also in the environment label.
  hilt_log_matcher = "aws_log_group=~\"/forge-central/(${local.stages})/hilt\""

  # The guarded calls on the prod KMS keys, which the prod bootstrap root's
  # EventBridge rules write here. Prod only: the guard exists only there.
  kms_key_changes_log_group = "/forge-central/prod/kms-key-changes"

  # Caddy's request metrics, narrowed to traffic the appliance's own sites
  # answered. caddy_http_request_duration_seconds_count is the series to read:
  # the plain request counter carries no code label at all, because Caddy
  # increments it before a status exists (caddyserver/caddy,
  # modules/caddyhttp/metrics.go -- the counter takes a label set without code,
  # the histograms take one with it).
  #
  # What is left out, and why it matters: each of these would otherwise sit in
  # the denominator of an error ratio without being traffic a site served.
  #
  #   remaining_auto_https_redirects is the :80 listener Caddy generates by
  #   itself. It only ever redirects, so it can add to the denominator and
  #   never to the numerator.
  #
  #   _other is where Caddy puts a request whose Host matches no configured
  #   site, which is junk by definition. per_host is what creates that bucket.
  #
  #   An empty host is the same traffic on the staging node, where the host's
  #   Alloy blanks the label rather than letting Caddy bucket it. Prometheus
  #   treats an empty label value as absent, so host=~".+" is what drops it.
  caddy_matcher = "appliance=~\"(${local.stages})-.*\", service_name=~\"appliance-.*-caddy\", server!=\"remaining_auto_https_redirects\", host!=\"_other\", host=~\".+\""

  # Every appliance container that is meant to stay up: all of them except the
  # one whose job is to exit.
  #
  # A deny-list, not an allow-list, so a service added to a Compose project is
  # watched from the day it ships rather than the day somebody remembers to
  # list it here. The failure modes are not symmetric -- a missing allow-list
  # entry is a container nobody is watching and nothing says so, while a wrong
  # deny-list entry is an alert naming the service it is wrong about. Loud beats
  # silent.
  #
  # `service_name` is `appliance-<stage>-<region>-<compose service>`, set by the
  # node's Alloy from the Compose service label and absent on anything started
  # by hand (infra-nodes/docs/observability.md). So the prefix already excludes
  # the host's own containers -- on the Servers.com box cAdvisor reports Lotus,
  # Sophon and the rest, none of which carries one.
  #
  # postgres-init is excluded because it is `restart: "no"`: it exits on every
  # deploy by design, and watching it would fire this rule permanently. Anything
  # else added with that policy needs excluding here too.
  container_matcher = "service_name=~\"appliance-(${local.stages})-.*\", service_name!~\".*-postgres-init\""

  # The services of a node's apps Compose project (infra-nodes
  # nodes/<stage>/<region>/apps/compose.yml), as the last part of service_name.
  # Staging numbers its Piris in the service name; prod numbers the instance.
  container_apps = "piri(-[0-9]+)?|ingot|rag-embed|rag-engine|import-service|import-lb|import-pgbouncer"

  # Alloy's own scrapes, selected by the labels each one actually arrives with.
  #
  # `up` is one series per target, not per container, so the two selectors
  # cannot be the same. The host exporter and Caddy are each routed through a
  # prometheus.relabel component that sets service_name on every series, so
  # their `up` carries it (infra-nodes docs/RUNBOOK.md, staging section). The
  # cAdvisor scrape is routed through the rules that read a container's Compose
  # labels, which `up` does not have, so its `up` carries no service_name. It
  # does carry the appliance label that remote_write puts on everything from
  # the box, plus job, and the node, region and instance that the cAdvisor
  # relabel component sets as static rules of its own. Observed on staging
  # once those rules landed:
  # up{appliance="staging-eu-central-3", instance="staging/eu-central-3",
  # job="cadvisor", node="staging/eu-central-3", region="eu-central-3"}.
  #
  # Scoping matters here. The appliance's Alloy also ships telemetry for
  # workloads that are not ours and for remote targets, and every one of those
  # series carries the appliance label too, so a rule matching on that alone
  # would page us about somebody else's exporter. service_name is what keeps the
  # first selector to our own scrapes. `job` does less than that for the second:
  # the appliance runs one cAdvisor and it reports the host's other containers
  # too, as the container rule's own gate comment says. So that selector names a
  # shared scrape we depend on rather than one we own, which is still worth
  # knowing about when it goes dark.
  #
  # service_name is deliberately not narrowed to host and caddy: a scrape added
  # later is then watched from the day it ships, which is the same trade
  # container_matcher makes above.
  scrape_matcher   = "service_name=~\"appliance-(${local.stages})-.*\""
  cadvisor_matcher = "job=\"cadvisor\", appliance=~\"(${local.stages})-.*\""

  # The stage as a label of its own, for routing. Production critical alerts
  # page where staging's notify, and a route can only tell them apart by a label
  # the alert carries. Central's rules get one either way: some read it out of
  # a query label, others set it here as a rule label. The appliance's all take
  # it from the appliance label, <stage>-<region> by construction, cut at its
  # first hyphen. The regions dashboard link below interpolates this same
  # local, so the substitution has one home. Adding the label changed every
  # appliance alert instance's identity once, when it landed.
  #
  # An instance raised because the query failed or came back empty carries
  # none of the query's labels, so it has no stage, and a route that matches
  # stage = "prod" will not see it. Routing has to treat a critical alert
  # without a stage as possibly production; docs/observability.md says how.
  appliance_stage_label = "{{ reReplaceAll \"-.*\" \"\" $labels.appliance }}"

  # A dashboard link that carries the stage, and for the appliance the region.
  #
  # Grafana builds the notification's dashboardURL and panelURL from
  # __dashboardUid__ and __panelId__, and both come out as a bare /d/<uid> with
  # no variables on it. The dashboards then open on whatever stage they default
  # to, which is prod, while the only appliance is on staging -- so an alert's
  # own link showed the on-call an empty dashboard for a stage that had not
  # fired, which is the failure these rules exist to prevent, one level up.
  #
  # A URL Grafana does not build can carry them, but the two links get the
  # stage differently, and the difference is not cosmetic. What decides it is
  # where the stage comes from, not which group the rule sits in: an annotation
  # can read a query label and cannot read a rule label. Grafana expands a
  # rule's labels and its annotations in one pass from the same data -- the
  # query's labels -- so a rule label is an output of that pass rather than an
  # input to it. Prometheus's own alerting expands the two the same way, from
  # the same data, so this is not a Grafana quirk to route around.
  #
  # The rules behind central_dashboard build their stage inside the query with
  # label_replace, so it is one of the result's own labels and
  # `{{ $labels.stage }}` resolves there. Every rule behind regions_dashboard
  # takes its stage from appliance_stage_label, which is a rule label, so
  # `{{ $labels.stage }}` would render the literal <no value> and send the
  # on-call to the dashboard's default stage. Central's remaining rules set a
  # rule label too and carry no dashboard link; one that gains a link has to
  # interpolate rather than read, exactly as this does.
  #
  # So this interpolates appliance_stage_label in Terraform instead. What
  # Grafana stores is byte for byte what it stored before the local was
  # interpolated here; the point is that there is one copy of the substitution
  # in this file rather than two.
  #
  # The __ pair stays. It is what ties a rule to its panel inside Grafana's own
  # UI, and removing it would empty panelURL in the payload again. This is the
  # link to follow from a page; that one is for the rule's own page.
  #
  # The host repeats the provider's url in main.tf. There is one stack, and no
  # variable for it to share yet.
  central_dashboard = "https://filecoinfoundation.grafana.net/d/forge-central?var-stage={{ $labels.stage }}"
  regions_dashboard = "https://filecoinfoundation.grafana.net/d/forge-regions?var-stage=${local.appliance_stage_label}&var-region={{ $labels.region }}"

  # Every Central rule links to its entry in infra-central's runbook, which is
  # headed by the rule's name. Appliance rules link to infra-nodes' instead.
  central_runbook = "https://github.com/fil-forge/infra-central/blob/main/docs/RUNBOOK.md"

  # Fields every Prometheus query stage carries. `instant` picks one sample per
  # series and needs no reduce before the threshold; a range query does.
  query_defaults = {
    editorMode    = "code"
    exemplar      = false
    intervalMs    = 60000
    maxDataPoints = 43200
    legendFormat  = "__auto"
  }
}

# 60s because CloudWatch publishes these metrics once a minute; evaluating
# slower would just add latency to a signal that is already a minute old.
resource "grafana_rule_group" "central" {
  name             = "Forge Central"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  # No healthy host behind a target group. `for` is 5m rather than the immediate
  # firing the hand-built rule had: this reads a CloudWatch metric published once
  # a minute with late and occasionally missing samples, so a single evaluation
  # is not evidence of anything.
  #
  # A service with no tasks at all has no registered targets, and CloudWatch then
  # stops publishing HealthyHostCount for its target group instead of reporting
  # 0. The series goes stale, its alert instance drops out, and no_data_state
  # cannot help, because the other services' series keep the result non-empty.
  # So the query's second half reads 0 for every stage and service seen in the
  # last day but silent now. Found on 2026-11-10 by scaling fc-staging-swarf to
  # 0 (FIL-1151): the rule stayed Normal with only the first half. With both,
  # it fires about ten minutes after the last sample: five for the series to go
  # stale and five for `for`. A service or stage removed or renamed on purpose
  # alerts for up to a day, until it falls out of the lookback; silence it on
  # its stage and service for that long. The second half also means
  # no_data_state rarely applies now: if CloudWatch delivery stops everywhere,
  # each stage and service alerts on its own rather than as one NoData alert.
  rule {
    name           = "Service has no healthy hosts"
    condition      = "B"
    for            = "5m"
    no_data_state  = "NoData"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.service }} has no healthy hosts behind its target group on {{ $labels.stage }}, or its target group has stopped reporting"
      runbook_url      = "${local.central_runbook}#service-has-no-healthy-hosts"
      dashboard_url    = "${local.central_dashboard}&viewPanel=6"
      __dashboardUid__ = "forge-central"
      __panelId__      = "6"
    }

    labels = {
      team_name = "forge"
      component = "central"
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.prometheus_datasource_uid

      relative_time_range {
        from = 3600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId   = "A"
        instant = true
        range   = false
        expr    = <<-PROMQL
          min by (stage, service) (
            label_replace(
              label_replace(
                aws_applicationelb_healthy_host_count_minimum{${local.elb_matcher}},
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
          )
          or
          0 * group by (stage, service) (
            label_replace(
              label_replace(
                last_over_time(aws_applicationelb_healthy_host_count_minimum{${local.elb_matcher}}[1d]),
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
          )
        PROMQL
      }))
    }

    # __expr__ is Grafana's built-in server-side expression engine, addressed as
    # if it were a data source. A stage pointed at it queries nothing: it
    # transforms the stages before it, inside Grafana, after their queries have
    # returned. That is what lets one rule reduce a query to a single number and
    # then threshold it.
    #
    # Two quirks of the shape below, both unusual and both deliberate. The
    # provider's documentation shows neither; this is what Grafana's own rule
    # export produces, and what applies cleanly. Follow the rules already in
    # this file rather than the docs.
    #
    #   - `datasource_uid` and the model's nested `datasource` both carry the
    #     literal "__expr__" rather than a real uid.
    #   - a threshold stage repeats its *own* refId in
    #     `conditions[].query.params` rather than naming the stage it reads.
    #     `expression` is what actually names its input.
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
          evaluator = { type = "lt", params = [1] }
        }]
      })
    }
  }

  # 5xx per minute, averaged over five. no_data_state is OK and that is
  # load-bearing: CloudWatch publishes a 5xx count only in minutes when a service
  # returned one, so an empty result is the healthy state rather than a gap.
  rule {
    name           = "Service 5xx errors"
    condition      = "C"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "{{ $labels.service }} on {{ $labels.stage }} is returning more than 1 server error a minute"
      description      = "More than one 5xx per minute, averaged over five, for ten minutes."
      runbook_url      = "${local.central_runbook}#service-5xx-errors"
      dashboard_url    = "${local.central_dashboard}&viewPanel=3"
      __dashboardUid__ = "forge-central"
      __panelId__      = "3"
    }

    labels = {
      team_name = "forge"
      component = "central"
      severity  = "warning"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.prometheus_datasource_uid

      relative_time_range {
        from = 3600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId   = "A"
        instant = false
        range   = true
        expr    = <<-PROMQL
          sum by (stage, service) (
            label_replace(
              label_replace(
                sum_over_time(
                  aws_applicationelb_httpcode_target_5_xx_count_sum{${local.elb_matcher}}[5m]
                ),
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
          ) / 5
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
        type          = "reduce"
        expression    = "A"
        reducer       = "last"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
      })
    }

    data {
      ref_id         = "C"
      query_type     = "expression"
      datasource_uid = "__expr__"

      relative_time_range {
        from = 0
        to   = 0
      }

      model = jsonencode({
        refId         = "C"
        type          = "threshold"
        expression    = "B"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
        conditions = [{
          type      = "query"
          operator  = { type = "and" }
          query     = { params = ["C"] }
          reducer   = { type = "last", params = [] }
          evaluator = { type = "gt", params = [1] }
        }]
      })
    }
  }

  # A service failing most of what it serves: the outage tier of "Service 5xx
  # errors", which stays as the warning, as "Appliance site is failing most
  # requests" is to the appliance's. Split by stage and service for the same
  # reason, so one service's outage is not averaged away by the others.
  #
  # Half of requests is chosen, not derived, like the appliance's. The gate is a
  # count of failed requests, at least five in the window, for the reason the
  # appliance rule gives: a rate floor hides a quiet service that fails
  # everything. It only narrows that gap: the metric stream delivers each minute
  # a few minutes late, so the window holds fewer minutes than its length, and a
  # service failing every one of a request or two a minute may never reach five.
  # CloudWatch publishes each count only in minutes that had one, so
  # sum_over_time adds the minutes present, and a service with no 5xx has no
  # numerator series; no_data_state is OK because an empty result is healthy.
  #
  # `for` is 2m, as on the appliance's outage rules. Detection is the stream's
  # delay, then the minutes until failures outweigh the rest of the window,
  # then the 2m, then up to one evaluation: about six or seven minutes with a
  # delay of two or three. The window already sums several minutes, so one late
  # or missing sample lowers the counts rather than removing the series and
  # resetting pending, unless it takes the count below the gate.
  #
  # What this does not see: 5xx the load balancer generates itself, such as a
  # 502 when a target resets the connection or a 504 when it times out.
  # CloudWatch publishes those per load balancer, not per target group, so they
  # cannot be put on a service. A service with no healthy targets is
  # "Service has no healthy hosts".
  rule {
    name           = "Service is failing most requests"
    condition      = "B"
    for            = "2m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.service }} on {{ $labels.stage }} is returning 5xx for more than half of its requests"
      description      = "The service's targets have answered more than half of its requests in the last five minutes with a 5xx. Its ECS service's logs say why; docs/observability.md says how to read them in Grafana. The link opens the dashboard on this service alone, Overview included; drop var-service from its URL to see every service."
      runbook_url      = "${local.central_runbook}#service-is-failing-most-requests"
      dashboard_url    = "${local.central_dashboard}&var-service={{ $labels.service }}&viewPanel=13"
      __dashboardUid__ = "forge-central"
      __panelId__      = "13"
    }

    labels = {
      team_name = "forge"
      component = "central"
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            sum by (stage, service) (
              label_replace(
                label_replace(
                  sum_over_time(aws_applicationelb_httpcode_target_5_xx_count_sum{${local.elb_matcher}}[5m]),
                  "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
                ),
                "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
              )
            )
            /
            sum by (stage, service) (
              label_replace(
                label_replace(
                  sum_over_time(aws_applicationelb_request_count_sum{${local.elb_matcher}}[5m]),
                  "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
                ),
                "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
              )
            )
          )
          and
          sum by (stage, service) (
            label_replace(
              label_replace(
                sum_over_time(aws_applicationelb_httpcode_target_5_xx_count_sum{${local.elb_matcher}}[5m]),
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
          ) >= 5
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
          evaluator = { type = "gt", params = [0.5] }
        }]
      })
    }
  }

  # Any error out of the provision Lambda. The threshold is gt 0 because a
  # provisioning error is always worth a look.
  #
  # The AWS/Lambda namespace does not come from this repository's metric stream.
  # It arrives through fil-one/infra's, which names the namespace for the whole
  # account -- docs/decisions/2026-09-grafana-telemetry.md says why Forge
  # Central's stream deliberately does not. If that stream ever drops it, this
  # rule goes blind rather than wrong.
  #
  # CloudWatch publishes an error count only in minutes where the function
  # errored, so an empty result is zero errors and each sample is one minute's
  # count; sum_over_time adds them.
  #
  # warning rather than critical: a failed provision does not take serving
  # traffic down.
  rule {
    name           = "Provision Lambda errors"
    condition      = "B"
    for            = "0m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.dimension_FunctionName }} returned errors in the last five minutes"
      description = "The provision Lambda is erroring. Its log group is /aws/lambda/{{ $labels.dimension_FunctionName }}; docs/observability.md says how to read it in Grafana."
      runbook_url = "${local.central_runbook}#provision-lambda-errors"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "{{ reReplaceAll \"^fc-(.*)-provision$\" \"$1\" $labels.dimension_FunctionName }}"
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
        intervalMs   = 1000
        legendFormat = "{{dimension_FunctionName}}"
        expr         = <<-PROMQL
          sum by (dimension_FunctionName) (
            sum_over_time(
              aws_lambda_errors_sum{dimension_FunctionName=~"fc-(${local.stages})-provision"}[5m]
            )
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

  # A tunnel of the compatibility server's site-to-site VPN is down. Each VPN
  # connection has two, and the appliance moves its database route to the other
  # one, so a single tunnel down leaves the database reachable without
  # redundancy. AWS takes tunnels down one at a time for maintenance, and
  # for = 15m is meant to outlast that. Until an appliance has strongSwan
  # configured, both of its tunnels are down and this fires from the moment the
  # connection exists. "Pandora VPN both tunnels down" below is the critical
  # rule for the outage itself.
  #
  # Each TunnelState sample is 1 for a tunnel up and 0 for one down, and the
  # series per VpnId pools both tunnels' samples. Its minimum is 1 only when
  # every tunnel was up for the whole minute. The same metric is also published
  # per tunnel address, which the empty TunnelIpAddress matcher leaves out. The
  # VpnId series carry no stage, and the non-prod account holds two stages, so
  # the rule watches the prod account only; prod is the one stage with sites
  # (modules/shared/constants, pandora_sites).
  #
  # no_data_state is Alerting: with no series at all, the metric stream has
  # stopped delivering AWS/VPN or the last VPN is gone, and nothing is watching
  # the tunnels. That instance keeps the rule's labels, stage included. The
  # query keeps returning the last sample for Mimir's five-minute lookback, so
  # no data fires about 20 minutes after the last sample. Both windows are
  # provisional until samples show how often AWS/VPN data points arrive through
  # the stream.
  #
  # One VPN's series vanishing while another still reports is a missing series
  # for Grafana, which resolves that instance instead of firing. Prod has one
  # site, so the whole-query no data covers it; a second site needs a check of
  # the series count against pandora_sites.
  #
  # Paused while prod has no site, since no_data_state would otherwise fire for
  # as long as the site list stays empty.
  rule {
    name           = "Pandora VPN tunnel down"
    condition      = "B"
    for            = "15m"
    no_data_state  = "Alerting"
    exec_err_state = "Error"
    is_paused      = length(module.constants.pandora_sites.prod) == 0

    annotations = {
      summary     = "VPN connection {{ $labels.dimension_VpnId }} in AWS account {{ $labels.account_id }} has a tunnel down"
      description = "At least one tunnel of the compatibility server's VPN connection {{ $labels.dimension_VpnId }} in AWS account {{ $labels.account_id }} has been down for 15 minutes, or no TunnelState data has arrived for about 20. The VPC console's Site-to-Site VPN connections page shows each tunnel's status and the reason. docs/pandora-vpn.md covers the appliance side."
      runbook_url = "${local.central_runbook}#pandora-vpn-tunnel-down"
    }

    labels = {
      team_name = "forge"
      component = "central"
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
        from = 600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        intervalMs   = 1000
        legendFormat = "{{account_id}} {{dimension_VpnId}}"
        expr         = <<-PROMQL
          min by (account_id, dimension_VpnId) (
            aws_vpn_tunnel_state_minimum{account_id="${module.constants.prod_account_id}", dimension_VpnId!="", dimension_TunnelIpAddress=""}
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
          evaluator = { type = "lt", params = [1] }
        }]
      })
    }
  }

  # Both tunnels of a compatibility server VPN connection are down, so the
  # appliance cannot reach the pandora database. AWS's maintenance takes one
  # tunnel at a time and never reaches this rule. An apply that changes a VPN
  # connection's options or its customer gateway does, and needs a silence.
  #
  # The per-VpnId maximum is 1 when any tunnel was up at some point in the
  # minute, and 0 when none was. no_data_state is Alerting for the reason the
  # warning rule above gives, and no data fires about ten minutes after the
  # last sample.
  #
  # Paused while prod has no site, for the reason the warning rule above gives.
  rule {
    name           = "Pandora VPN both tunnels down"
    condition      = "B"
    for            = "5m"
    no_data_state  = "Alerting"
    exec_err_state = "Error"
    is_paused      = length(module.constants.pandora_sites.prod) == 0

    annotations = {
      summary     = "VPN connection {{ $labels.dimension_VpnId }} in AWS account {{ $labels.account_id }} has both tunnels down"
      description = "Both tunnels of the compatibility server's VPN connection {{ $labels.dimension_VpnId }} in AWS account {{ $labels.account_id }} have been down for five minutes, or no TunnelState data has arrived for about ten. The appliance cannot reach the pandora database. The VPC console's Site-to-Site VPN connections page shows each tunnel's status and the reason. docs/pandora-vpn.md covers the appliance side."
      runbook_url = "${local.central_runbook}#pandora-vpn-both-tunnels-down"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "prod"
      severity  = "critical"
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
        intervalMs   = 1000
        legendFormat = "{{account_id}} {{dimension_VpnId}}"
        expr         = <<-PROMQL
          max by (account_id, dimension_VpnId) (
            aws_vpn_tunnel_state_maximum{account_id="${module.constants.prod_account_id}", dimension_VpnId!="", dimension_TunnelIpAddress=""}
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
          evaluator = { type = "lt", params = [0.5] }
        }]
      })
    }
  }

  # A guarded action on a prod Aurora or OpenBao seal key, or on its DR replica,
  # that went through. Only the key admin role and the account root can take
  # one, so it is either planned work or a credential that should not have
  # them. A disabled key stops Aurora and OpenBao now, which is what makes it
  # critical. The events reach Loki through the bootstrap root's EventBridge
  # rules (envs/bootstrap/prod/us-east-2), one line per CloudTrail event.
  #
  # Each line counts for 15 minutes, so a late delivery from CloudTrail is
  # still caught, and the alert resolves on its own once the window passes.
  # no_data_state is OK because no line is the normal state.
  rule {
    name           = "Prod KMS key changed"
    condition      = "B"
    for            = "0s"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.detail_eventName }} succeeded on a prod KMS key in {{ $labels.region }}"
      description = "{{ $labels.detail_userIdentity_arn }} called {{ $labels.detail_eventName }} on the prod Aurora or OpenBao seal key, or its replica, in {{ $labels.region }}. Unless it was planned key admin work, undo it: EnableKey reverses a disable and CancelKeyDeletion a scheduled deletion, and anyone may call either. A disabled key stops Aurora and OpenBao. Read the event with {aws_log_group=\"${local.kms_key_changes_log_group}\"}."
      runbook_url = "https://github.com/fil-forge/infra-central/blob/main/docs/region-loss.md#the-guard"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "prod"
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 900
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (region, detail_eventName, detail_userIdentity_arn) (
            count_over_time(
              {aws_log_group="${local.kms_key_changes_log_group}"}
                | json
                | detail_eventSource = "kms.amazonaws.com"
                | detail_errorCode = ""
              [15m]
            )
          )
        LOGQL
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

  # The same actions, refused by the key guard. Nothing changed, so it can wait
  # for the working day, but someone without the key admin role tried to end a key's
  # use: a mistake, a tool with too broad a role, or a credential in the wrong
  # hands. Same window and no-data handling as the rule above.
  rule {
    name           = "Prod KMS key change denied"
    condition      = "B"
    for            = "0s"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.detail_eventName }} on a prod KMS key was denied in {{ $labels.region }}"
      description = "The key guard refused {{ $labels.detail_eventName }} by {{ $labels.detail_userIdentity_arn }} on the prod Aurora or OpenBao seal key, or its replica, in {{ $labels.region }} ({{ $labels.detail_errorCode }}). The key is unchanged. Find out who made the call and why. Read the event with {aws_log_group=\"${local.kms_key_changes_log_group}\"}."
      runbook_url = "https://github.com/fil-forge/infra-central/blob/main/docs/region-loss.md#the-guard"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "prod"
      severity  = "warning"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 900
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (region, detail_eventName, detail_userIdentity_arn, detail_errorCode) (
            count_over_time(
              {aws_log_group="${local.kms_key_changes_log_group}"}
                | json
                | detail_eventSource = "kms.amazonaws.com"
                | detail_errorCode != ""
              [15m]
            )
          )
        LOGQL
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

  # The key admin role itself, from the same log group: an operator assumed it,
  # or someone changed its trust or permissions. A session is usually planned
  # work, and a change to the role does nothing to a key by itself, so a
  # warning. Same window and no-data handling as the rules above.
  rule {
    name           = "Prod KMS key admin role used or changed"
    condition      = "B"
    for            = "0s"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.detail_eventName }} on the prod KMS key admin role in {{ $labels.region }}"
      description = "{{ $labels.detail_userIdentity_arn }} called {{ $labels.detail_eventName }} on the prod KMS key admin role in {{ $labels.region }}. Check it was planned work by someone on the role's list; a change to its trust or permissions should come from the prod account bootstrap root. Read the event with {aws_log_group=\"${local.kms_key_changes_log_group}\"}."
      runbook_url = "https://github.com/fil-forge/infra-central/blob/main/docs/region-loss.md#using-the-key-admin-role"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "prod"
      severity  = "warning"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 900
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (region, detail_eventName, detail_userIdentity_arn) (
            count_over_time(
              {aws_log_group="${local.kms_key_changes_log_group}"}
                | json
                | detail_eventSource != "kms.amazonaws.com"
                | detail_errorCode = ""
              [15m]
            )
          )
        LOGQL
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

  # Hilt's grants to access keys last seven days and are renewed three days
  # before they expire, by an hourly pass on every Hilt instance that queues a
  # queue-tenant.renew-grants task for each tenant with grants due. Hilt
  # exports no metrics yet (FIL-1143), so the signal is its log: the pass logs
  # "renewing grants failed" when it cannot run, and the task runner logs
  # "task failed" with action renew-grants when a renewal gives up after its
  # retries. Hilt logs JSON, so the action is matched as its field.
  #
  # One failed pass is a passing fault, such as a database failover, and the
  # next pass tries again. The rule fires when renewal has failed in each of
  # the last two hours, per stage. A warning: keys keep working on the grants
  # they hold for about three days after renewal stops.
  #
  # no_data_state is OK: no failure lines is the healthy state. An instant
  # query, so no reduce stage.
  rule {
    name           = "Hilt grant renewal is failing"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Hilt in {{ $labels.environment }} has failed to renew access-key grants for two hours"
      description = "Hilt's renewal of access-key grants has failed in each of the last two hours. Grants are renewed three days before they expire, so keys keep working for about three days after renewal stops; after that, every request the gateway cannot answer from its cache is refused. Hilt's log says why, on lines \"renewing grants failed\" or \"task failed\" with action renew-grants: usually the database, or the vault holding a tenant's signing key. Renewal resumes by itself once the cause is fixed, and the next hourly pass renews grants that have already expired too."
      runbook_url = "${local.central_runbook}#hilt-grant-renewal-is-failing"
    }

    labels = {
      team_name = "forge"
      component = "central"
      stage     = "{{ $labels.environment }}"
      severity  = "warning"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 7200
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (environment) (
            count_over_time(
              {${local.hilt_log_matcher}}
                |~ `renewing grants failed|"msg":"task failed".*"action":"renew-grants"`
              [1h]
            )
          )
            and
          sum by (environment) (
            count_over_time(
              {${local.hilt_log_matcher}}
                |~ `renewing grants failed|"msg":"task failed".*"action":"renew-grants"`
              [1h] offset 1h
            )
          )
        LOGQL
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

# A group of its own, so the response time rule and its threshold can change
# with the SLO without touching the rules above. 60s for the same reason as
# "Forge Central".
resource "grafana_rule_group" "central_latency" {
  name             = "Forge Central latency"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  # The mean time each service's targets took to answer, over five minutes.
  #
  # TargetResponseTime ends when the target starts sending its response
  # headers, so it is closer to TTFB than TTLB. Central's responses are small
  # JSON, where the two barely differ, and it keeps swarf's SSE stream from
  # reading as a request hours long. Central serves no S3 object operations, so
  # there is nothing size-dependent to exclude.
  #
  # This is a mean: the sum of response times over their count, which weighs
  # each request equally where averaging the per-minute averages would weigh
  # each minute equally. A mean hides a slow tail, which is why
  # modules/telemetry also streams the p99; its rule follows once that series
  # is in Grafana and its name is known (FIL-1291). CloudWatch
  # publishes the metric only in minutes with requests, so an idle service has
  # no series and no_data_state is OK.
  rule {
    name           = "Service response time is high"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.service }} on {{ $labels.stage }} is taking more than ${var.central_response_time_threshold_seconds}s on average to answer"
      description      = "The service's targets have averaged more than ${var.central_response_time_threshold_seconds}s per request over five minutes, for ten minutes. The threshold is provisional until FIL-1242 sets the SLO. Its ECS service's logs and CPU say why; docs/observability.md says how to read them in Grafana."
      runbook_url      = "${local.central_runbook}#service-response-time-is-high"
      dashboard_url    = "${local.central_dashboard}&var-service={{ $labels.service }}&viewPanel=8"
      __dashboardUid__ = "forge-central"
      __panelId__      = "8"
    }

    labels = {
      team_name = "forge"
      component = "central"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (stage, service) (
            label_replace(
              label_replace(
                sum_over_time(aws_applicationelb_target_response_time_sum{${local.elb_matcher}}[5m]),
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
          )
          /
          sum by (stage, service) (
            label_replace(
              label_replace(
                sum_over_time(aws_applicationelb_target_response_time_sample_count{${local.elb_matcher}}[5m]),
                "service", "$1", "dimension_TargetGroup", "${local.target_group_regex}"
              ),
              "stage", "$1", "dimension_TargetGroup", "${local.target_group_stage_regex}"
            )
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
          evaluator = { type = "gt", params = [var.central_response_time_threshold_seconds] }
        }]
      })
    }
  }
}

# 300s although the host exporter is scraped once a minute. Nothing in this
# group is time-critical enough to want the extra resolution, and a slower
# interval costs nothing here.
resource "grafana_rule_group" "appliance" {
  name             = "Forge Regions"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  # 40% of the total volume size. The one threshold in this file that was agreed
  # rather than chosen here (FIL-1209).
  #
  # Grouped per machine: a node's machines share appliance, region and node,
  # and filone_machine tells them apart, so a full disk names the machine it
  # is on. An instant query, so no reduce stage.
  #
  # for = 15m is chosen, not specified: a filesystem crossing 40% is not an event
  # that needs a one-minute response.
  #
  # no_data_state was NoData, which meant a dark host exporter raised a
  # DatasourceNoData instance here carrying this rule's own labels, and so a
  # notification about disk space when the subject was the scrape. It is OK now
  # that "Appliance metrics scrape is failing" says that directly and sooner.
  # The two are a pair: this rule is deliberately silent about absent data
  # because another one is not, so do not delete that rule without putting this
  # back.
  rule {
    name           = "Appliance free disk space below 40%"
    condition      = "B"
    for            = "15m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.appliance }}{{ with $labels.filone_machine }} machine {{ . }}{{ end }} has less than 40% free on {{ $labels.mountpoint }}"
      description      = "{{ $labels.node }}{{ with $labels.filone_machine }} machine {{ . }}{{ end }} is below 40% free on {{ $labels.mountpoint }}. Each node's filesystems and their sizes are in infra-nodes' docs/RUNBOOK.md, \"3. The node's host\"."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=8"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "8"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          min by (appliance, region, node, filone_machine, mountpoint) (
            node_filesystem_avail_bytes{${local.filesystem_matcher}}
            / node_filesystem_size_bytes{${local.filesystem_matcher}}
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
          evaluator = { type = "lt", params = [0.4] }
        }]
      })
    }
  }

  # Postgres refusing connections. Seen for real in the 2026-09-24 load test:
  # staging Postgres refused 3,629 connections in 27 minutes, every multipart
  # object's CompleteMultipartUpload failed at least once, and nothing alerted.
  #
  # Postgres reports connection exhaustion in more than one wording and the
  # pattern covers them: "sorry, too many clients already" when max_connections
  # is gone, and "remaining connection slots are reserved ..." when only the
  # superuser reserve is left. The rest of that second sentence differs across
  # major versions, so the pattern stops before the part that varies.
  #
  # The signal is dense while it lasts: a rate that high puts a line in every
  # window. `for` is 5m rather than firing on one line, which is what keeps a
  # deploy out of it -- postgres-init runs and Postgres restarts on every
  # deploy, and a client that reconnects during the gap can see one refusal.
  # Five minutes of continuous refusals is not that.
  #
  # no_data_state is OK for the same reason as the rules above: count_over_time
  # returns a series only for a node that logged the line, so an empty result is
  # the healthy state. An instant query, so no reduce stage.
  rule {
    name           = "Postgres is refusing connections"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Postgres on {{ $labels.node }} ({{ $labels.region }}) is refusing connections"
      description = "Postgres has been out of connection slots for five minutes, so requests that need the database are failing. Ingot's uploads are the first thing to break. Check what is holding connections (`SELECT count(*), state FROM pg_stat_activity GROUP BY state;`) against max_connections, and read the container log: {service_name=\"{{ $labels.service_name }}\"}."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 300
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (appliance, region, node, service_name) (
            count_over_time(
              {${local.postgres_log_matcher}}
                |~ "too many clients already|remaining connection slots are reserved"
              [5m]
            )
          )
        LOGQL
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


  # 5xx as a share of what each site answered, split by host so Piri's traffic
  # and Ingot's are judged apart -- a site serving nothing but errors would
  # otherwise be diluted by a healthy one beside it.
  #
  # The threshold is chosen, not derived: the availability target that would
  # set it is FIL-1242, which has not been written. 5% sits well above the 502s
  # a deploy produces while an upstream restarts, and `for` is 10m so a deploy
  # cannot hold it there.
  #
  # no_data_state is OK. A site with no 5xx at all produces no series on the
  # numerator's side, so the division drops it and an empty result is the
  # healthy state. An instant query, so no reduce stage.
  rule {
    name           = "Appliance 5xx rate too high"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.host }} on {{ $labels.node }} is returning 5xx for more than 5% of requests"
      description      = "Caddy has answered more than one request in twenty with a 5xx for ten minutes. A 502 is Caddy failing to reach the upstream, so check the container is running and healthy; a 500 came from Piri or Ingot itself, so read its log. Split by code and handler: sum by (code, handler) (rate(caddy_http_request_duration_seconds_count{host=\"{{ $labels.host }}\", code=~\"5..\"}[5m]))."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=14"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "14"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            sum by (appliance, region, node, host) (
              rate(caddy_http_request_duration_seconds_count{${local.caddy_matcher}, code=~"5.."}[5m])
            )
            /
            sum by (appliance, region, node, host) (
              rate(caddy_http_request_duration_seconds_count{${local.caddy_matcher}}[5m])
            )
          )
          # Gate on the site actually being used. Overnight a site can serve a
          # handful of requests, where one error is a large share of them; below
          # roughly thirty requests in the window the ratio says nothing. `and`
          # needs both sides to carry the same labels, which is why the grouping
          # repeats here.
          and
          sum by (appliance, region, node, host) (
            rate(caddy_http_request_duration_seconds_count{${local.caddy_matcher}}[5m])
          ) > 0.1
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
          evaluator = { type = "gt", params = [0.05] }
        }]
      })
    }
  }

  # Ingot's local blob storage stays over its own budget. The threshold is the
  # budget itself, local_blob_max_bytes, which each node sets; this rule chooses
  # no number. Every 30s Ingot's sweeper evicts cached bodies, oldest first,
  # down to 90% of the budget, within a 30s time limit (fil-forge/ingot's
  # README, "Local disk"). Usage stays over for one of two reasons, and Ingot
  # logs a different line for each: ingest outruns eviction while evictable
  # bodies remain, as on prod/us-east-2 on 2026-12-17/18, or nothing is left
  # to evict. A full cache fails no upload: Ingot drops a local copy it cannot
  # write and the upload to Piri goes on.
  #
  # A node with no budget publishes 0, which `> 0` drops, so it produces no
  # series and no_data_state = OK keeps it quiet. for = 15m is chosen: a burst
  # of writes can hold the cache over budget for minutes without anything
  # being wrong. An instant query, so no reduce stage.
  rule {
    name           = "Ingot local disk over budget"
    condition      = "B"
    for            = "15m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Ingot on {{ $labels.appliance }} ({{ $labels.node }}) is over its local disk budget"
      description      = "Ingot's cache has held more than local_blob_max_bytes for fifteen minutes. Every 30 seconds Ingot evicts cached bodies, oldest first, down to 90% of the budget, within a 30-second time limit. Ingot's logs say which of two causes holds; each line is logged once per episode, so search from when usage first passed the budget. 'local blob budget pass reached its time limit while still over budget': ingest outruns eviction, and evictable bodies remain. 'local blob storage is over budget with nothing left to evict': what remains is writes in progress, files Ingot could not remove, or orphans younger than local_blob_orphan_age. Uploads do not fail: Ingot drops a local copy it cannot write, and the upload to Piri goes on with the body uncached. On prod/us-east-2 the hard limit is the ZFS quota on data/fil-one/ingot/blobs."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#ingot-local-disk-over-budget"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=17"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "17"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node) (ingot_local_blobs_usage_bytes{${local.ingot_matcher}})
          /
          max by (appliance, region, node) (ingot_local_blobs_budget_bytes{${local.ingot_matcher}} > 0)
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
          evaluator = { type = "gt", params = [1] }
        }]
      })
    }
  }

  # Ingot's stalled uploads are growing. Ingot reports the bytes of bodies whose
  # upload has stalled -- intents still uploading an hour after their last state
  # change. They hold no local disk, and the provider expires an allocation that
  # is never concluded, but nothing clears the intent, so the figure rarely
  # falls. Firing on any stalled byte would therefore fire for good after one
  # failure. Growth is the signal instead: more stalled bytes now than an hour
  # ago means uploads are still failing.
  #
  # The hour is Ingot's own cutoff, not a choice here; the window matches it so
  # one failure shows as growth for about an hour and then resolves. for = 0m
  # because the gauge has already waited that hour. no_data_state is OK: an
  # Ingot without the metric, or without metrics at all, is the container
  # rule's business, not this one's.
  rule {
    name           = "Ingot uploads are stalling"
    condition      = "B"
    for            = "0m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Ingot on {{ $labels.appliance }} ({{ $labels.node }}) has more stalled uploads than an hour ago"
      description      = "Uploads that did not finish are piling up: the upload failed, or it reached the provider and recording that failed. They hold no local disk; Ingot's logs say what failed."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#ingot-uploads-are-stalling"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=18"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "18"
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
        from = 7200
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node) (
            delta(ingot_local_blobs_stalled_bytes{${local.ingot_matcher}}[1h])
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

  # Alloy tried to scrape an exporter and failed. Worth its own rule because the
  # panels built on each scrape read *no data* rather than zero when it is dark,
  # and a panel reading no errors looks much like one reading none.
  #
  # == bool 0 rather than == 0, which would keep the series and leave its value
  # at 0 -- the threshold stage below is `gt 0`, so the filter form would never
  # fire. The bool form scores every target instead, 1 for a failed scrape and 0
  # for a good one, which also means recovery is a value falling rather than a
  # series vanishing.
  #
  # No absence branch: a node that has gone away stops producing `up` at all, so
  # this rule falls silent and "Appliance has stopped reporting" is the one that
  # fires. That deduplicates node death and nothing else, and the common case is
  # worth being plain about rather than claiming more. The deploy stamp is a
  # textfile-collector gauge on this same host exporter, so a wedged exporter on
  # a live box takes the stamp with it: this fires at about eight minutes
  # naming the exporter, and "Appliance has stopped reporting" follows at about
  # nine. Naming the exporter is worth the near-duplicate; a quieter rule here
  # would only mean learning it later and worse.
  rule {
    name           = "Appliance metrics scrape is failing"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "{{ $labels.service_name }} is not answering Alloy on {{ $labels.node }}"
      description      = "Alloy reached this exporter and got nothing back, so every panel built on it reads no data rather than zero. The host scrape carries CPU, memory, disk and the reconcile age; the Caddy scrape carries the request and error panels, and Caddy failing to answer here may mean the public surface is down with it."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=3"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "3"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{service_name}}"
        expr         = <<-PROMQL
          max by (appliance, node, region, service_name) (
            up{${local.scrape_matcher}} == bool 0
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

  # The labelling convention, alerted on rather than written down.
  #
  # Every other appliance rule groups by `node`, so a scrape arriving without
  # it lands in a group apart from the labelled ones and joins to nothing that
  # has it. This rule is the exception: it selects node="" to find those
  # scrapes. All three scrapes set it: the host and Caddy each through a
  # relabel component, and the cAdvisor scrape through the static rules its own
  # relabel component adds, since `up` carries none of the Compose labels the
  # rest of those rules read. No node value names a machine today, but that is
  # a separate problem from the label going missing, and not the one this rule
  # is about. The labelling is a convention living in a config outside these
  # repositories, and conventions in prose get dropped when the config is
  # re-implemented -- which it will be, at the next box and again if the
  # appliance ever runs its own Alloy.
  #
  # So this fires while the convention is broken, and goes quiet when it is
  # kept. Prometheus reads an absent label as empty, so node="" selects exactly
  # the series missing one. `count` rather than the value, because `up` is 1 for
  # a healthy scrape and the signal here is that the series exists at all.
  #
  # What it cannot see: a scrape that drops `node` *and* has neither
  # job="cadvisor" nor an appliance service_name is indistinguishable from the
  # host's other workloads, and nothing can catch that.
  #
  # No dashboard link, because no panel shows label health. The fix is in the
  # staging section of infra-nodes docs/RUNBOOK.md, which specifies the labels
  # each scrape has to set.
  rule {
    name           = "Appliance telemetry is missing its node label"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "{{ $labels.appliance }} is shipping telemetry with no node label"
      description = "A scrape on this appliance is arriving without the node label the other appliance rules group by. While that is true, anything reading these series can only work at region granularity, so a second box in the region would be invisible behind the first. Set node and region on the scrape in the host's Alloy config, as the staging section of infra-nodes docs/RUNBOOK.md specifies."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}} {{job}}{{service_name}}"
        expr         = <<-PROMQL
          count by (appliance, job, service_name) (
            up{appliance=~"(${local.stages})-.*", node="", job="cadvisor"}
            or
            up{appliance=~"(${local.stages})-.*", node="", ${local.scrape_matcher}}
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

  # The rules below read gauges Piri exports from its PDP pipeline, and follow
  # the alerts piri's docs/content/operator-guide/monitoring.md ("PDP Proving
  # Health") sets out: one failure for each rule to alert on. They are grouped by
  # node as well as region for the reason the disk rule gives, and by proof set
  # where the failure is a proof set's. Filecoin epochs are thirty seconds,
  # which is where every 30 below comes from.
  #
  # They also group by instance, and their summaries name the Piri by it, so an
  # alert says which Piri to open even when it names a proof set. A node can
  # run several Piris, each reporting instance <node>/piri-<n>, and grouping by
  # node alone would let one healthy Piri hide another's stall, or leave the
  # alert unable to say which Piri it means. A Piri that reports another
  # instance is grouped by that.
  # Its DID, which it reports until an image with fil-forge/piri#173 reaches the
  # node, is still one series per Piri. The node name, where Alloy overwrites
  # instance, merges the node's Piris into one series, as before. The CommP and
  # Postgres pool rules further down group by instance for the same reason.
  #
  # The gauges are what Curio has recorded in its database, except
  # piri_pdp_proofset_last_proven_epoch, which Piri reads from PDPVerifier.
  # "Proving is failing" uses it, so it alone confirms that proofs land; the
  # others would miss a proof Curio sent that then failed on chain, or a Prove
  # task that woke after its challenge window had closed, which Curio records
  # as successful task runs.
  #
  # Severities follow docs/observability.md: a rule pages (critical) when
  # waiting until the next day could make a loss permanent, and is a warning
  # when the loss is a delay that stops once the cause is fixed, about one
  # proving period's payment a day. Three page: both chain-head rules, because
  # Piri gives up adding pieces after a few hours without a head (FIL-1508),
  # and "proving is failing", because every period without a proof records a
  # fault on chain. The other three are warnings, for the reasons each gives. Each rule's
  # description says how soon to act, and its runbook_url links to the rule's
  # section of infra-nodes' RUNBOOK.
  #
  # One cause can raise more than one of these over time: a head that stays
  # stuck is first "chain head is stale", then "proving period has not
  # advanced", then "Prove task has not run". Each names the failure as it has
  # become by then.
  #
  # They replace the earlier Loki rule on Piri's "no notifications received"
  # resubscribe line, which watched for a stuck head before Piri exported one.
  # Running both would page twice for the same stuck Lotus.

  # The timestamp of the last tipset Piri's chain scheduler applied, against the
  # wall clock: Lotus stalled or unreachable, or Piri's subscription to it
  # stuck. Piri cannot schedule or submit proofs without a moving head.
  #
  # Critical: uploads and reads carry on, but Piri cannot add pieces on chain
  # without a head either, and AddRoots gives up on each batch after about 3.5
  # hours of retries (6.9 if Lotus answers but is stale), leaving it stranded
  # until it is freed by hand (FIL-1508). Once that is fixed, this can be a
  # warning: everything else catches up when the head moves.
  #
  # Five minutes is ten tipsets, but a run of null rounds can leave that long
  # between tipsets, and a slow chain scheduler handler that runs before the
  # head is recorded can delay it. `for` is 5m, the shortest non-zero pending
  # period a group evaluated every five minutes can give, so the head must stay
  # stale across two evaluations, about ten minutes in all, before it fires.
  #
  # no_data_state is OK: a Piri that has not seen a head since it started, or
  # one that exports no chain gauges at all, has no series here. The first is
  # the next rule's job; the second is a Piri older than these metrics.
  rule {
    name           = "Piri's chain head is stale"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} has not seen a new chain head for more than five minutes"
      description = "The last tipset Piri's chain scheduler applied is more than five minutes old. Filecoin produces one every thirty seconds, so the Lotus it reads the chain from is stalled, out of sync or unreachable, or Piri's subscription to it is stuck, and Piri cannot schedule or submit proofs. Check the sync status of that Lotus (`lotus sync wait` or `lotus chain head` on the host that owns it) and run `piri status` in the Piri container. Act within about three hours: after that, Piri gives up on the pieces it was adding to its data set until they are freed by hand, as the runbook describes."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piris-chain-head-is-stale"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          time() - max by (appliance, region, node, instance) (
            piri_chain_head_timestamp_seconds{${local.piri_metric_matcher}}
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
          evaluator = { type = "gt", params = [300] }
        }]
      })
    }
  }

  # Piri is reporting but its chain scheduler has never applied a head. The head
  # gauges appear only once the first tipset arrives after start-up, which with
  # a working Lotus is within seconds, so a Piri that restarted against a Lotus
  # it cannot reach has no head series at all and the rule above never sees it.
  #
  # target_info is the evidence Piri is up: it carries the same job and
  # appliance, region and node labels as every other Piri series, so the same
  # matcher applies to it. On its own it would also match every Piri too old to
  # export the head. So the node must also export
  # piri_pdp_proofsets_unrecoverable, which Piri reads from its database on
  # every collection, proof sets or none, and which does not depend on the
  # chain: it shows the running Piri has these metrics, and so that the missing
  # head means something.
  #
  # Five-minute windows are ten of Piri's thirty-second pushes. `for` is 10m, so
  # a restart that takes a moment to reach Lotus does not fire. Critical, for
  # the reason "chain head is stale" is: with no head, AddRoots gives up on its
  # batches after a few hours (FIL-1508). None of the proving rules below can
  # fire for a node with no head either, since they compare against it or wait
  # on a proving send that never happens.
  #
  # no_data_state is OK, and not NoData, even though "no head" is what the rule
  # is about: the `unless` is what finds the missing head, so the result is
  # empty on every healthy node, and NoData would page for the whole fleet. It
  # also means a Piri that has stopped reporting entirely, target_info and all,
  # is not caught here; nothing in this file watches for that yet.
  rule {
    name           = "Piri is reporting but has no chain head"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} is running but has not seen a chain head"
      description = "Piri is exporting metrics but its chain scheduler has not applied a single tipset since it started, so it cannot schedule or submit proofs. Usually the Lotus it reads the chain from is unreachable or was down when Piri started. Check that Lotus is up and synced (`lotus sync wait` or `lotus chain head` on the host that owns it), that Piri's Lotus endpoint and token are right, and run `piri status` in the Piri container. Act within about three hours: after that, Piri gives up on the pieces it was adding to its data set until they are freed by hand, as the runbook describes."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-is-reporting-but-has-no-chain-head"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            present_over_time(target_info{${local.piri_metric_matcher}}[5m])
          )
          and on (appliance, region, node, instance)
          max by (appliance, region, node, instance) (
            present_over_time(piri_pdp_proofsets_unrecoverable{${local.piri_metric_matcher}}[5m])
          )
          unless on (appliance, region, node, instance)
          max by (appliance, region, node, instance) (
            present_over_time(piri_chain_head_timestamp_seconds{${local.piri_metric_matcher}}[5m])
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

  # A proof set whose challenge window, as Curio recorded it, has closed without
  # Curio scheduling the next proving period. The value is epochs past the
  # window's close. The current epoch is
  # the last head plus the wall-clock time since it, so this still fires when
  # the head itself is stale.
  #
  # It catches proving-period scheduling that has stopped: a stuck head, or the
  # task engine not running. It does not catch a missed proof. Curio schedules
  # the next period as soon as the window closes (tasks/pdpv0/task_next_pp.go),
  # whether or not this period's proof landed, and moves the challenge epoch on
  # when it sends that transaction rather than when it lands.
  #
  # A warning: a stall loses about one proving period's payment a day and
  # nothing more, since Curio takes the next window from the contract once
  # scheduling runs again. Its causes that can lose more mostly page on their
  # own: a stuck head as "chain head is stale", proofs that stop landing as
  # "proving is failing". The exception is a cause that also makes AddRoots
  # fail with the head still moving, such as an empty wallet: AddRoots strands
  # its batches after about 3.5 hours (FIL-1508), and nothing here pages for
  # that.
  #
  # A healthy proof set is past its window for a minute or two each period,
  # until the scheduling task runs and Piri's next push reports it. `for` is 5m,
  # the shortest non-zero pending period a five-minute group gives: two
  # evaluations in a row cannot both land in that.
  #
  # no_data_state is OK: a node with no proof sets, or a proof set with proving
  # disabled or marked unrecoverable, has no schedule series.
  rule {
    name           = "Piri's proving period has not advanced"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Proof set {{ $labels.proof_set }} on Piri {{ $labels.instance }} has not had its next proving period scheduled"
      description = "The proof set's challenge window has closed and Piri has not scheduled its next proving period, so proving for it has stopped. Usually the chain head has stopped moving or Piri's PDP task engine is not running. Check that the owner wallet has FIL, that the Lotus Piri reads the chain from is synced, run `piri status`, and read the proof set's state with `piri client pdp proofset state` in the Piri container; the PDPv0_ProvPeriod task logs say whether scheduling ran. Act within a day: each day costs that proving period's payment. If the wallet is empty, Piri's pending piece additions may already have stranded, about 3.5 hours after they began failing; the runbook says how to free them."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piris-proving-period-has-not-advanced"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            (
                max by (appliance, region, node, instance) (piri_chain_head_epoch{${local.piri_metric_matcher}})
              + (time() - max by (appliance, region, node, instance) (piri_chain_head_timestamp_seconds{${local.piri_metric_matcher}})) / 30
            )
            - on (appliance, region, node, instance) group_right()
            max by (appliance, region, node, instance, proof_set) (
                piri_pdp_proofset_next_challenge_epoch{${local.piri_metric_matcher}}
              + piri_pdp_proofset_challenge_window_epochs{${local.piri_metric_matcher}}
            )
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

  # A proof set with a scheduled challenge has not had a proof accepted on
  # chain for longer than its proving period plus its challenge window. The
  # value is epochs past that. piri_pdp_proofset_last_proven_epoch is what
  # Piri reads from PDPVerifier (getDataSetLastProvenEpoch), so it is the
  # proof that landed, not the one Curio sent; the current epoch is the last
  # head plus the wall-clock time since it, as in the rule above.
  #
  # It watches the outcome, so it catches every reason proofs stop landing: a
  # rejected proof, a proof Curio cannot build (FIL-1449's "no subpiece
  # found"), a proof that failed on chain, a stopped task engine, a stuck
  # deletion drain. It needs the schedule series, which Piri reports only while
  # a challenge is scheduled, because before its first proof a set's last
  # proven epoch is the epoch it was created.
  #
  # Critical: every proving period that passes without a proof records a fault
  # against the provider on chain, for data it holds. `for` is 5m; the proving
  # period and its window are the grace.
  #
  # A scheduled set with no last-proven series, because Piri could not read it
  # from the chain, fires too (the `or` branch, valued 1), so a failing read
  # cannot hide a stall. `for` covers a read that fails once and recovers.
  #
  # no_data_state is OK: a node with no scheduled proof set has no series.
  rule {
    name           = "Piri proving is failing"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Proof set {{ $labels.proof_set }} on Piri {{ $labels.instance }} has not had a proof accepted on chain for over a proving period, or Piri cannot read when it last did"
      description = "PDPVerifier has not accepted a proof for this proof set for longer than its proving period plus its challenge window, so the contract is recording faults against the provider for data it holds; or Piri has been unable to read the proof set's last proven epoch from PDPVerifier, so the stall cannot be ruled out (the Piri logs say \"reading proof set's last proven epoch\"). Check the Piri container's logs for the PDPv0_Prove and PDPv0_ProvPeriod tasks and their errors (a rejected proof, \"no subpiece found\", a stuck deletion drain), and check the proof set with `piri client pdp proofset state`. Act now: each further proving period records another fault."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-proving-is-failing"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            (
                max by (appliance, region, node, instance) (piri_chain_head_epoch{${local.piri_metric_matcher}})
              + (time() - max by (appliance, region, node, instance) (piri_chain_head_timestamp_seconds{${local.piri_metric_matcher}})) / 30
            )
            - on (appliance, region, node, instance) group_right()
            max by (appliance, region, node, instance, proof_set) (
              piri_pdp_proofset_last_proven_epoch{${local.piri_metric_matcher}}
            )
          )
          - on (appliance, region, node, instance, proof_set)
          max by (appliance, region, node, instance, proof_set) (
              piri_pdp_proofset_proving_period_epochs{${local.piri_metric_matcher}}
            + piri_pdp_proofset_challenge_window_epochs{${local.piri_metric_matcher}}
          )
          or
          (
            0 * max by (appliance, region, node, instance, proof_set) (
              piri_pdp_proofset_proving_period_epochs{${local.piri_metric_matcher}}
            )
            unless on (appliance, region, node, instance, proof_set)
            piri_pdp_proofset_last_proven_epoch{${local.piri_metric_matcher}}
          ) + 1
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

  # Curio has given up proving a proof set after an unrecoverable failure.
  # Piri stops reporting that set's own series and counts it in
  # piri_pdp_proofsets_unrecoverable instead, per Piri.
  #
  # The count does not go down on its own: Piri does not run Curio's data set
  # deletion, so the row stays until someone removes it by hand. A rule on the
  # level would fire forever after the first one, so this fires on a rise, for
  # about an hour per newly unrecoverable set. `for` is 0m: the hour window is
  # the debounce. Two things follow from reading a rise:
  #
  #   - A set that was already unrecoverable when a Piri with this metric first
  #     reported is never alerted on; graph the gauge to see the current state.
  #   - `increase` reads any drop as a counter reset, so removing one row by
  #     hand while others remain fires once, for an hour.
  #
  # no_data_state is OK: Piri reports the count, zero included, on every
  # collection, so an empty result is a Piri older than the metric, and a
  # healthy Piri evaluates to zero.
  #
  # A warning, not critical: by the time it fires there is nothing urgent left
  # to do. Curio gives up on a set only when FWSS reports its payment has ended
  # or been terminated, or the set no longer exists on chain
  # (tasks/pdpv0/failure_handling.go), so there is no revenue left to lose. This departs from the
  # Critical the piri docs' table recommends for this condition, for that
  # reason.
  rule {
    name           = "Piri proof set is unrecoverable"
    condition      = "B"
    for            = "0m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} has stopped proving a proof set after an unrecoverable failure"
      description = "Curio, inside Piri, has marked a proof set unrecoverable in the last hour and will not prove it again, so its data is no longer being proved on chain. Check the Piri container's logs for why Curio gave up on it, and check each proof set with `piri client pdp proofset state`. Piri does not delete the proof set, so it stays counted until it is dealt with by hand. Act within a day: the loss has already happened."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-proof-set-is-unrecoverable"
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
        from = 3600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            increase(piri_pdp_proofsets_unrecoverable{${local.piri_metric_matcher}}[1h])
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

  # The backstop: no PDPv0_Prove run has finished on a Piri in one and a half
  # proving periods. The value is the time since the last one in proving
  # periods, so the threshold is 1.5.
  #
  # The gauge is the last run that finished without a retryable error, not the
  # last proof that landed. It includes runs that woke too late, found proving
  # disabled or had their proof rejected, so it says the task engine is running
  # Prove, not that proofs are landing; "proving is failing" covers that. What
  # it adds is a Prove task that keeps failing with a retryable error, or never
  # runs, while scheduling carries on, which nothing else here sees.
  #
  # Per Piri, not per proof set: with several proof sets, proving one keeps it
  # quiet. The period is the longest seen over a day, which bridges a missed
  # collection. A Piri whose last proof set is disabled or unrecoverable loses
  # the period series within the day, which is before the threshold while 1.5
  # proving periods is longer than a day, as with mainnet's 2880 epochs; then
  # this lapses rather than repeat the unrecoverable alert.
  #
  # A warning: by the time it fires at least one period's proof is missed, but
  # nothing is lost for good while it holds, and proving resumes once the cause
  # is fixed. The causes that can lose more mostly page on their own, as
  # "proving is failing" and "chain head is stale", except the AddRoots case
  # described under "proving period has not advanced". This departs from the
  # Critical the piri docs recommend, for that reason. `for` is 10m. The
  # threshold is the grace; this only confirms it.
  #
  # no_data_state is OK: a Piri that has never finished a Prove run, or has had
  # no scheduled proof set in a day, has no series.
  #
  # Paused until Piri's Curio dependency parses PiecesAddedV2 events
  # (FIL-1222). Until then Piri never records the pieces it adds, every Prove
  # run fails with "no subpiece found", and this rule would keep firing for
  # that known bug. The pull request that deploys the fix removes
  # is_paused.
  rule {
    name           = "Piri's Prove task has not run in 1.5 proving periods"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"
    is_paused      = true

    annotations = {
      summary     = "Piri {{ $labels.instance }} has not finished a Prove task run in 1.5 proving periods"
      description = "No PDPv0_Prove task run has finished on this Piri for more than one and a half proving periods, so Piri is not sending proofs and its proof sets are missing their proving periods. Check that the owner wallet has FIL, that the Lotus Piri reads the chain from is synced, run `piri status`, and check each proof set with `piri client pdp proofset state` in the Piri container; the PDPv0_Prove task logs say why it is not finishing. Act within a day: each further day costs another period's payment. If the wallet is empty, Piri's pending piece additions have probably stranded, about 3.5 hours after they began failing; the runbook says how to free them."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piris-prove-task-has-not-run-in-15-proving-periods"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            time() - max by (appliance, region, node, instance) (
              piri_pdp_task_last_success_timestamp_seconds{${local.piri_metric_matcher}, task_name="PDPv0_Prove"}
            )
          )
          / on (appliance, region, node, instance)
          (
            30 * max by (appliance, region, node, instance) (
              max_over_time(piri_pdp_proofset_proving_period_epochs{${local.piri_metric_matcher}}[1d])
            )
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
          evaluator = { type = "gt", params = [1.5] }
        }]
      })
    }
  }

  # The reconcile timer has stopped but the box stays up. This is the common
  # failure, and absence misses it completely: deploy_last_success_timestamp is
  # a textfile-collector gauge (infra-nodes scripts/host/lib.sh), so
  # node_exporter re-exports it from the stamp file on every scrape whether or
  # not the timer ran. The series stays present and only its *value* goes stale,
  # so "Appliance has stopped reporting" never fires. The age is the signal, and
  # it is the repository's own documented one -- infra-nodes
  # docs/observability.md gives `time() -
  # deploy_last_success_timestamp{project="reconcile"} > 15 * 60`, and the
  # Regions dashboard's "Time since last deploy" panel draws exactly that
  # against a 15-minute threshold line.
  #
  # The two rules do not overlap: this one needs the series present, "Appliance
  # has stopped reporting" needs it absent. Recovery is a no-data event here
  # too, since a fresh stamp fails the `> 900` filter, so no_data_state = OK is
  # again what clears it.
  #
  # An instant query, so no reduce stage.
  #
  # A warning, not critical: the node keeps serving what it already runs, and
  # what it misses is deploys, which can wait for working hours.
  #
  # Last in the group, away from its pair, so that adding it moved no other
  # rule: the provider keeps a rule's uid by its position in the list, and a
  # rule inserted mid-group would hand each later rule its predecessor's uid.
  rule {
    name           = "Appliance has stopped reconciling"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "{{ $labels.region }} ({{ $labels.node }}) machine {{ $labels.filone_machine }} has stopped reconciling"
      description      = "The node is still reporting, but its reconcile stamp is more than fifteen minutes old. The timer runs every five, so the node has stopped applying deploys: it keeps serving what it already runs, and new releases and config do not reach it."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=13"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "13"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}"
        expr         = <<-PROMQL
          max by (node, region, appliance, filone_machine) (
            time() - deploy_last_success_timestamp{project="reconcile", ${local.appliance_matcher}}
          ) > 900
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

  # Ingot's multipart acceptance queue is stuck. Ingot accepts a multipart
  # upload's parts in the background while the client is still uploading, and
  # reports how long the oldest part still waiting for that has waited
  # (fil-forge/ingot's README, "Multipart"). A part is normally accepted within
  # seconds, so ten minutes means the acceptor is failing or not running:
  # CompleteMultipartUpload then answers OperationAborted, which the AWS CLI
  # treats as a failed upload. The failed-pass rate on the same panel says
  # which.
  #
  # Ingot measures the age every 30s and the gauge already carries how long the
  # part has waited, so for = 5m only rides out one slow sweep. no_data_state is
  # OK: an Ingot without the metric, or without metrics at all, is the
  # container rule's business, not this one's.
  rule {
    name           = "Ingot multipart acceptance is stuck"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Ingot on {{ $labels.appliance }} ({{ $labels.node }}) has a multipart part waiting over 10 minutes for acceptance"
      description      = "The oldest part waiting for acceptance has waited over 10 minutes. CompleteMultipartUpload answers OperationAborted for an upload with such a part, which the AWS CLI treats as a failed upload. Failing acceptor passes point at the upload service or the storage provider; Ingot's logs ('multipart accept pass failed') say what failed."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#ingot-multipart-acceptance-is-stuck"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=26"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "26"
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
        from = 900
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node) (
            ingot_multipart_parked_age_seconds{${local.ingot_matcher}}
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
          evaluator = { type = "gt", params = [600] }
        }]
      })
    }
  }

  # Piri holds each accepted blob for pdp.aggregation.commp.delay before a
  # CommP task may claim it, so a blob deleted soon after upload costs no
  # CommP and no on-chain root. Once past the delay a blob is claimed by the
  # task engine's next poll, seconds later, while one of the node's
  # pdp.aggregation.commp.max_tasks CommP slots is free, so outside upload
  # bursts the age of the oldest due blob stays near zero. Ten minutes past
  # due is the task engine down, every poll finding other work first, or
  # CommP running at its max_tasks cap for ten minutes during a long upload
  # burst. The last one drains once the burst ends; "Piri CommP is not
  # keeping up" covers a cap too low to drain. The blob stays retrievable,
  # and nothing is lost while it waits: a warning. `for` is 10m on top of the
  # threshold's ten minutes, so a single slow poll does not page.
  #
  # Grouped by instance as well as node, like the Piri-wide proving rules: each
  # Piri on a node has its own task engine, and one stalled Piri gets an alert
  # of its own.
  #
  # no_data_state is OK: a Piri with nothing due has no series worth
  # alerting on, and "Appliance has stopped reporting" covers a silent node.
  rule {
    name           = "Piri CommP claims have stalled"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Piri {{ $labels.instance }} has blobs past the CommP delay that no CommP task has claimed for over 10 minutes"
      description      = "Accepted blobs are past pdp.aggregation.commp.delay and no PDPCommP task is picking them up, so they are not entering aggregation or being proven. The task engine claims due blobs on every poll while a CommP slot is free. First compare piri_pdp_commp_claimed_blobs with piri_pdp_commp_max_tasks on the CommP tasks panel: if CommP is at its cap during an upload burst, this is a backlog, and piri_pdp_commp_claimed_blobs_oldest_seconds should fall after the burst ends; if it keeps growing, raise pdp.aggregation.commp.max_tasks or the container's CPU limit. If CommP is below its cap, check that Piri's harmonytask engine is running and not saturated: `piri status` in the Piri container, and the PDPCommP task's logs. Setting the delay to 0 does not help either way."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-commp-claims-have-stalled"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=28"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "28"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            piri_pdp_commp_due_blobs_oldest_seconds{${local.piri_metric_matcher}}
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
          evaluator = { type = "gt", params = [600] }
        }]
      })
    }
  }

  # Every PDP task and every blob/accept on a Piri shares one Postgres pool,
  # sized by pool_max_conns on its Postgres URL. pgx counts the acquires that
  # had to wait because no connection was free; this is their share of all
  # acquires over 15 minutes. Waits during a burst are expected, so require
  # this rolling share to stay above a tenth for 30 minutes before warning
  # about accepts and PDP tasks queueing for connections and slowing each
  # other down. A bigger pool_max_conns helps only when Piri's CPU is not the
  # limit; infra-nodes' runbook section for this alert shows how to tell. A
  # bigger pool also comes out of what Postgres's max_connections leaves for
  # the other services on the host.
  #
  # Grouped by instance as well as node, like the Piri-wide proving rules: each
  # Piri has its own pool, and summing a node's Piris together would let two
  # idle pools dilute a saturated one below the threshold.
  #
  # no_data_state is OK: a Piri with no acquires in the window divides zero by
  # zero, and the NaN never crosses the threshold; a Piri with no pool counters
  # at all produces no series, and "Appliance has stopped reporting" covers a
  # silent node.
  rule {
    name           = "Piri Postgres pool is saturated"
    condition      = "B"
    for            = "30m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Piri {{ $labels.instance }} has had a 15-minute rolling Postgres acquire wait share above 10% for 30 minutes"
      description      = "blob/accept and the PDP tasks are queueing for connections from Piri's PDP Postgres pool, so each slows the other down and an accept can time out waiting. Compare Piri's CPU with its limit first: if the waits rise and fall with CPU near the limit, CPU is the bottleneck and a bigger pool will not help; the runbook section says what to do then. If the waits stay high while Piri is well below its limit, raise pool_max_conns on the Piri's Postgres URL in infra-nodes, keeping the Piris' pools plus Ingot's within Postgres's max_connections, and redeploy, which re-runs init so the new URL reaches the node. The mean wait panel beside this one says how long the queueing is costing."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-postgres-pool-is-saturated"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=31"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "31"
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
        from = 900
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node, instance) (
            rate(piri_pdp_db_pool_acquires_waited_total{${local.piri_metric_matcher}}[15m])
          )
          /
          sum by (appliance, region, node, instance) (
            rate(piri_pdp_db_pool_acquires_total{${local.piri_metric_matcher}}[15m])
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
          evaluator = { type = "gt", params = [0.1] }
        }]
      })
    }
  }

  # Ingot drops revoked keys from its authorization caches by streaming Swarf's
  # revocation firehose. Once connected, the Swarf client reconnects a dropped
  # stream without reporting it, so a stalled feed leaves no error line, and a
  # revoked key keeps working on the node until its cache entry expires
  # (infra-nodes docs/observability.md, Ingot).
  #
  # The signal is Hilt publishing revocations while an Ingot processes none.
  # Hilt logs "published revocation" for each one and Ingot logs "revocation:
  # record processed" for each record it reads. The counts are not compared:
  # the firehose is shared, so Ingot also reads records Hilt did not publish.
  # The query returns, for each Ingot that processed nothing in the last 15
  # minutes, its stage's Hilt count, and nothing when Hilt published none.
  #
  # Ingot is often silent for hours, so the set of nodes to judge comes from a
  # day of its logs. An Ingot that logged nothing all day is out of sight here;
  # "Appliance container is not running" covers one that has stopped. The stage
  # is cut from the appliance label, <stage>-<region>, to join on Hilt's
  # environment label.
  #
  # Both sides are counted by the time each line was written, not when it
  # reached Loki, so Hilt's CloudWatch delay does not split one revocation
  # across windows. `for` = 10m asks for two evaluations in a row.
  #
  # no_data_state is OK: an empty result is the healthy state. An instant
  # query, so no reduce stage.
  rule {
    name           = "Ingot is not receiving revocations"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Ingot on {{ $labels.node }} ({{ $labels.region }}) processed no revocations while Hilt published {{ $values.A.Value }}"
      description = "Hilt has published revocations in the last 15 minutes and this node's Ingot has processed none, so bucket policy changes and key deletions are not reaching its authorization caches and a revoked key keeps working until its cache entry expires. Check that Ingot's config has revocation_service_url and revocation_service_did set, that the node can reach its stage's Swarf (revoke.<stage>.fil-forge.com), and Ingot's log for \"revocation: stream error\". Restarting Ingot reconnects the stream and resumes it from its stored cursor."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/observability.md#ingot"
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
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 86400
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          label_replace(
            sum by (appliance, region, node) (
              count_over_time({${local.ingot_log_matcher}} [1d])
            ) * 0
              unless on (appliance, region, node)
            sum by (appliance, region, node) (
              count_over_time({${local.ingot_log_matcher}} |= "revocation: record processed" [15m])
            ),
            "environment", "$1", "appliance", "([^-]+)-.*"
          )
            + on (environment) group_left ()
          sum by (environment) (
            count_over_time({${local.hilt_log_matcher}} |= "published revocation" [15m])
          )
        LOGQL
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

  # Ingot journals each commit's new catalog blocks in Postgres until the log
  # segment holding them ships to Forge, so a copy of the database holds the
  # catalog that exists nowhere but the host's disk (fil-forge/ingot's
  # logstore/README.md). Segments seal within seconds and ship right after, so
  # the oldest journaled block is normally seconds old. A ship is a
  # queue-bucket.ship task. One that fails is retried with a backoff that
  # doubles from a second to five minutes, until it lands, so half an hour
  # means shipping is failing, not slow. A ship that finds no authority is
  # the exception: Ingot fails that task for good, and the bucket's next
  # write queues it again. Nothing is lost while a segment waits, since its
  # blocks are on disk and in Postgres: a warning. The age is measured, not
  # inferred from a rate, so for = 5m only
  # rides out a slow scrape.
  #
  # A restart is the wrong way to retry. Ingot signs a ship with authority it
  # keeps in memory from the bucket's recent writes, and a restart clears it, so
  # an idle bucket's segments then wait for its next write. After an outage
  # longer than that authority's hour, every idle bucket with a backlog waits
  # the same way, so the alert can outlast its cause by days with nothing to do.
  # A bucket that gets no further write, such as one a test run left behind,
  # holds the alert until it is deleted: DeleteBucket drops its journal rows.
  # If that ever matters, the fix is in hilt, which holds the tenant's keys and
  # could mint Ingot a narrow ship-only delegation when it has none; it has no
  # endpoint for that yet. A restart is the remedy for two cases. One is a
  # segment whose file is gone from disk: its blocks are safe in the journal,
  # and at startup Ingot rebuilds the segment from them (FIL-1601) before it
  # retires or deletes the lost row. The other is a ship that hangs (its HTTP
  # clients set no timeout), which holds the bucket's ship task and logs
  # nothing. Either way the bucket then waits for its next write, like
  # any idle bucket after a restart, and a rebuilt segment keeps its blocks'
  # journal age, so the alert stays until that write. One case needs Ingot's
  # maintainers: a ship that fails on its own every time. An Ingot configured
  # with catalog_plane.ship false never ships, so the rule never clears there;
  # no deployed node sets it. A bucket whose DeleteBucket failed partway also
  # stops shipping, until the client retries the delete or writes to it again,
  # but the delete dropped its journal rows when it emptied the bucket's root,
  # so it neither holds the gauge nor appears in the runbook's query.
  #
  # A ship that succeeds logs nothing, and one task ships a bucket's whole
  # backlog, so a draining backlog and a hung ship both log nothing. The
  # runbook tells them apart by progress: whether the bucket's oldest seq
  # moves on.
  #
  # The task runner logs a ship's failures ('task will be retried', 'task
  # failed') with the bucket's name only inside the error text, and the log's
  # own lines ('logstore: tick seal') carry it as a `bucket` field, so the
  # runbook's query filters on the name as text. A ship without authority
  # logs one 'task failed' line when it gives up, which can be as old as the
  # bucket's oldest block, so the runbook reads the log back that far.
  #
  # The gauge is the oldest block across every bucket, and several buckets can
  # be stuck at once for different reasons, so the runbook lists every bucket
  # with unshipped segments from Postgres and works through each with that
  # bucket's own log lines. The query reads only the journal, so it can't
  # show a lost file, and an idle bucket's log shows only 'no ship
  # authority', which the ship checks before it opens the file. So the
  # runbook's first case looks for each unshipped segment's file on disk.
  #
  # Staging's limit is 72 hours, where every other stage's is 30 minutes.
  # fil-one's e2e suites run there daily, and the tenant-disable suite revokes
  # its keys' grants seconds after writing to a bucket it reuses, so that
  # bucket's newest segment waits for the next day's run to ship it. 72 hours
  # covers a weekend of broken runs. The limit is applied in the query, which
  # keeps only the series over their stage's limit, so the threshold below
  # fires on any series at all.
  #
  # no_data_state is OK, as for the multipart rule: an Ingot without the
  # metric is the container rule's business. It also covers the query
  # returning nothing because no node is over its limit.
  rule {
    name           = "Ingot catalog shipping has stalled"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Ingot on {{ $labels.appliance }} ({{ $labels.node }}) has catalog blocks waiting over {{ if match \"staging-.*\" $labels.appliance }}72 hours{{ else }}30 minutes{{ end }} to ship to Forge"
      description      = "The oldest catalog block journaled in Postgres has waited longer than the stage's limit (30 minutes; 72 hours in staging, where fil-one's daily e2e runs leave a segment waiting for the next run) for its log segment to ship to Forge. Nothing is lost. Ingot retries a failed ship on its own, backing off to every five minutes, except in 2). Don't restart it to retry: that drops the ship authority Ingot holds in memory, and idle buckets then wait for their next write. List each bucket with unshipped segments on the box with `docker exec -it filone-platform-postgres-1 psql -U admin -d ingot -c 'SELECT bucket, min(seq) AS oldest_seq, now() - min(created_at) AS age, array_agg(DISTINCT seq ORDER BY seq) AS seqs FROM ingot.catalog_journal GROUP BY 1 ORDER BY age DESC'`. Work through every bucket whose age is over the limit (one bucket in 2) can hide another's problem), reading its lines in `{service_name=\"appliance-{{ $labels.appliance }}-ingot\", node=\"{{ $labels.node }}\"} |= \"logstore:\" |= \"<bucket>\"` over a time range that goes back as far as the bucket's age: a failure can be logged once, when the oldest block was written. A ship's failures are the task runner's 'task will be retried' and 'task failed' lines, which name the bucket only in their error text. 'uploader: index publication failed' lines, and 'blob add failed' lines with `publishShardIndex` in their stack trace, come after a ship that succeeded and are unrelated to a stall. Take the first case that fits. 1) A segment file is gone: `docker exec filone-ingot ls /data/segments/<bucket>/catalog` doesn't list a file for every seq in the bucket's seqs (`printf 'seg-%020d.car' <seq>` gives the name), or a 'task will be retried' or 'logstore: tick seal' line says 'no such file or directory' for a `.car` file. Its blocks are safe in the journal. `docker restart filone-ingot`, but not while another bucket's oldest_seq is moving, for the reason 6) gives; at startup Ingot rebuilds the segment from the journal. The bucket then ships as in 2), at its next write, and the alert stays until then, so don't restart again. 2) 'no ship authority' or 'no /blob/add authority': the bucket's authority lapsed (an hour after its last write, or at a restart) or was revoked. Ingot gives that ship up, logging one 'task failed' line, and the bucket's next write queues it again. It ships within a minute of that write, however long that takes. Nothing to do for a bucket still in use. A bucket nobody will write to again, such as a test's leftover, holds the alert for good: have its owner empty it and delete it with an S3 DeleteBucket, which drops its journal rows. 3) 'task will be retried' with an outage (connection refused, timeout, 5xx) at the upload service or a storage provider: fix that. Buckets written in the last hour then start shipping within five minutes, oldest segment first; the longer the outage, the longer the drain, and 6) tells you whether it is moving. The rest move to 2). 4) 'mark catalog segment <seq> shipped' or 'mark sealed': Postgres isn't taking the ship's or the seal's stamp; Ingot retries both. Check Postgres, and escalate if it repeats while Postgres is healthy. 5) Any other error repeating for that bucket: escalate to Ingot's maintainers. 6) No line for the bucket, or 'task will be retried' lines that stopped over ten minutes ago with no 'task failed' after them, and the bucket's oldest_seq unchanged when you re-run the query ten minutes later: a ship has hung. `docker restart filone-ingot`; the bucket then ships as in 2). If 6) comes back for the same bucket after a restart, escalate rather than restarting again. A bucket whose backlog is shipping logs the same, but its oldest_seq moves on; don't restart while any bucket's oldest_seq is moving, since the restart costs every bucket its authority and the hung bucket's blocks are safe in Postgres."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#ingot-catalog-shipping-has-stalled"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=34"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "34"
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
        from = 900
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node) (
            ingot_catalog_journal_oldest_age_seconds{${local.ingot_matcher}, appliance=~"staging-.*"}
          ) > 259200
          or
          max by (appliance, region, node) (
            ingot_catalog_journal_oldest_age_seconds{${local.ingot_matcher}, appliance!~"staging-.*"}
          ) > 1800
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

  # A proof set has had scheduled piece removals queued for draining for longer
  # than its proving period. PDPVerifier 3.5.0 rejects nextProvingPeriod while
  # a set has removals queued, so Curio drains them first with
  # processPieceDeletions (the PDPv0_ProcDel task); while a drain is stuck the
  # set's proving periods stop advancing. The value is how far past one
  # proving period the drain has waited, in seconds.
  #
  # Piri reports when the set was queued (pdpv0_deletion_drain.created_at) and
  # drops the series once the drain finishes. A queued drain the task finds
  # empty is dropped on its next run, so short-lived series after removals or
  # an upgrade are normal; a full proving period is the grace. The period is
  # the longest seen over a day, which bridges a missed collection.
  #
  # A warning, like "proving period has not advanced", which fires for the
  # same set once a period is missed: this rule names the cause, and the loss
  # is a delay that stops once the drain is cleared.
  #
  # `for` is 5m, the shortest non-zero pending period a five-minute group
  # gives. no_data_state is OK: a node with no drain queued has no series.
  rule {
    name           = "Piri's deletion drain is stuck"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Proof set {{ $labels.proof_set }} on Piri {{ $labels.instance }} has had piece removals queued for draining longer than a proving period"
      description = "Curio, inside Piri, has not finished draining this proof set's scheduled piece removals with processPieceDeletions within a proving period. PDPVerifier 3.5.0 rejects nextProvingPeriod until the drain finishes, so the proof set's proving periods have stopped advancing. Check the Piri container's logs for the PDPv0_ProcDel task and its processPieceDeletions transactions, and check that the owner wallet has FIL. Act within a day: each day costs that proving period's payment."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piris-deletion-drain-is-stuck"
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
        from = 86400
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            time() - max by (appliance, region, node, instance, proof_set) (
              piri_pdp_proofset_deletion_drain_queued_timestamp_seconds{${local.piri_metric_matcher}}
            )
          )
          - on (appliance, region, node, instance, proof_set)
          (
            30 * max by (appliance, region, node, instance, proof_set) (
              max_over_time(piri_pdp_proofset_proving_period_epochs{${local.piri_metric_matcher}}[1d])
            )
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

  # Curio, inside Piri, proves a sub-piece above 32 MiB padded only from a
  # cached Merkle layer, one hash per 4 MiB, which its PDPv0_SaveCache task
  # builds by reading the piece once after Piri parks it. Every Piri
  # aggregate is at least 128 MiB, so a piece without its layer fails every
  # proof once it is in a proof set and challenged. The value is how long the
  # oldest parked piece above 32 MiB has waited for its layer, including a
  # piece a SaveCache task has claimed: a task that hangs or keeps failing
  # holds its claim, and the piece still cannot be proven. Piri returns a
  # piece to the queue if its task is dropped.
  #
  # A layer is normally built within minutes of parking, and a piece is
  # parked well before it is added to a proof set, so thirty minutes is a
  # stalled task: the task engine down, or the blobstore reads failing. A
  # warning: nothing is lost until the piece is challenged, and "Piri proving
  # is failing" pages once proofs fail. Expect it after the Piri release that
  # adds the cache, until every piece parked before it has its layer.
  #
  # Grouped by instance as well as node, like the other Piri-wide rules: each
  # Piri has its own task engine. `for` is 10m on top of the threshold.
  #
  # no_data_state is OK: a Piri older than the release that adds the cache
  # reports no series, and "Appliance has stopped reporting" covers a silent
  # node.
  rule {
    name           = "Piri proof cache builds have stalled"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} has a piece that has waited over 30 minutes for its proof cache layer"
      description = "A piece above 32 MiB padded has no proof cache layer, and Curio, inside Piri, proves such a piece only from its layer, so its proofs will fail once it is challenged. Check the Piri container's logs for the PDPv0_SaveCache task and its blobstore reads, and that Piri's harmonytask engine is running: `piri status` in the Piri container. After the Piri release that adds the cache, this fires until pieces parked before it all have their layers."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-proof-cache-builds-have-stalled"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            piri_pdp_proof_cache_pending_oldest_seconds{${local.piri_metric_matcher}}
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
          evaluator = { type = "gt", params = [1800] }
        }]
      })
    }
  }

  # The appliance's last OpenBao raft snapshot in the backup bucket is over a
  # day old, or the appliance has stopped reporting when it was. It watches
  # the live_appliances in the stages that push backups
  # (appliance_backup_stages), two lists that scripts/check-appliance-regions.sh
  # and scripts/check-backup-stages.sh hold in step with the platform roots.
  # Every such appliance owes a snapshot: central mints a backup key for each
  # region in its stage's appliance_regions. A retired appliance leaves the
  # list in the commit that retires it, so it never fires this.
  #
  # openbao_snapshot_last_success_timestamp is a textfile-collector gauge, like
  # the deploy stamp, written by infra-nodes scripts/host/snapshot-openbao.sh
  # after each upload, so a job that fails or a timer that stops firing leaves
  # the series present and its value ageing. The timer fires daily with up to
  # 30 minutes of random delay, so 26 hours is a missed run rather than a late
  # one: infra-nodes docs/observability.md documents the same threshold.
  #
  # The node's newest stamp counts: only the machine whose OpenBao leads takes
  # snapshots, and a former leader whose OpenBao stays stopped keeps its old one.
  #
  # The second half of the query catches an appliance that still reconciles
  # but reports no stamp at all: one that never uploaded a snapshot, lost its
  # stamp file, or runs code that stopped writing it. `or` keeps every series
  # from the left and adds those right-hand series whose labels the left lacks,
  # so such an appliance reads as 1e10 seconds stale. A finite number, because
  # +Inf does not survive the trip through Grafana's expressions. A region
  # still being brought up reports no reconcile stamp either, so it stays quiet
  # until its node first reconciles.
  #
  # no_data_state is Alerting: no data means no live appliance in a backup
  # stage reports even its reconcile stamp. That overlaps "Appliance has
  # stopped reporting" on purpose, so that a broken stamp pipeline cannot
  # silence this rule. The rule is not created while there is no live appliance
  # in a backup stage, which includes a backup stage whose last region was
  # retired: it would have nothing to match and would fire forever.
  #
  # A warning: the node keeps serving, and what is at risk is losing the
  # secrets written since the last snapshot if the node is lost before the
  # next one.
  #
  # Last in the group, so that adding it moved no other rule's uid.
  dynamic "rule" {
    for_each = length(local.backup_appliances) > 0 ? [1] : []

    content {
      name           = "Appliance OpenBao snapshot is stale"
      condition      = "B"
      for            = "10m"
      no_data_state  = "Alerting"
      exec_err_state = "Error"

      annotations = {
        summary     = "{{ $labels.region }} ({{ $labels.node }}) has not uploaded an OpenBao snapshot for over 26 hours"
        description = "The appliance's last OpenBao raft snapshot in the backup bucket is over 26 hours old, so no machine of the node has uploaded one since. A node lost now loses every secret written since that snapshot. Check first `journalctl -u filone-reconcile.service` on the machine whose OpenBao leads: it warns when that machine cannot take a snapshot, and why; run provision-backups.sh if the node's backup key or target is missing. `journalctl -u filone-openbao-snapshot.service` there says why the last run failed. An age of centuries means the appliance reconciles but reports no snapshot stamp: it never uploaded a snapshot, or the code that writes the stamp is broken. With no data at all, no appliance in a backup stage is reporting."
        runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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

        model = jsonencode(merge(local.query_defaults, {
          refId        = "A"
          instant      = true
          range        = false
          legendFormat = "{{appliance}}"
          expr         = <<-PROMQL
              time() - max by (node, region, appliance) (
                openbao_snapshot_last_success_timestamp{${local.backup_appliance_matcher}}
              )
              or
              max by (node, region, appliance) (
                deploy_last_success_timestamp{project="reconcile", ${local.backup_appliance_matcher}}
              ) * 0 + 1e10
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
            evaluator = { type = "gt", params = [93600] }
          }]
        })
      }
    }
  }

  # Ingot's cache volumes, ingot_volume_mountpoint_regex, left out of
  # "Appliance free disk space below 40%". Its cache stays near the byte budget
  # by design, so 40% free would fire for as long as Ingot runs; the budget is
  # sized to stay under this line instead (infra-nodes docs/RUNBOOK.md). Same
  # query shape, data source and silence on absent data as that rule.
  rule {
    name           = "Ingot volume free space below 10%"
    condition      = "B"
    for            = "15m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.appliance }}{{ with $labels.filone_machine }} machine {{ . }}{{ end }} has less than 10% free on Ingot's volume"
      description      = "{{ $labels.node }}{{ with $labels.filone_machine }} machine {{ . }}{{ end }} is below 10% free on {{ $labels.mountpoint }}, which holds only Ingot's cache. Ingot's byte budget is sized to stay under this line, so the budget has outgrown the volume; writes fail when it fills."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=8"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "8"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          min by (appliance, region, node, filone_machine, mountpoint) (
            node_filesystem_avail_bytes{${local.ingot_volume_matcher}}
            / node_filesystem_size_bytes{${local.ingot_volume_matcher}}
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
          evaluator = { type = "lt", params = [0.1] }
        }]
      })
    }
  }

  # A proof set has an addPieces transaction that succeeded on chain more than
  # 20 epochs ago whose pieces Curio, inside Piri, has still not recorded from
  # the receipt. The value is epochs past that grace; the current epoch is the
  # last head plus the wall-clock time since it, as in "proving is failing".
  #
  # Curio records an add on the next chain head. When it cannot read the
  # receipt, as when its parser did not know PDPVerifier 3.5.0's
  # PiecesAddedV2 event (FIL-1222), it retries on every head without
  # reporting a failure. A new proof set is not scheduled for proving until its
  # first add is recorded, so "proving period has not advanced" and "proving
  # is failing", which both need a schedule, never fire for it.
  #
  # A warning: nothing is lost on chain while it holds, since a set that is
  # not scheduled records no faults, but its pieces are not being proven. The
  # likely cause is a contract upgrade Piri's Curio does not support, which
  # needs a Piri release.
  #
  # `for` is 5m. no_data_state is OK: Piri reports the series only while an
  # add is untracked.
  rule {
    name           = "Piri has untracked add pieces"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Proof set {{ $labels.proof_set }} on Piri {{ $labels.instance }} has a piece addition that succeeded on chain over 10 minutes ago and is still untracked"
      description = "An addPieces transaction for this proof set succeeded on chain, but Curio, inside Piri, has not recorded its pieces from the receipt, and retries on every chain head without reporting a failure. A new proof set is not scheduled for proving until its first addition is recorded, and the added pieces are not proven. Check the Piri container's logs for \"failed to extract pieces from receipt\". The usual cause is a PDPVerifier upgrade that emits an event Piri's Curio cannot parse, which needs a Piri release. Act within a day."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-has-untracked-add-pieces"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            (
                max by (appliance, region, node, instance) (piri_chain_head_epoch{${local.piri_metric_matcher}})
              + (time() - max by (appliance, region, node, instance) (piri_chain_head_timestamp_seconds{${local.piri_metric_matcher}})) / 30
            )
            - on (appliance, region, node, instance) group_right()
            max by (appliance, region, node, instance, proof_set) (
              piri_pdp_proofset_untracked_add_pieces_confirmed_epoch{${local.piri_metric_matcher}}
            )
          )
          - 20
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

  # Once Piri folds blobs into an aggregate, a PDPAddRoots task adds the
  # aggregate's root on chain and deletes the blobs' pipeline rows. A full batch
  # of pdp.aggregation.manager.batch_size roots goes out at once and a partial
  # one on the next poll_interval (30s by default), and the task then waits
  # eight epochs (4 minutes) for the transaction to confirm before deleting the
  # rows. So the oldest blob still waiting was folded under about 5 minutes ago.
  # Ten minutes is twice that: AddRoots failing on every retry (the chain RPC,
  # gas, a contract revert), or folding outpacing what AddRoots sends. The blobs
  # stay retrievable but are not proven until they land: a warning. `for` is
  # 10m on top of the threshold's ten minutes, so a brief chain RPC outage that
  # AddRoots retries through does not page. The age is used rather than the
  # count of waiting blobs, which rises and falls with each batch under steady
  # uploads and so cannot tell a stall from a burst.
  #
  # Grouped by instance as well as node, like the Piri-wide proving rules: each
  # Piri on a node has its own AddRoots tasks, and one stalled Piri gets an
  # alert of its own.
  #
  # no_data_state is OK: a Piri with nothing aggregated reports 0, and
  # "Appliance has stopped reporting" covers a silent node.
  rule {
    name           = "Piri is not adding aggregates on chain"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Piri {{ $labels.instance }} has had aggregated blobs waiting over 10 minutes to be added on chain"
      description      = "Blobs folded into an aggregate are not being added to the proof set, so they are not proven. Check the PDPAddRoots task's logs in the Piri container for the error it retries on, and Piri's chain RPC. If roots are still landing but this age keeps climbing, aggregates are folded faster than AddRoots sends them. The runbook says how to tell the two apart and what to do."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piri-is-not-adding-aggregates-on-chain"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=37"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "37"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            piri_pdp_aggregated_blobs_oldest_seconds{${local.piri_metric_matcher}}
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
          evaluator = { type = "gt", params = [600] }
        }]
      })
    }
  }

  # The rules from here to the ZFS pool rules watch Piri's chain RPC
  # endpoint (FIL-1553). Piri reaches
  # it through two clients, go-jsonrpc for the Lotus API and go-ethereum for
  # the eth API, and counts every call through either by method and outcome
  # (piri_chain_rpc_calls), each ChainNotify subscription that closes under
  # it (piri_chain_rpc_subscriptions_closed), and whether a probe call through
  # each client succeeded (piri_chain_rpc_reachable, every 30 seconds), from
  # fil-forge/piri#222. Piri's docs/content/concepts/telemetry.md lists the
  # outcomes. A Piri older than that exports none of these series, so its
  # rules stay quiet rather than fire.
  #
  # The probes are what make a refused key visible on an idle Piri. A
  # WebSocket endpoint checks the key only when a connection opens, so every
  # five minutes Piri also opens a fresh one with its credentials and counts
  # it as client "endpoint", method "Handshake": a key revoked since start-up
  # shows there while Piri's open connections still work. A refused reconnect
  # of the Lotus WebSocket counts as unavailable rather than unauthorized,
  # since go-jsonrpc does not report its status.
  #
  # Grouped by instance, as the other Piri rules are, so the alert names the
  # Piri.
  # no_data_state is OK throughout: each query returns a series only for a
  # Piri with something to report, so an empty result is the healthy state,
  # and "Appliance has stopped reporting" covers a silent node.

  # The endpoint answered 401 or 403: the key is wrong, revoked or expired. It
  # stays that way until somebody changes it, so one call is enough, and the
  # handshake probe makes one every five minutes. The ten-minute window is
  # twice the evaluation interval, so one refused call holds the rule across
  # the two evaluations `for` needs. Critical: Piri cannot read the chain or
  # submit proofs once its connections drop.
  rule {
    name           = "Piri's chain RPC is rejecting its credentials"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} is being refused by its chain RPC endpoint (401)"
      description = "Piri's chain RPC endpoint (Chain.Love) refused its API key, so Piri cannot read the chain or submit proofs. Check the key in Chain.Love's dashboard and the LOTUS_RPC_URL Piri is given, then restart Piri. Act within about three hours: after that, Piri gives up on the pieces it was adding to its data set until they are freed by hand."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node, instance) (
            increase(piri_chain_rpc_calls_total{${local.piri_metric_matcher}, outcome="unauthorized"}[10m])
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

  # Piri could not open either connection at start-up, so it exits and the
  # container restarts it. A Piri that never starts exports no metrics, so
  # this one rule reads Piri's log: the lines start "providing lotus client"
  # or "providing eth client", for any cause, a refused key included. It drops
  # fx/echo, Piri's HTTP access log, whose lines quote request paths anyone on
  # the internet chooses. No annotation quotes the line: Piri versions before
  # fil-forge/piri#221 print the endpoint, key included, when a dial fails.
  # Critical, for the reason the credentials rule gives.
  rule {
    name           = "Piri cannot connect to its chain RPC"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} cannot connect to its chain RPC endpoint"
      description = "Piri failed to open its connection to the chain RPC endpoint (Chain.Love) at start-up, so it exits and restarts without reading the chain or submitting proofs. The Piri container log says why: an HTTP status (401 is a bad key, 429 a rate limit), a DNS or TLS error, or a timeout. Check Chain.Love's status page and the LOTUS_RPC_URL Piri is given. Act within about three hours: after that, Piri gives up on the pieces it was adding to its data set until they are freed by hand."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 600
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (appliance, region, node, instance) (
            count_over_time(
              {${local.piri_log_matcher}}
                != "fx/echo"
                |~ "providing (lotus|eth) client"
              [10m]
            )
          )
        LOGQL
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

  # No probe call through a client has succeeded for five minutes: the
  # endpoint is down, unreachable from the node, or refusing every call. Per
  # client, since the two connections fail apart. For the Lotus client the
  # chain head rules say so too, sooner and louder; for the eth client nothing
  # else does until proofs stop landing. A warning: Piri resumes when the
  # endpoint answers, and a refused key already pages above.
  rule {
    name           = "Piri cannot reach its chain RPC"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} cannot reach its chain RPC endpoint ({{ $labels.client }})"
      description = "Every probe call through Piri's {{ $labels.client }} client to its chain RPC endpoint (Chain.Love) has failed for five minutes, so Piri cannot read the chain or submit proofs through it. piri_chain_rpc_calls_total by outcome says why: unavailable (down or unreachable), timeout, rate_limited or unauthorized. Check Chain.Love's status page and whether every Piri is affected (the endpoint) or only this node (its network)."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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
        from = 300
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance, client) (
            max_over_time(piri_chain_rpc_reachable{${local.piri_metric_matcher}}[5m])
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
          evaluator = { type = "lt", params = [1] }
        }]
      })
    }
  }

  # More than one call in twenty refused as over a limit: HTTP 429, JSON-RPC
  # error -32005, or an error that names a rate limit. Chain.Love documents
  # 429 for a key over its own limit or the account over its plan's.
  # Cancelled calls are left out of the share, since they say nothing about
  # the endpoint. Calls are retried, so this is a warning: it is a delay, and
  # a limit that blocks Piri for long shows as a stale chain head.
  #
  # The window is five minutes, the evaluation interval, so each evaluation
  # sees calls the last did not, and `for` = 10m needs three windows in a row
  # over the threshold, ten to fifteen minutes of rate limiting. A longer
  # window would not do: a single minute of refusals stays in a fifteen-minute
  # one, above 5% of it, for three evaluations, and would fire ten minutes
  # after the endpoint recovered. Going over a per-minute limit refuses the
  # rest of that minute, so such bursts are expected.
  rule {
    name           = "Piri's chain RPC is rate limiting it"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }} is being rate limited by its chain RPC endpoint"
      description = "More than one in twenty of Piri's calls to its chain RPC endpoint (Chain.Love) have been refused as over a rate limit in each of three five-minute windows in a row. Calls are retried, so Piri falls behind rather than failing, but proofs and piece additions are delayed. Check the key's request limit and the account's credits in Chain.Love's dashboard, and whether something else shares the key."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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
        from = 300
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node, instance) (
            rate(piri_chain_rpc_calls_total{${local.piri_metric_matcher}, outcome="rate_limited"}[5m])
          )
          /
          sum by (appliance, region, node, instance) (
            rate(piri_chain_rpc_calls_total{${local.piri_metric_matcher}, outcome!="canceled"}[5m])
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
          evaluator = { type = "gt", params = [0.05] }
        }]
      })
    }
  }

  # The Lotus WebSocket closed under Piri's ChainNotify subscription more than
  # five times in an hour. Drops happen on Chain.Love's side, to every Piri at
  # once, about ten times a week each, and recover within seconds; the busiest
  # hour in a week of staging and dev logs had three. More than five is a
  # connection that keeps failing. A drop that does not recover is "Piri's
  # chain head is stale". A warning: Piri resubscribes after each drop.
  rule {
    name           = "Piri's chain RPC WebSocket keeps dropping"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Piri {{ $labels.instance }}'s chain RPC WebSocket keeps dropping"
      description = "Piri's WebSocket to its chain RPC endpoint (Chain.Love) has dropped more than five times in the last hour. Piri resubscribes each time, but chain notifications are missed while it does. Check Chain.Love's status page and whether every Piri is affected (an endpoint problem) or only this one (its host or network)."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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
        from = 3600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node, instance) (
            increase(piri_chain_rpc_subscriptions_closed_total{${local.piri_metric_matcher}, method="ChainNotify"}[1h])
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
          evaluator = { type = "gt", params = [5] }
        }]
      })
    }
  }

  # The appliance's ZFS pool. prod/us-east-2 keeps all its state on one pool,
  # data, a mirror of two drives. One drive failing leaves the pool DEGRADED
  # and every container serving, so nothing else says it happened, and a
  # second failure loses the pool (infra-nodes docs/decisions/2026-11-ist1-
  # appliance-storage.md, "Left to the node's deployment"). Staging's machine
  # A keeps the Piris and OpenBao on sp-pool, a raidz2 of 24 disks, which
  # survives two failed disks and loses the pool on the third. The state comes
  # from the node exporter's zfs collector as node_zfs_zpool_state, 1 for the
  # state the pool is in, read through zfs_pool_state_expr; what the last scrub
  # found comes from the node's textfile report (infra-nodes
  # docs/observability.md, "The ZFS pool").
  #
  # Critical: on-call has to get the drive replaced before the second one goes.
  # `for` is 5m so a device that drops and returns within one evaluation does
  # not page. FAULTED, SUSPENDED and UNAVAIL fire this too, though those
  # usually take the node's telemetry down and "Appliance has stopped
  # reporting" with it.
  #
  # no_data_state is OK: a healthy pool has every non-online series at 0, which
  # the threshold drops, and a node without ZFS has none at all.
  #
  # Paused until prod-us-east-2 is a live appliance; the PR that lists it in
  # live_appliances unpauses these three rules with no edit here.
  rule {
    name           = "Appliance ZFS pool is not online"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"
    is_paused      = !contains(var.live_appliances, "prod-us-east-2")

    annotations = {
      summary     = "ZFS pool {{ $labels.zpool }} on {{ $labels.node }} is {{ $labels.state }}"
      description = "The pool is not ONLINE. On a mirror, DEGRADED means one drive has failed or gone missing and the node is running on the other; a second failure loses the pool. On a raidz2 it means one or two disks are gone; a third failure loses the pool. `zpool status -x {{ $labels.zpool }}` on the host names the drive. Get it replaced, then `zpool replace`; the alert clears when the resilver finishes."
      runbook_url = local.appliance_runbook
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, zpool, state) (
            ${format(local.zfs_pool_state_expr, ", state!=\"online\"")}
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

  # A scrub that found blocks neither drive could repair, or a pool that lists
  # files with permanent errors. The data is already damaged, so paging at
  # night recovers nothing: a warning. The two series are summed per pool so
  # one instance covers both. Scan errors are blocks no copy could supply;
  # only a scrub's are read here, and a resilver's land in the pool's data
  # error count, so this still catches them. `for` is 5m: neither value
  # moves until the next scrub or a `zpool clear`.
  #
  # no_data_state is OK: a pool with no errors fails the threshold, and a node
  # without the report has no series.
  rule {
    name           = "Appliance ZFS pool has data errors"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"
    is_paused      = !contains(var.live_appliances, "prod-us-east-2")

    annotations = {
      summary     = "ZFS pool {{ $labels.zpool }} on {{ $labels.node }} has data errors"
      description = "The last scrub found errors it could not repair, or the pool lists files with permanent errors. `zpool status -v {{ $labels.zpool }}` on the host lists the files; the dataset each is in says which service owns it. Restore them, then `zpool clear` and `zpool scrub` to confirm."
      runbook_url = local.appliance_runbook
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          sum by (appliance, region, node, zpool) (
            zfs_pool_data_errors{${local.appliance_matcher}}
            or
            zfs_pool_scan_errors{${local.appliance_matcher}, function="scrub"}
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

  # One or both of the pool's two sources has stopped. Four cases:
  # - The report has stopped moving. The textfile collector re-exports the
  #   last file on every scrape, so its series stay present with stale
  #   values, and the file's modification time is the signal, as the
  #   reconcile stamp's age is for "Appliance has stopped reconciling". The
  #   timer runs every five minutes; thirty without a write is six missed runs.
  # - The node sends the pool state but no report: the timer was never
  #   enabled, so a stale-age check has nothing to read.
  # - The node sends the report but no pool state: the zfs collector is
  #   failing, and the "not online" rule above has nothing to read, so a
  #   degraded pool would not page.
  # - An appliance in zfs_pool_appliances reconciles but sends neither: the
  #   rollout that ships both was missed or both collectors are off. Those are
  #   the appliances these rules expect a pool on, so their reconcile stamp,
  #   which every reporting node sends, stands in for the missing sources
  #   there. "Appliance has stopped reporting" covers a node that sends no
  #   stamp either.
  # The first three cases join the two sources per machine, on node, region,
  # appliance and filone_machine. The fourth is per node: a node keeps its pool
  # on one machine (staging's A), and its other machines reconcile without one.
  # zfs_pool_state_expr sets node and region on staging's machine A, whose pool
  # state comes without them.
  # A warning: the pool itself is probably fine, and on-call can read its
  # state on the host with `zpool status -x`.
  #
  # no_data_state is OK: a healthy node fails every branch, and a node
  # without ZFS has neither source and is not in zfs_pool_appliances.
  rule {
    name           = "Appliance ZFS pool health is not reporting"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"
    is_paused      = !contains(var.live_appliances, "prod-us-east-2")

    annotations = {
      summary     = "The ZFS pool's health on {{ $labels.node }}{{ with $labels.filone_machine }} machine {{ . }}{{ end }} is not reaching Grafana"
      description = "Either zfs_pool.prom is missing or 30 minutes old (filone-pool-health.timer stopped or was never enabled; `systemctl list-timers filone-pool-health.timer` and `journalctl -u filone-pool-health.service` say why), or the report arrives without node_zfs_zpool_state (Alloy's zfs collector is failing; `docker logs filone-platform-alloy-1` on prod, `journalctl -u alloy` on staging's machine A), or the node reconciles but sends neither (check both). Until fixed, `zpool status -x` on the host shows the pool's state."
      runbook_url = local.appliance_runbook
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}"
        expr         = <<-PROMQL
          (
            max by (node, region, appliance, filone_machine) (
              time() - node_textfile_mtime_seconds{${local.zfs_pool_report_matcher}}
            ) > 1800
          )
          or
          (
            count by (node, region, appliance, filone_machine) (${format(local.zfs_pool_state_expr, "")})
            unless on (node, region, appliance, filone_machine)
            count by (node, region, appliance, filone_machine) (node_textfile_mtime_seconds{${local.zfs_pool_report_matcher}})
          )
          or
          (
            count by (node, region, appliance, filone_machine) (node_textfile_mtime_seconds{${local.zfs_pool_report_matcher}})
            unless on (node, region, appliance, filone_machine)
            count by (node, region, appliance, filone_machine) (${format(local.zfs_pool_state_expr, "")})
          )
          or
          (
            count by (node, region, appliance) (deploy_last_success_timestamp{project="reconcile", appliance=~"${local.zfs_pool_appliances}", service_name=~"appliance-.*-host"})
            unless on (node, region, appliance)
            count by (node, region, appliance) (${format(local.zfs_pool_state_expr, "")})
            unless on (node, region, appliance)
            count by (node, region, appliance) (node_textfile_mtime_seconds{${local.zfs_pool_report_matcher}})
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

  # Ingot has usage counts it has not managed to report to Hilt for over 30
  # minutes. Ingot counts the bytes GetObject sends by bucket and hour, and
  # each bucket's objects as they change, keeps the counts in Postgres, and
  # every 10 minutes sends Hilt the ones that have changed since Hilt last
  # acknowledged them. Hilt serves them to fil-one as each tenant's egress,
  # which is what the trial egress limit is checked against, and as its
  # object count. The value is the age of the count of either kind that has
  # waited longest, read from Postgres, so every Ingot on an appliance
  # reports the same figure.
  #
  # In normal running it stays under one report interval. Thirty minutes is
  # three missed reports, which rules out one slow or failed pass.
  #
  # A warning: nothing is lost while it fires. The counts stay in Postgres and
  # go out with the first report that succeeds; what is at risk is a tenant's
  # egress and object count in Hilt running behind, and with them the trial
  # limit.
  #
  # no_data_state is OK, as for the catalog rule: an Ingot without the
  # metric, such as one from before usage reporting, is not this rule's
  # business, and a stopped one is the container rule's.
  rule {
    name           = "Ingot is not reporting usage"
    condition      = "B"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Ingot on {{ $labels.appliance }} ({{ $labels.node }}) has usage counts waiting over 30 minutes to be reported to Hilt"
      description      = "Ingot reports the usage counts that have changed to Hilt every 10 minutes (the bytes it sent from each bucket, and each bucket's object count), and the oldest has now waited over 30. Nothing is lost: the counts are in Postgres and go out with the first report that succeeds, but tenants' egress and object counts in Hilt are behind until then. Each failed report logs a 'usage report' line with the error: `{service_name=\"appliance-{{ $labels.appliance }}-ingot\", node=\"{{ $labels.node }}\"} |= \"usage report\"`. 1) A connection error, timeout or 5xx: Hilt is unreachable or unhealthy; check the Forge Central alerts for the stage. 2) 'the issuer of this invocation may not perform this operation': Hilt does not have this Ingot registered as a provider; register it. 3) 'the usage report is not well formed' or 'a usage report may carry at most': escalate to Ingot's maintainers. 4) Any other error from Hilt: this stage's Hilt may predate the `/s3/usage/report` command; check which version is deployed and deploy a current one. 5) No 'usage report' lines at all: Ingot is not reporting, or cannot read its own Postgres; check 'usage flush' lines and Postgres, and escalate if both look healthy. The backlog is `docker exec -it filone-platform-postgres-1 psql -U admin -d ingot -c 'SELECT count(*), min(dirty_since) FROM ingot.egress_usage WHERE bytes_sent <> bytes_reported'` for egress and `docker exec -it filone-platform-postgres-1 psql -U admin -d ingot -c 'SELECT count(*), min(dirty_since) FROM ingot.object_usage WHERE dirty_since IS NOT NULL'` for object counts. Restarting Ingot does not help and loses up to 5 seconds of counts."
      runbook_url      = local.appliance_runbook
      dashboard_url    = "${local.regions_dashboard}&viewPanel=39"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "39"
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
        from = 900
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node) (
            {__name__=~"ingot_usage_(egress|object)_oldest_unreported_age_seconds", ${local.ingot_matcher}}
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
          evaluator = { type = "gt", params = [1800] }
        }]
      })
    }
  }

  # Piri runs at most pdp.aggregation.commp.max_tasks CommP tasks at once,
  # sized from the container's CPU quota. Claimed blobs are those whose CommP
  # task is running or waiting for a slot, claimed oldest first, and their
  # oldest age is how far past the CommP delay the head of that queue is.
  # While the cap keeps up it stays near one CommP's duration.
  #
  # During an upload burst faster than the cap the age climbs and falls again
  # once the burst has drained. With the queue served oldest first, a burst
  # of length T arriving at k times the cap's rate peaks at about T*(k-1).
  # Prod has seen a 2.5-hour burst (2026-12-15, 09:25 to 11:50 UTC) and an
  # import that held a steady 4.5 blobs/s for over six hours (2026-12-18
  # from 00:30 UTC). Six hours past the delay takes a cap below about a third
  # of the rate for the first, and below half of it for the second, or a cap
  # that cannot drain between bursts. Either way aggregation and proving fall
  # hours behind uploads: a warning. `for` is 30m so the peak of one heavy
  # burst does not fire on its own.
  #
  # Grouped by instance as well as node: max_tasks and the queue are per
  # Piri, like the claims rule above.
  #
  # no_data_state is OK: Piris from before the cap do not export the metric,
  # and "Appliance has stopped reporting" covers a silent node.
  rule {
    name           = "Piri CommP is not keeping up"
    condition      = "B"
    for            = "30m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "Piri {{ $labels.instance }} has had a CommP task waiting over 6 hours past the CommP delay"
      description      = "The oldest blob whose CommP task is running or waiting for a slot has been past pdp.aggregation.commp.delay for over 6 hours, so aggregation and proving are that far behind uploads. A normal upload burst drains in less. Compare piri_pdp_commp_claimed_blobs with piri_pdp_commp_max_tasks on the CommP tasks panel. At the cap, with the age still growing after the burst, the cap is below the node's ingest rate: raise pdp.aggregation.commp.max_tasks or the container's CPU limit in infra-nodes. Below the cap, CommP tasks are failing or stuck: check the PDPCommP task's logs and `piri status` in the Piri container."
      runbook_url      = local.appliance_runbook
      dashboard_url    = "${local.regions_dashboard}&viewPanel=51"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "51"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          max by (appliance, region, node, instance) (
            piri_pdp_commp_claimed_blobs_oldest_seconds{${local.piri_metric_matcher}}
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
          evaluator = { type = "gt", params = [21600] }
        }]
      })
    }
  }

  # Piri pays for every PDP transaction from its owner wallet. On 2026-12-21
  # prod's ran out: AddRoots stopped for 25 hours and a proof was missed.
  #
  # Prod spent 0.27 to 0.49 FIL an hour on 2026-12-22, so 20 FIL is about two
  # to three days' notice: a warning. A fixed balance rather than a forecast,
  # because an empty wallet's balance is flat and a forecast of it never
  # reaches zero. Raise the threshold if the spend grows.
  #
  # no_data_state is OK: Piri leaves the metric out when it cannot read the
  # balance, which the chain RPC rules cover, and "Appliance has stopped
  # reporting" covers a silent node.
  rule {
    name           = "Piri's owner wallet is low on FIL"
    condition      = "B"
    for            = "15m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "The owner wallet of Piri {{ $labels.instance }} holds under 20 FIL"
      description = "This wallet pays for every PDP transaction Piri sends. When it runs out, Piri stops adding pieces on chain and stops proving. Send FIL to {{ $labels.address }}, after checking it against the owner wallet address in the node's OpenBao as the runbook describes. Act the same or the next working day, sooner if the balance is close to zero."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#piris-owner-wallet-is-low-on-fil"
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

      model = jsonencode(merge(local.query_defaults, {
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          min by (appliance, region, node, instance, address) (
            piri_pdp_worker_balance_fil_FIL{${local.piri_metric_matcher}}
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
          evaluator = { type = "lt", params = [20] }
        }]
      })
    }
  }
}

# The Postgres WAL archive, on the appliances in
# appliance_postgres_archive_appliances. An appliance archives once its
# infra-nodes platform/versions.env turns archiving on, which takes a Postgres
# restart behind each Piri's proving gate, and joins the list once its first
# base backup has reported; before that the base backup rule would fire for it.
# infra-nodes docs/observability.md lists the series, and its RUNBOOK has an
# entry for each rule under "When something is wrong".
#
# A group of its own, created only while the list names an appliance, for the
# reason backup_appliances gives: the base backup rule alerts on no data, and
# an empty alternation matches nothing. In the appliance group the rules would
# come and go at its end, and the provider keeps a rule's uid by its position,
# so a rule added after them while the list was empty would be handed one of
# their uids when they appeared. At 300s, as the appliance group.
resource "grafana_rule_group" "appliance_postgres_archive" {
  count = length(var.appliance_postgres_archive_appliances) > 0 ? 1 : 0

  name             = "Forge Regions Postgres archive"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  # An archiving appliance's last Postgres base backup is over 26 hours old. Same
  # shape as "Appliance OpenBao snapshot is stale", on the stamp infra-nodes
  # scripts/host/backup-postgres.sh writes after each upload, with the same
  # threshold for the same reason: the timer is daily with up to 30 minutes of
  # random delay. The WAL archive restores only on top of a base backup, so a
  # missing one leaves nothing a restore can start from.
  #
  # The node's newest stamp counts: only the active machine takes base backups,
  # and a machine that has become the standby keeps the stamp of its last one.
  # That stamp covers the node after a switchover until the new primary's first
  # base backup finishes, which takes minutes to hours with the cluster's size.
  #
  # The second half of the query, as in the snapshot rule, makes an appliance
  # that reconciles but reports no stamp read as 1e10 seconds stale. An
  # appliance reports none until its first base backup has succeeded, which
  # each reconcile pass retries, so a listed appliance whose stamp goes missing,
  # after a lost control volume say, fires here.
  #
  # A warning, for the reason the snapshot rule gives: the node keeps serving,
  # and what is at risk is a restore if it is lost.
  rule {
    name           = "Appliance Postgres base backup is stale"
    condition      = "B"
    for            = "10m"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.region }} ({{ $labels.node }}) has not uploaded a Postgres base backup for over 26 hours"
      description = "The appliance's last Postgres base backup in the backup bucket is over 26 hours old, so its daily run failed or the timer stopped. The WAL archive restores only on top of a base backup. An age of centuries means the appliance reconciles but reports no base backup stamp: its first base backup has not succeeded, which each reconcile pass retries; `journalctl -u filone-postgres-backup.service` on the active machine says why each attempt failed, and an empty journal means the timer is disabled. With no data at all, no appliance in appliance_postgres_archive_appliances is reporting. Otherwise the same journal says why the last daily run failed."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}"
        expr         = <<-PROMQL
            time() - max by (node, region, appliance) (
              postgres_basebackup_last_success_timestamp{${local.postgres_archive_appliance_matcher}}
            )
            or
            max by (node, region, appliance) (
              deploy_last_success_timestamp{project="reconcile", ${local.postgres_archive_appliance_matcher}}
            ) * 0 + 1e10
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
          evaluator = { type = "gt", params = [93600] }
        }]
      })
    }
  }

  # An archiving appliance's Postgres has had a WAL segment waiting to be archived
  # for over 15 minutes. Postgres keeps every segment it cannot archive and
  # retries, so nothing is lost yet, but pg_wal grows on the control volume
  # until archiving works again, and a restore from the archive would stop at
  # the last segment that made it.
  #
  # The series comes from infra-nodes scripts/host/lib/walg.sh, which every
  # reconcile pass writes from pg_wal/archive_status, ahead of its deploys: when
  # the oldest segment still waiting became ready. A segment waits seconds while
  # uploads work. The age is computed here from that time, so it goes on
  # growing if the passes stop refreshing it. The failure count is not used:
  # Postgres counts only an archive_command that exits 1 to 125, and one that
  # cannot find WAL-G or is killed takes the archiver down uncounted. A quiet
  # database cuts no segments, so the age of the last archived one is no signal
  # either.
  #
  # no_data_state is OK: the series is absent while nothing waits. The base
  # backup rule above is the one that notices an appliance reporting nothing.
  #
  # A warning: the node keeps serving.
  rule {
    name           = "Appliance Postgres WAL archive is failing"
    condition      = "B"
    for            = "10m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.region }} ({{ $labels.node }}) has had a Postgres WAL segment waiting {{ humanizeDuration $values.A.Value }} to be archived"
      description = "WAL-G has not uploaded the appliance's oldest waiting WAL segment to the backup bucket. Postgres keeps every segment and retries, so nothing is lost yet, but pg_wal grows on the control volume until archiving works, and a restore would stop at the last segment that made it. `docker logs filone-platform-postgres-1` has the error from WAL-G or filone-wal-push for each attempt."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}"
        expr         = <<-PROMQL
            max by (node, region, appliance) (
              time() - postgres_wal_archive_oldest_pending_timestamp{${local.postgres_archive_appliance_matcher}}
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
          evaluator = { type = "gt", params = [900] }
        }]
      })
    }
  }

  # An archiving appliance's WAL archive has been switched off for over 15
  # minutes. infra-nodes' off switch is a file on the host's tmpfs,
  # /run/fil-one/walg/discard-wal, which makes archive_command report every
  # segment archived without uploading it. On-call sets it by hand when the
  # archive fails faster than it can be fixed and pg_wal would fill the control
  # volume first. From then on the archive has a gap that no restore can
  # cross, and every other archive series looks healthy, so this rule is the
  # only sign. It keeps firing until the switch is cleared, as a reminder. A
  # reboot clears the switch too, and the series goes with the first
  # reconcile pass that finds Postgres running again.
  #
  # The series is the time the switch was set, written by every reconcile pass
  # while it is set and absent otherwise, so no_data_state is OK and the age
  # is computed here, from a fixed time. That time is the file's modification
  # time, so touching the file again restarts the 15 minutes, as infra-nodes'
  # RUNBOOK says. The 15 minutes leave room to clear a switch set by mistake.
  # for is 0s: between touches the age only grows, so the condition cannot
  # flap, and waiting longer would add nothing.
  #
  # A warning: the node keeps serving.
  rule {
    name           = "Appliance Postgres WAL archive is switched off"
    condition      = "B"
    for            = "0s"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.region }} ({{ $labels.node }}) has discarded its Postgres WAL instead of archiving it for {{ humanizeDuration $values.A.Value }}"
      description = "The appliance's WAL archive off switch, /run/fil-one/walg/discard-wal on the host, is set: Postgres reports every WAL segment archived and nothing reaches the backup bucket, so the archive has a gap that no restore can cross. Find out why it was set and fix that, then remove the file and take a base backup with `scripts/host/backup-postgres.sh`, since restores after the gap start from one."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = true
        range        = false
        legendFormat = "{{appliance}}"
        expr         = <<-PROMQL
            max by (node, region, appliance) (
              time() - postgres_wal_archive_discarding_since_timestamp{${local.postgres_archive_appliance_matcher}}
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
          evaluator = { type = "gt", params = [900] }
        }]
      })
    }
  }
}

# Its own group at 60s. A stopped container should reach Slack within ten
# minutes, and the 300s the other appliance rules run at cannot do it: one
# scrape gap plus the 5m absence window plus one evaluation is about eleven
# minutes. At 60s it is about six.
resource "grafana_rule_group" "appliance_containers" {
  name             = "Forge Regions containers"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  # Absence is the signal. cAdvisor stops publishing a container's series when
  # the container goes away, so there is no value to compare against a
  # threshold; the expression tests for a series that was there and is not. The
  # clauses are annotated inline below.
  #
  # That shape makes recovery a no-data event too: a container that comes back
  # satisfies both present_over_time clauses, the `unless` cancels them, and the
  # rule has nothing left to evaluate. So no_data_state = OK is what lets the
  # rule clear, as well as what keeps it quiet where cAdvisor does not run.
  #
  # Where cAdvisor does not run every clause is absent, so the rule is silent
  # rather than firing for every container.
  #
  # Grouped and gated by machine as well as node. The machines of one node run
  # containers with the same service_name and instance, so grouped by node
  # alone a standby's OpenBao would hold the 5m side populated while the active
  # machine's had stopped, and a live machine's cAdvisor would hold the gate
  # open for a sibling whose scrape had died.
  #
  # A standby keeps the node's apps stopped (infra-nodes
  # docs/decisions/2026-12-active-role.md). Each machine of a node with the
  # role switched on reports filone_active_role, 1 or 0, on every reconcile
  # pass, and the last clause leaves the apps of a machine at 0 out. The stamp
  # follows a role move by up to one pass, so a machine that has just given up
  # the role can fire for its apps until its next pass.
  #
  # Known blind spot: a machine whose cAdvisor dies is deliberately not watched
  # by this rule (see the `and on (node, filone_machine)` gate). "Appliance has
  # stopped reporting" reads the deploy stamp rather than cAdvisor, so it does
  # not notice a live machine with a dead scrape either; the next rule, on the
  # scrape's own health, is what covers it.
  rule {
    name           = "Appliance container is not running"
    condition      = "C"
    for            = "0m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "{{ $labels.service_name }} ({{ $labels.instance }}) is not running on {{ $labels.node }} machine {{ $labels.filone_machine }}"
      description      = "cAdvisor reported this container within the last day and not within the last five minutes, so it has stopped. Container logs: {service_name=\"{{ $labels.service_name }}\"}."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=21"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "21"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.prometheus_datasource_uid

      relative_time_range {
        from = 86400
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = false
        range        = true
        legendFormat = "{{service_name}}"
        expr         = <<-PROMQL
          (
            # 24h rather than "ever", so this is self-cleaning: a service dropped
            # from a Compose project falls out of both sides and stops alerting
            # with no edit here. The cost is that a container down longer than a
            # day stops alerting too, the same trade the node rule makes.
            #
            # instance is in the grouping because the Piris on one node share a
            # service_name and differ only in instance (<stage>/<region>/piri-<n>);
            # without it one Piri down while another runs would stay quiet.
            # Every other container carries the node as its instance.
            max by (node, region, appliance, filone_machine, instance, service_name) (
              present_over_time(container_cpu_usage_seconds_total{${local.container_matcher}}[24h])
            )
            unless
            # Recovery clears the alert as soon as one sample lands in this window.
            max by (node, region, appliance, filone_machine, instance, service_name) (
              present_over_time(container_cpu_usage_seconds_total{${local.container_matcher}}[5m])
            )
          )
          # Gate: only alert on a machine cAdvisor is still reporting from. Without
          # it, a scrape that dies after a container has reported leaves the 24h
          # side present and the 5m side empty, and every watched container on
          # that node pages at once. no_data_state does not help -- the stale 24h
          # series is data, not no-data. job="cadvisor" is a far wider net than
          # the watched services (it covers the host's other containers, Lotus
          # and Sophon among them), so the gate holds while cAdvisor lives even
          # with every watched container down, and goes false the moment the
          # scrape does.
          and on (node, filone_machine)
          max by (node, filone_machine) (
            present_over_time(container_cpu_usage_seconds_total{job="cadvisor"}[5m])
          )
          # A machine without the node's active role keeps the apps stopped, so
          # its apps are left out, but only while exactly one machine of the node
          # reports the role. With none, or with two, a stopped app fires on
          # every machine. A node that reports no role has no series here and
          # keeps every container watched.
          unless on (node, filone_machine, instance, service_name)
          (
            max by (node, filone_machine, instance, service_name) (
              present_over_time(container_cpu_usage_seconds_total{${local.container_matcher}, service_name=~"appliance-.*-(${local.container_apps})"}[24h])
            )
            and on (node, filone_machine)
            (filone_active_role{${local.appliance_matcher}} == 0)
            and on (node)
            (sum by (node) (filone_active_role{${local.appliance_matcher}}) == 1)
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
        type          = "reduce"
        expression    = "A"
        reducer       = "last"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
      })
    }

    data {
      ref_id         = "C"
      query_type     = "expression"
      datasource_uid = "__expr__"

      relative_time_range {
        from = 0
        to   = 0
      }

      model = jsonencode({
        refId         = "C"
        type          = "threshold"
        expression    = "B"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
        conditions = [{
          type      = "query"
          operator  = { type = "and" }
          query     = { params = ["C"] }
          reducer   = { type = "last", params = [] }
          evaluator = { type = "gt", params = [0] }
        }]
      })
    }
  }

  # The blind spot the rule above names, closed.
  #
  # "Appliance container is not running" holds itself silent while cAdvisor is
  # dark, because the alternative is every watched container paging at once. So
  # a dead cAdvisor is not a quiet dashboard, it is nothing watching the
  # containers at all, and only a rule on the scrape itself can say so.
  #
  # Two shapes, because how cAdvisor's target fails depends on how the host's
  # Alloy declares it, and that config lives outside these repositories. A
  # static target stays and its scrape fails, giving up == 0; a discovered one
  # disappears with the container and gives no series at all. The first branch
  # catches the former and the second the latter, so this holds either way.
  #
  # The gate is what keeps a dead node from alerting twice: no host scrape in the
  # last five minutes means the box is gone, which is "Appliance has stopped
  # reporting"'s to tell. `and` binds tighter than `or`, hence the parentheses
  # around the pair.
  #
  # The branches are not equally quick, and it is better not to imply they are.
  # A failing static target is true at the next scrape, so roughly five minutes
  # once `for` has run; a vanished discovered one needs the 5m window to empty
  # first, so roughly ten.
  #
  # `for = 5m` is load-bearing rather than debounce. On node death the absence
  # branch and the gate are driven by the same five-minute window on the same
  # stream, and `for` is what absorbs the skew between them so they lapse
  # together instead of racing into an alert. The rule beside this one runs
  # `for = 0m`; harmonising the two would turn every node death into a second
  # alert.
  #
  # A warning, not critical: no container is known to have stopped, only that
  # nothing is watching them. One on the request path that stops meanwhile
  # still shows in its site's responses, which "Appliance site is failing most
  # requests" pages on.
  #
  # Grouped by machine as well as appliance, region and node. `appliance` is
  # <stage>-<region> and node is staging/eu-central-3 or the like: all three
  # name a stage and a region, and every machine of a node shares them. The
  # filone_machine label (a, b, set through each machine's Alloy external
  # labels; node_uname_info's own machine label holds the CPU architecture) is
  # what tells the machines apart. Without it the `unless` in the second branch
  # would let a live sibling hold the 5m side populated and mask a dead
  # cAdvisor, and a dead machine's host scrape would pass the gate on its
  # sibling's.
  #
  # region is in the grouping because the dashboard link below reads
  # $labels.region, and an annotation can only read a label the query emits;
  # without it the link carried the literal <no value>. node is in it because
  # the rule beside this one groups by it.
  #
  # The gate joins on appliance and machine, and its `max by` names the same
  # two. A join label missing from the right-hand side would match nothing and
  # leave this rule silently Normal.
  rule {
    name           = "Appliance container telemetry has stopped"
    condition      = "C"
    for            = "5m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "cAdvisor has stopped reporting on {{ $labels.appliance }} machine {{ $labels.filone_machine }}"
      description      = "No container metrics are arriving from this appliance, so nothing is watching its containers: \"Appliance container is not running\" gates itself off while cAdvisor is dark and will not fire however many containers stop. Treat this as the containers being unwatched rather than as a missing graph."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=21"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "21"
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

      model = jsonencode(merge(local.query_defaults, {
        refId        = "A"
        instant      = false
        range        = true
        legendFormat = "{{appliance}}/{{filone_machine}}"
        expr         = <<-PROMQL
          (
            max by (appliance, region, node, filone_machine) (
              up{${local.cadvisor_matcher}} == bool 0
            )
            or
            (
              max by (appliance, region, node, filone_machine) (
                present_over_time(up{${local.cadvisor_matcher}}[24h])
              )
              unless
              max by (appliance, region, node, filone_machine) (
                present_over_time(up{${local.cadvisor_matcher}}[5m])
              )
            )
          )
          and on (appliance, filone_machine)
          max by (appliance, filone_machine) (
            present_over_time(up{${local.appliance_matcher}}[5m])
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
        type          = "reduce"
        expression    = "A"
        reducer       = "last"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
      })
    }

    data {
      ref_id         = "C"
      query_type     = "expression"
      datasource_uid = "__expr__"

      relative_time_range {
        from = 0
        to   = 0
      }

      model = jsonencode({
        refId         = "C"
        type          = "threshold"
        expression    = "B"
        datasource    = { type = "__expr__", uid = "__expr__" }
        intervalMs    = 1000
        maxDataPoints = 43200
        conditions = [{
          type      = "query"
          operator  = { type = "and" }
          query     = { params = ["C"] }
          reducer   = { type = "last", params = [] }
          evaluator = { type = "gt", params = [0] }
        }]
      })
    }
  }
}

# The appliance failures that mean an outage rather than a degradation, in their
# own group at 60s for the reason the containers group gives: at the 300s the
# other appliance rules run at, evaluation alone can use up a five-minute budget.
# Every rule here is severity = "critical", which is what production routing
# keys on to page rather than notify.
resource "grafana_rule_group" "appliance_outages" {
  name             = "Forge Regions outages"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 60

  # OpenBao cannot unseal, so nothing on the node can read its secrets. The
  # node auto-unseals through the transit key at Central, which it reaches with
  # the seal token, so an expired or revoked token, a missing transit key or an
  # unreachable Central all end here (infra-nodes
  # docs/runbook/recover-expired-unseal-token.md).
  #
  # The signal is OpenBao's own retry loop. When unsealing with stored keys
  # fails it logs at WARN
  #
  #   failed to unseal core: error=...
  #
  # and tries again five seconds later, for as long as the failure lasts
  # (openbao internal/command/server.go, runUnseal, at v2.7.3, the version the
  # nodes pin), so a sealed node writes a line every five seconds. The same loop
  # treats only a failed declarative self-init as fatal, and the nodes
  # initialise with `bao operator init` instead, so the WARN line is the one to
  # match.
  #
  # An OpenBao that was started but never initialised fails the same way, with
  # "is the server initialized?" in the error, so a region whose provisioning
  # stops between starting OpenBao and initialising it fires this too. It is
  # sealed all the same, and nothing on the node works until it is fixed.
  #
  # A one-minute window and `for` = 2m keep a single failed attempt during a
  # restart from firing: it falls out of the window before two minutes of
  # pending can accrue, while the five-second loop keeps every window full.
  # Detection is about three minutes from the first failure, inside the five
  # FIL-1164 asks for.
  #
  # What this does not see: a node sealed by hand with `bao operator seal`,
  # which logs "vault is sealed" once and does not retry. Every restart logs
  # that same line on the way down, so it cannot tell the two apart.
  #
  # no_data_state is OK for the reason the other log rules give: count_over_time
  # returns a series only for a node that logged the line. An instant query, so
  # no reduce stage.
  rule {
    name           = "OpenBao cannot unseal"
    condition      = "B"
    for            = "2m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OpenBao on {{ $labels.node }} ({{ $labels.region }}) machine {{ $labels.filone_machine }} is sealed and failing to unseal"
      description = "OpenBao has been logging \"failed to unseal core\" for two minutes. It unseals through the transit key at Central, so the seal token has expired or been revoked, the transit key is missing, or Central is unreachable from the node; if the error asks whether the server is initialized, provisioning stopped before `bao operator init`. Nothing on the node can read its secrets until it unseals. Read the error in `docker logs filone-openbao`, then follow the expired unseal token runbook."
      runbook_url = "https://github.com/fil-forge/infra-nodes/blob/main/docs/runbook/recover-expired-unseal-token.md"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.loki_datasource_uid

      relative_time_range {
        from = 60
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        editorMode    = "code"
        queryType     = "instant"
        intervalMs    = 1000
        maxDataPoints = 43200
        expr          = <<-LOGQL
          sum by (appliance, region, node, filone_machine) (
            count_over_time(
              {${local.openbao_log_matcher}}
                |= "failed to unseal core"
              [1m]
            )
          )
        LOGQL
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

  # A site failing most of what it answers: the outage tier of "Appliance 5xx
  # rate too high", which stays as the warning. Split by host for the same
  # reason, so Ingot's site and Piri's are judged apart; Ingot exports no HTTP
  # metrics of its own, so Caddy's view of its site is its error rate. A 502 here
  # is Caddy failing to reach the upstream.
  #
  # Half of requests is chosen, not derived, like the warning's 5%: high enough
  # that a deploy's restart cannot reach it, and low enough that a site serving
  # only errors to one client and successes to another still trips it. The
  # window is three minutes rather than five because Caddy is scraped every
  # minute and rate() needs two samples, and `for` = 2m keeps detection near
  # five minutes.
  #
  # The gate is a count of failed requests, at least five in the window, not
  # the warning rule's rate floor. A floor in requests per second hides a quiet
  # site that is failing everything, and a busy one whose clients back off once
  # it fails; five errors in three minutes is still enough to keep a single
  # failed request on an idle site from paging. A site whose clients stop
  # sending altogether produces no errors to count, and nothing here sees it.
  #
  # no_data_state is OK: a site with no 5xx produces no series on the
  # numerator's side, so an empty result is the healthy state. An instant query,
  # so no reduce stage.
  rule {
    name           = "Appliance site is failing most requests"
    condition      = "B"
    for            = "2m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary          = "{{ $labels.host }} on {{ $labels.node }} is returning 5xx for more than half of its requests"
      description      = "Caddy has answered more than half of this site's requests with a 5xx for two minutes. A 502 is Caddy failing to reach the upstream, so check the container is running and healthy; a 500 came from Piri or Ingot itself, so read its log. Split by code and handler: sum by (code, handler) (rate(caddy_http_request_duration_seconds_count{host=\"{{ $labels.host }}\", code=~\"5..\"}[3m]))."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=14"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "14"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        refId      = "A"
        instant    = true
        range      = false
        intervalMs = 1000
        expr       = <<-PROMQL
          (
            sum by (appliance, region, node, host) (
              rate(caddy_http_request_duration_seconds_count{${local.caddy_matcher}, code=~"5.."}[3m])
            )
            /
            sum by (appliance, region, node, host) (
              rate(caddy_http_request_duration_seconds_count{${local.caddy_matcher}}[3m])
            )
          )
          and
          sum by (appliance, region, node, host) (
            increase(caddy_http_request_duration_seconds_count{${local.caddy_matcher}, code=~"5.."}[3m])
          ) >= 5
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
          evaluator = { type = "gt", params = [0.5] }
        }]
      })
    }
  }

  # The machine has gone quiet: nothing from its host exporter in the last
  # five minutes from a machine that should be live. This is the rule
  # that catches a whole appliance going dark: the other appliance rules read
  # data that vanishes with the node, and are built to stay quiet when it does.
  # It cannot tell a dead box from a live one whose host exporter or Alloy has
  # stopped; both look the same from here, and both leave the node unwatched.
  # A live node whose reconcile stamp has gone stale is "Appliance has stopped
  # reconciling", in the group "Forge Regions".
  #
  # Absence is the signal, so there is no value to compare: the expression
  # returns 1 for each listed machine with no reconcile stamp in the last five
  # minutes, and the threshold stage is `gt 0`.
  #
  # Timing: the stamp is re-exported on every scrape, and Alloy scrapes every
  # minute, so a five-minute window holds about five samples. A few lost
  # deliveries in a row, or a few minutes of ingestion lag, do not empty it.
  # The rule evaluates every minute and waits three minutes more, so a machine
  # that goes quiet pages about nine minutes after its last sample, which is
  # inside the ten minutes the story asks for. It sits in this group for
  # its minute interval; the group it was in evaluated every five. Last in the
  # group, because the provider keeps a rule's uid by its position in the list.
  #
  # The machines watched are the live_machines list, which
  # scripts/check-appliance-regions.sh keeps in step with each stage's
  # appliances map. Each machine alerts on its own, by its filone_machine label,
  # so a standby's stamp does not hide the active machine going dark. A listed
  # machine alerts from the moment it has no data, whether it has never reported
  # or stopped long ago, and keeps alerting until it reports or leaves the list.
  # A retired appliance stops reporting exactly as a dead one does; retiring a
  # region removes its machines from the list in the same commit, so its node
  # going dark never fires this. A machine listed before it has ever reported
  # pages once `for` has run out, a few minutes after the apply that lists it,
  # until it first reports.
  #
  # Recovery is a no-data event: once every listed machine reports, every
  # clause is empty, and no_data_state = OK turns that into Normal. An instant
  # query, so no reduce stage: a range query reduced with `last` would keep the
  # last point it fired on for the window's length after the node came back.
  #
  # Critical: a node that has gone dark may be serving nothing, and nothing
  # else would say so.
  rule {
    name           = "Appliance has stopped reporting"
    condition      = "B"
    for            = "3m"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary          = "{{ $labels.appliance }} machine {{ $labels.filone_machine }} has stopped reporting"
      description      = "Nothing from this machine's host exporter has arrived for five minutes. Either the machine is down or unreachable, or its host exporter or Alloy has stopped, and the dashboards can no longer tell which."
      runbook_url      = "https://github.com/fil-forge/infra-nodes/blob/main/docs/RUNBOOK.md#when-something-is-wrong"
      dashboard_url    = "${local.regions_dashboard}&viewPanel=13"
      __dashboardUid__ = "forge-regions"
      __panelId__      = "13"
    }

    labels = {
      team_name = "forge"
      component = "appliance"
      stage     = local.appliance_stage_label
      severity  = "critical"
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
        expr         = local.stopped_reporting_expr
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

# Trace volume, as a nudge rather than an alarm. Nothing else here would say
# that a change -- a new span on a frequent code path, say -- has raised it, so
# this watches the rate of spans Grafana Cloud reports receiving. That rate is
# a proxy for volume: spans that grow larger without growing more numerous do
# not move it. It covers the whole stack, and the stack is shared (main.tf), so
# FilOne's spans count too; it cannot say whose they are, but span names in
# Tempo can.
#
# Everything about it is set to stay quiet:
#
#   - It averages the rate over six hours and needs that average over the
#     threshold for an hour more, so a burst never fires it, and it evaluates
#     every fifteen minutes because nothing about it is urgent.
#   - severity is info, so IRM's routes can treat it more quietly than the
#     warnings. Forge's tree has no child routes and sends it to the same
#     contact point as everything else.
#
# What it does not stay quiet about is being broken. no_data_state is NoData
# and exec_err_state is Error, because a rule on the wrong data source, or on a
# metric Grafana has renamed, would otherwise look exactly like one with
# nothing to report. Before setting the variables, run the expression below in
# Explore against that data source and check it returns one series.
#
# It exists only once usage_datasource_uid and trace_spans_alert_threshold are
# both set, so this merges as nothing. Before setting them, forge-terraform
# also needs datasources:query on grafanacloud-usage, for the reason the header
# of this file gives.
#
# Grafana Cloud's own usage alerts, set in the Cost management pages rather than
# here, are the backstop for the monthly total. This rule is for noticing a
# change in rate before a month of it has accrued.
resource "grafana_rule_group" "usage" {
  count = var.usage_datasource_uid != null && var.trace_spans_alert_threshold != null ? 1 : 0

  name             = "Forge Usage"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 900

  rule {
    name           = "Trace volume is above its threshold"
    condition      = "B"
    for            = "1h"
    no_data_state  = "NoData"
    exec_err_state = "Error"

    annotations = {
      summary     = "The stack has received {{ humanize $values.A.Value }} spans per second on average over six hours, above the threshold of ${var.trace_spans_alert_threshold}"
      description = "Trace ingestion has risen. In Explore, sum(grafanacloud_traces_instance_spans_received_total:rate5m) on grafanacloud-usage shows when; in Tempo, grouping recent spans by name shows which. Raise the threshold if the new rate is expected."
    }

    labels = {
      team_name = "forge"
      component = "usage"
      severity  = "info"
    }

    notification_settings {
      policy = local.forge_policy
    }

    data {
      ref_id         = "A"
      datasource_uid = var.usage_datasource_uid

      relative_time_range {
        from = 21600
        to   = 0
      }

      model = jsonencode(merge(local.query_defaults, {
        refId   = "A"
        instant = true
        range   = false
        expr    = <<-PROMQL
          avg_over_time(sum(grafanacloud_traces_instance_spans_received_total:rate5m)[6h:5m])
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
          evaluator = { type = "gt", params = [var.trace_spans_alert_threshold] }
        }]
      })
    }
  }
}
