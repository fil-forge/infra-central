# Dev platform: VPC, RDS, S3, ALB, OpenBao and the provision Lambda.
#
# .github/workflows/check-and-deploy.yml applies this root on every push to main, then
# applies envs/dev/apps, which reads its state. The two are ordered by a `needs:`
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
      Stage   = "dev"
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

# Written by `make publish` into image.auto.tfvars, so the dev loop is
# `make publish`, commit, merge, with nothing to edit by hand.
variable "provision_image_digest" {
  type = string
}

module "platform" {
  source = "../../../modules/platform"

  stage                 = "dev"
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

  # Dev runs small and single-AZ. The appliance availability argument that
  # justifies multi-AZ in prod does not apply to a stage with no appliances.
  # RDS takes the major version and applies minors on its own. Dev's data can
  # be reset, so it keeps major upgrades allowed and applies every database
  # change at once; see docs/decisions/2026-11-database-major-upgrades.md.
  db_engine_version              = "18"
  db_allow_major_version_upgrade = true
  db_apply_immediately           = true
  db_instance_class              = "db.t4g.micro"
  db_multi_az                    = false
  pitr_window_days               = 1

  # Lets a dev stage actually be destroyed. Note that destroying it does not
  # remove the SSM parameters: the provision Lambda creates them, not
  # Terraform, so a recreated dev stage comes back with its previous DIDs.
  protect_stateful_resources = false

  # A db.t4g.micro allows roughly 112 connections. OpenBao takes up to 8 per
  # task, 24 across its three, and the application pools up to 70 more: sprue
  # and swarf 20 each, hilt, plc and the delegator 10 each.
  openbao_max_parallel = 8

  # OpenBao 2.7.3 ahead of prod, which stays on the module default until its
  # own change. 2.7 ships the awskms seal as a plugin, downloaded from ghcr.io
  # by each task at startup.
  openbao_image            = "openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9"
  openbao_kms_plugin_image = "ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c"

  # Both invocations re-run only when their input changes, so replacing the
  # RDS instance does not run them on its own: the fresh instance would get no
  # databases and OpenBao would never be initialised. Bump both together when
  # rebuilding dev's instance; see the appendix of docs/reset-apps.md. A
  # reset-apps run keeps the instance and needs neither. seed_trigger was
  # bumped alone twice: to move the identity and wallet keys from SSM to
  # Secrets Manager, and to create the delegator's database. vault_trigger was
  # bumped twice: to move OpenBao's root token and recovery keys there, and to
  # make OpenBao audit the X-Correlation-Id header.
  seed_trigger  = "8"
  vault_trigger = "8"
}
