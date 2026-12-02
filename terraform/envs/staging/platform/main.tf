# Staging platform: VPC, RDS, S3, ALB, OpenBao and the provision Lambda.
#
# .github/workflows/check-and-deploy.yml applies this root on every push to main, then
# applies envs/staging/apps, which reads its state. The two are ordered by a `needs:`
# edge between the jobs, because apps must not plan against outputs an in-flight
# platform apply is about to change.

provider "aws" {
  region = var.region

  # Credentials for another account would otherwise apply a second, quietly
  # working copy of the stage there. This fails the plan instead.
  allowed_account_ids = [module.constants.nonprod_account_id]

  default_tags {
    tags = {
      Project = "forge-central"
      Stage   = "staging"
    }
  }
}

module "constants" {
  source = "../../../modules/shared/constants"
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "zone_name" {
  description = "Route53 hosted zone this stage writes records into. fil.one is served by Cloudflare, so this must be the delegated subdomain that actually exists in Route53."
  type        = string
}

variable "hostname_suffix" {
  description = "Suffix every central service hostname shares. Stated explicitly because the hosted-zone delegation and stage-specific hostname shape differ."
  type        = string
}

variable "ingot_hostname_suffix" {
  description = "Suffix for region-qualified Ingot identities."
  type        = string
}

variable "chain" {
  description = "Chain and contract configuration, in terraform.tfvars. Owned here so the apps workspace can read it rather than keeping a second copy."
  type = object({
    rpc_url  = string
    chain_id = number
    contracts = object({
      fwss                      = string
      filecoin_pay              = string
      service_provider_registry = string
      usdfc_token               = string
    })
  })
}

variable "appliances" {
  description = "The appliances this stage serves, each region label with its node's egress IPv4 address, in terraform.tfvars. See docs/appliance-onboarding.md."
  type        = map(string)
  default     = {}
}

variable "retired_appliance_regions" {
  description = "Region labels whose appliance has been retired, in terraform.tfvars. Labels stay here for good: the apply refuses a key that neither list names."
  type        = list(string)
  default     = []
}

# Written to image.auto.tfvars by `make publish`, which defaults to staging.
variable "provision_image_digest" {
  type = string
}

module "platform" {
  source = "../../../modules/platform"

  stage                 = "staging"
  zone_name             = var.zone_name
  hostname_suffix       = var.hostname_suffix
  ingot_hostname_suffix = var.ingot_hostname_suffix

  # The repository the bootstrap workspace for this account and region created.
  # Derived rather than copied from its output: a Lambda can pull only from its
  # own account and region, so those two values are the whole address.
  provision_image_repository_url = "${module.constants.nonprod_account_id}.dkr.ecr.${var.region}.amazonaws.com/${module.constants.provision_repository_name}"
  provision_image_digest         = var.provision_image_digest

  chain = var.chain

  appliances                = var.appliances
  retired_appliance_regions = var.retired_appliance_regions

  # Each backup is locked for 35 days in compliance mode, which is what RFC 37
  # asks of the appliance backup target.
  appliance_backups = { retention_days = 35 }

  # Staging keeps one database instance, while giving the shared Postgres and
  # OpenBao workload twice dev's memory and connection budget. RDS takes the
  # major version and applies minors on its own. Staging is where a major
  # upgrade is rehearsed, so it keeps major upgrades allowed and applies every
  # database change at once; see
  # docs/decisions/2026-11-database-major-upgrades.md.
  db_engine_version              = "18"
  db_allow_major_version_upgrade = true
  db_apply_immediately           = true
  db_instance_class              = "db.t4g.small"
  db_allocated_storage           = 20
  db_multi_az                    = false
  pitr_window_days               = 7

  # Staging holds test data only and has to be rebuildable for a network
  # reset, so its RDS instance and ALB can be deleted, no final snapshot is
  # taken and its buckets are emptied on destroy. Its backups stay: the
  # database keeps its recovery window, and Sprue's buckets stay versioned so
  # they can be read as of any point the database is restored to.
  protect_stateful_resources = false
  sprue_bucket_versioning    = true

  # A db.t4g.small allows roughly 225 connections. OpenBao takes up to 16 per
  # task, 48 across its three, leaving ample headroom for the application
  # services' connection pools.
  openbao_max_parallel = 16

  # OpenBao 2.7.3 ahead of prod, which stays on the module default until its
  # own change. 2.7 ships the awskms seal as a plugin, downloaded from ghcr.io
  # by each task at startup.
  openbao_image            = "openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9"
  openbao_kms_plugin_image = "ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c"

  # Keep a replica of every identity and wallet key in the DR region.
  backup_replica_region = module.constants.dr_region

  # Bumped to re-issue proofs with the stable service identities from the Forge
  # identity RFC. Stored proofs retain their original issuer and audience, so a
  # hostname migration must explicitly replace them. Bumped again to move the
  # identity and wallet keys from SSM to Secrets Manager, and again to create
  # the delegator's database.
  seed_trigger = "5"

  # Bumped to move OpenBao's root token and recovery keys from SSM to Secrets
  # Manager and replicate them, and again to make OpenBao audit the
  # X-Correlation-Id header. The vault phase re-runs only when its input
  # changes, so each bump has to land with the provision build it needs.
  vault_trigger = "3"
}
