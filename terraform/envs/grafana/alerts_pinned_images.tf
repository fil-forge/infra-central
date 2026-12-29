# Whether the appliance's compatibility server and import service containers
# run the images their deploy units pin. Every image in a unit's compose.yml is
# pinned by digest in its versions.env, and nothing else notices a container
# left on another one: a manual pull, a deploy that recreated some containers
# and failed, or the import service's deploy, which only warns when it fails.
# Each reconcile pass writes one series per running container in that scope
# through the host exporter's textfile collector (infra-nodes
# scripts/host/lib/pinned-images.sh, FILONE_PINNED_IMAGES_SCOPE):
#
#   compose_container_pin_match{project, service, container}
#       1 when the container's image carries the digest its unit pins for its
#       service, else 0. project is the unit (compat, apps).
#
# The pins compared are the ones the unit was last deployed from, and the pass
# reads them under the deploy lock before it moves the checkout, so neither a
# merge waiting for its deploy nor a deploy in progress reads as a mismatch.
# A container with no digest pin has no series.
#
# The rule returns no series while all is well, so it sets no_data_state = OK.
# A pass that cannot read Docker removes the file and the series with it, and a
# node that stops reconciling is "Appliance has stopped reconciling"'s to say.
#
# The comparison uses `bool`, so a container on another image scores 1 and the
# threshold stage is `gt 0`. A filter comparison would keep the series at its
# own value, 0, which never crosses `gt 0`.

# Its own group and file, so adding this rule moves no rule in another group:
# the provider keeps a rule's uid by its position in its group's list.
resource "grafana_rule_group" "appliance_pinned_images" {
  name             = "Forge pinned images"
  folder_uid       = grafana_folder.alerts.uid
  interval_seconds = 300

  # A warning: the node keeps serving what it runs, and what it misses is a
  # release or a fix, which can wait for working hours. Fifteen minutes is
  # three passes: a pass reads only finished deploys, so one 0 is already a
  # container on the wrong image, and the wait rides out a retry that fixes it
  # on the next pass, as the import service's does.
  rule {
    name           = "Container runs an image other than its pin"
    condition      = "B"
    for            = "15m"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.container }} on {{ $labels.appliance }} machine {{ $labels.filone_machine }} does not run the image its {{ $labels.project }} unit pins"
      description = "The container's image does not carry the digest nodes/{{ $labels.node }}/{{ $labels.project }}/versions.env pins for service {{ $labels.service }}, as of the revision the unit was last deployed from. A manual pull, a deploy that stopped partway, or a failed deploy of one service leaves this. The reconcile journal names both digests: `{unit=\"filone-reconcile.service\"} |= \"{{ $labels.container }} runs\"` in Loki. Deploying the unit again (infra-nodes scripts/host/deploy-{{ $labels.project }}.sh) recreates it on its pin."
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
        refId   = "A"
        instant = true
        range   = false
        expr    = <<-PROMQL
          max by (appliance, region, node, filone_machine, project, service, container) (
            compose_container_pin_match{${local.appliance_matcher}} == bool 0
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
