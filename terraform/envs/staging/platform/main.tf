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

variable "payment_tokens" {
  description = "Tokens the fund phase can deposit and approve in besides USDFC, in terraform.tfvars: each name mapped to the token's address and decimals. Empty funds USDFC alone."
  type = map(object({
    address  = string
    decimals = number
  }))
  default = {}
}

variable "appliances" {
  description = "The appliances this stage serves, each region label with its machines, each a one-letter suffix and its egress IPv4 address, in terraform.tfvars. See docs/appliance-onboarding.md."
  type        = map(map(string))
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

  chain          = var.chain
  payment_tokens = var.payment_tokens

  appliances                = var.appliances
  retired_appliance_regions = var.retired_appliance_regions

  # Each backup is locked for 7 days in compliance mode, then expires. Prod
  # keeps the 35 days RFC 37 asks of the appliance backup target. Staging holds
  # only test data and is reset rather than restored from long history; see
  # docs/decisions/2026-11-appliance-backup-target.md.
  appliance_backups = { retention_days = 7 }

  # Staging keeps one small database instance for the shared Postgres and
  # OpenBao workload. RDS takes the major version and applies minors on its
  # own. db_allow_major_version_upgrade and db_apply_immediately stay off here,
  # as in prod: a major upgrade turns both on in the pull request that changes
  # db_engine_version; see docs/decisions/2026-11-database-major-upgrades.md.
  db_engine_version    = "18"
  db_instance_class    = "db.t4g.small"
  db_allocated_storage = 20
  db_multi_az          = false
  pitr_window_days     = 7

  # Staging holds the root of trust for an appliance. Protect its RDS instance
  # and ALB from deletion, and retain a final database snapshot.
  protect_stateful_resources = true

  # A db.t4g.small allows roughly 225 connections. OpenBao takes up to 16 per
  # task, 48 across its three, leaving ample headroom for the application
  # services' connection pools.
  openbao_max_parallel = 16

  # Keep a replica of every identity and wallet key in the DR region.
  backup_replica_region = module.constants.dr_region

  # Bumped to re-issue proofs with the stable service identities from the Forge
  # identity RFC. Stored proofs retain their original issuer and audience, so a
  # hostname migration must explicitly replace them. Bumped again to move the
  # identity and wallet keys from SSM to Secrets Manager, again to create
  # the delegator's database, and again to copy signing-service/payer-key to
  # signing-service/signing-key.
  seed_trigger = "6"

  # Bumped to move OpenBao's root token and recovery keys from SSM to Secrets
  # Manager and replicate them, and again to make OpenBao audit the
  # X-Correlation-Id header. The vault phase re-runs only when its input
  # changes, so each bump has to land with the provision build it needs.
  vault_trigger = "3"
}
