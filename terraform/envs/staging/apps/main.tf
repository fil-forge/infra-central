# Staging apps: the six ECS services.
#
# Reads the platform root's state rather than re-deriving anything, so a routine
# image bump plans in seconds and never touches the database. The `needs:` edge in
# .github/workflows/check-and-deploy.yml is what keeps the two in order: both are applied on
# every push to main, and this one has to wait for the outputs it reads.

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

variable "image_digests" {
  description = "Pinned per service in terraform.tfvars. Every published image is bumped here automatically and applied on the push to main, and a digest keeps a replacement task on the build that was merged."
  type = object({
    sprue           = string
    hilt            = string
    swarf           = string
    delegator       = string
    signing_service = string
    plc             = string
  })
}

# The platform root's state, read straight from the bucket. Bucket and key are
# stated literally so they read the same as the backend block in
# envs/staging/platform/versions.tofu, which cannot take a variable. Two literals
# that have to match are easier to check than one literal and one expression.
data "terraform_remote_state" "platform" {
  backend = "s3"

  config = {
    bucket = "forge-central-tfstate-654654381893"
    key    = "staging/platform.tfstate"
    region = "us-east-2"
  }
}

locals {
  platform = data.terraform_remote_state.platform.outputs.platform
}

module "apps" {
  source = "../../../modules/apps"

  stage           = local.platform.stage
  hostname_suffix = local.platform.hostname_suffix

  cluster_arn       = local.platform.cluster_arn
  vpc_id            = local.platform.vpc_id
  subnet_ids        = local.platform.private_subnet_ids
  security_group_id = local.platform.service_security_group_id

  listener_arn    = local.platform.listener_arn
  route53_zone_id = local.platform.route53_zone_id
  alb_dns_name    = local.platform.alb_dns_name
  alb_zone_id     = local.platform.alb_zone_id

  namespace_id   = local.platform.namespace_id
  namespace_name = local.platform.namespace_name

  bucket_names = local.platform.bucket_names
  bucket_arns  = local.platform.bucket_arns

  openbao_internal_address = local.platform.openbao_internal_address

  # The Firehose and role the platform root created for its own log groups.
  #
  # try(), because this root plans against the platform state as last applied,
  # and a pull request that adds a key to that output plans before the key
  # exists. A missing attribute on the remote state object is an error rather
  # than a null, so without the fallback every apps plan on such a pull request
  # fails until the platform root has applied. With it the plan shows no
  # subscription filters, and the apply after apply-staging-platform creates them.
  log_forwarding = try(local.platform.log_forwarding, null)

  secret_arns = local.platform.secret_arns

  # Neither service is deployed yet. The delegator validates proofs signed by
  # these DIDs at startup, so the names have to be settled even though nothing
  # answers at them.
  indexer_did  = "did:web:indexer.${local.platform.hostname_suffix}"
  etracker_did = "did:web:etracker.${local.platform.hostname_suffix}"

  image_digests = var.image_digests

  # One home per stage: the platform workspace owns it, this one reads it.
  chain = local.platform.chain

  # The addresses in the platform root's appliances map. try() for the same
  # reason as log_forwarding: a pull request that adds the key plans here before
  # the platform root has applied it. The fallback is an empty map, which closes
  # the route: a missing output must not open the signer to every source.
  signer_allowed_sources = try(local.platform.signer_allowed_sources, {})

  # hilt registers every tenant with sprue as a customer carrying a product, so
  # a space is provisioned against a plan here as it is in prod.
  allow_provision_without_payment_plan = false

  log_level = "info"

  # At 512 CPU units sprue sat at 100% serving 60 requests/s, which held the
  # appliance to 12 catalog segments/s in the load test (sc-104). Every other
  # service keeps the module default, restated here because a map passed in
  # replaces the default whole.
  sizes = {
    sprue           = { cpu = 2048, memory = 4096 }
    hilt            = { cpu = 512, memory = 1024 }
    swarf           = { cpu = 256, memory = 512 }
    delegator       = { cpu = 256, memory = 512 }
    signing_service = { cpu = 256, memory = 512 }
    plc             = { cpu = 256, memory = 512 }
  }

  # ucantone runs up to 100 invocations of one request at once, so a single
  # batch can exhaust swarf's default pool of 10.
  swarf_postgres_max_conns = 20
}

output "service_urls" {
  value = module.apps.service_urls
}

output "service_dids" {
  value = module.apps.service_dids
}

# Read by the deploy workflow, which waits for every service in the cluster to
# reach steady state before the stage is smoke-tested.
output "cluster_arn" {
  value = local.platform.cluster_arn
}
