# Uid of the hand-made Forge folder the three below nest under. Unlike theirs it
# is whatever Grafana generated, because it is made in the UI rather than through
# the API. Short and opaque where the children's are meaningful; that asymmetry
# is the price of the UI not letting you choose one.
parent_folder_uid = "fhmttd"

# These are the numeric ids, not the uids. Administration -> Users and access ->
# Service accounts -> the account: the page body states "Numeric ID: <n>". The
# uid in the address bar (ffz5ccdye1a80a and the like) is a different
# identifier and grafana_folder_permission does not accept it.
#
# A service account id of 0 matches nothing, so a placeholder left here grants
# the permission to nobody -- and for the account below, locks this root out of
# the folders it just created.
terraform_service_account_id = "83"

# forge-sync. Named by the dashboards folder permission, which grants it View so
# the sync workflow can read a dashboard back out of Grafana to raise the pull
# request that returns a UI edit to git.
sync_service_account_id = "84"

# forge-previews. Admin on the previews folder and nothing else, because the
# preview workflow runs on pull_request and its credential is reachable by any
# action a pull request brings with it. Scoped this way the worst case is a
# trashed preview.
previews_service_account_id = "85"

# The grafanacloud-prom data source's uid happens to equal its name, read off an
# alert rule exported from the stack. Alert rules address a data source by uid
# where a dashboard can use its name. Not a secret.
prometheus_datasource_uid = "grafanacloud-prom"

# The logs data source's uid, by the same convention: Grafana Cloud gives its
# provisioned data sources the uids grafanacloud-prom and grafanacloud-logs
# whatever their names. It is the last segment of the data source's settings
# page URL. Not a secret.
loki_datasource_uid = "grafanacloud-logs"

# Staging as well as the variable's production-only default. Staging is what the
# hand-built rules these replace were watching, and it keeps the rules whose
# no_data_state is NoData quiet while a prod reset leaves prod with nothing to
# report.
#
# The dashboards' stage picker offers this list. Adding a stage here means
# adding it to both dashboards' stage variable too -- scripts/check-stage-picker.sh
# fails the build if they drift, which is what keeps alerts firing for a stage
# no dashboard offers from going unnoticed.
alert_stages = ["staging", "prod"]

# The live appliances of the alert stages: <stage>-<region> for every label in
# each stage's appliance_regions. Retiring a region removes it here in the same
# commit that moves it to retired_appliance_regions, which is what keeps
# "Appliance has stopped reporting" from firing for it.
# scripts/check-appliance-regions.sh fails the build when the two disagree.
live_appliances = ["staging-eu-central-3", "prod-us-east-2"]

# Every machine of those appliances, as <stage>-<region>/<machine>: each one in
# the stages' appliances maps. "Appliance has stopped reporting" watches each by
# its filone_machine label. A machine added to a map goes on this list in the
# same commit, and pages from about 25 minutes after the grafana apply until it
# first reports. scripts/check-appliance-regions.sh fails the build when the two
# disagree.
live_machines = ["staging-eu-central-3/a", "staging-eu-central-3/b", "prod-us-east-2/a"]

# The machines whose Caddy has a certificate report: each one that runs Caddy
# and has filone-caddy-certs.timer enabled (infra-nodes docs/RUNBOOK.md, "The
# timers"). "Caddy certificate report is missing" fires for a listed machine
# that reconciles and sends no report, from about 15 minutes after the apply.
caddy_cert_machines = ["staging-eu-central-3/a", "staging-eu-central-3/b", "prod-us-east-2/a"]

# The alert_stages whose appliances push backups to central: those whose
# platform root sets appliance_backups. scripts/check-backup-stages.sh fails the
# build when the two disagree, so the stale-snapshot rule cannot miss a stage
# that takes backups or page for one that takes none.
appliance_backup_stages = ["staging", "prod"]

# The live appliances whose Postgres archives its WAL: those whose infra-nodes
# platform/versions.env sets POSTGRES_ARCHIVE_MODE=on. Add an appliance once its
# archiving is on and its first base backup has reported
# (postgres_basebackup_last_success_timestamp), since the base backup rule fires
# for a listed appliance without one, and remove it before archiving is turned
# off. staging-eu-central-3 and prod-us-east-2 have archived since 2026-12-13;
# infra-nodes' docs/decisions/2026-12-postgres-wal-archive.md records why.
appliance_postgres_archive_appliances = ["staging-eu-central-3", "prod-us-east-2"]

# The contact point for the IRM integration Forge shares with FilOne, which
# routing.tf's tree delivers every alert to. Alerting -> Contact points; it was
# made in the UI, and its uid (RmlsT25l, in its edit page's address) is only its
# name base64-encoded. Not a secret.
forge_contact_point = "FilOne"
