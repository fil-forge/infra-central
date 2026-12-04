# Everything in a stage that changes rarely: network, database, storage,
# ingress, OpenBao, and the Lambda that mints the stage's secrets.
#
# This composite exists so each stage root stays a short list of what differs.
# Duplicating the wiring per stage would be the fastest route to two stages
# that quietly stopped resembling each other.
#
# The bootstrap order below is the load-bearing part:
#
#   database  ->  seed  ->  openbao  ->  vault
#
# seed creates OpenBao's own database, so it must finish before OpenBao starts.
# vault configures a running OpenBao, so it cannot run until the service is up.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

module "constants" {
  source = "../shared/constants"
}

locals {
  name       = "fc-${var.stage}"
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  # Every public hostname in the stage, OpenBao's and the apps root's alike,
  # because the ingress module certifies all of them.
  public_hostnames = {
    for service, label in module.constants.public_hostname_labels :
    service => "${label}.${var.hostname_suffix}"
  }
}

module "network" {
  source = "./network"

  stage              = var.stage
  vpc_cidr           = var.vpc_cidr
  az_count           = var.az_count
  nat_gateway_per_az = var.nat_gateway_per_az
  database_subnets   = var.db_engine == "aurora"
}

# Created only for a stage that brings no seal key of its own.
module "kms" {
  source = "./kms"
  count  = var.openbao_kms_key_arn == null ? 1 : 0

  stage                   = var.stage
  deletion_window_in_days = var.protect_stateful_resources ? 30 : 7
}

moved {
  from = module.kms
  to   = module.kms[0]
}

# One of the two database modules exists, chosen by db_engine. Both export the
# same four outputs, so everything below reads local.database and neither knows
# which engine it is talking to.
module "database" {
  source = "./database"
  count  = var.db_engine == "rds" ? 1 : 0

  stage             = var.stage
  subnet_ids        = module.network.private_subnet_ids
  security_group_id = module.network.database_security_group_id

  engine_version              = var.db_engine_version
  allow_major_version_upgrade = var.db_allow_major_version_upgrade
  apply_immediately           = var.db_apply_immediately
  instance_class              = var.db_instance_class
  allocated_storage           = var.db_allocated_storage
  multi_az                    = var.db_multi_az
  backup_retention_days       = var.pitr_window_days
  deletion_protection         = var.protect_stateful_resources
  skip_final_snapshot         = !var.protect_stateful_resources
}

# The database module had no count before db_engine existed. This keeps the
# instance in staging where it is instead of replacing it.
moved {
  from = module.database
  to   = module.database[0]
}

module "aurora" {
  source = "./aurora"
  count  = var.db_engine == "aurora" ? 1 : 0

  stage             = var.stage
  subnet_ids        = module.network.database_subnet_ids
  security_group_id = module.network.database_security_group_id
  kms_key_arn       = var.db_kms_key_arn

  engine_version              = var.db_engine_version
  allow_major_version_upgrade = var.db_allow_major_version_upgrade
  apply_immediately           = var.db_apply_immediately
  instance_class              = var.db_instance_class
  instance_count              = var.db_instance_count
  backup_retention_days       = var.pitr_window_days
  deletion_protection         = var.protect_stateful_resources
  skip_final_snapshot         = !var.protect_stateful_resources
}

locals {
  database = one(concat(module.database, module.aurora))
}

# The compatibility server's site-to-site VPN. It creates nothing for a stage
# with no sites, and does not depend on the cluster below, so dropping or
# replacing the cluster keeps the tunnels' addresses and keys.
module "pandora_vpn" {
  source = "./pandora-vpn"

  stage        = var.stage
  vpc_id       = module.network.vpc_id
  sites        = local.pandora_sites
  private_cidr = module.constants.pandora_sites_private_cidr
}

# The compatibility server's database, on a cluster of its own that the
# server's appliances reach over the stage's site-to-site VPN.
module "pandora_db" {
  source = "./pandora-db"
  count  = var.pandora_db == null ? 0 : 1

  stage                    = var.stage
  vpc_id                   = module.network.vpc_id
  vpc_cidr                 = var.vpc_cidr
  availability_zones       = module.network.azs
  vpn_gateway_id           = module.pandora_vpn.vpn_gateway_id
  lambda_security_group_id = module.network.lambda_security_group_id
  kms_key_arn              = var.db_kms_key_arn
  sites                    = local.pandora_sites

  engine_version              = var.pandora_db.engine_version
  allow_major_version_upgrade = var.pandora_db.allow_major_version_upgrade
  apply_immediately           = var.pandora_db.apply_immediately
  instance_count              = var.pandora_db.instance_count
  backup_retention_days       = var.pandora_db.backup_retention_days
  protect                     = var.pandora_db.protect
}

locals {
  pandora_sites = lookup(module.constants.pandora_sites, var.stage, {})
}

# Sites without the cluster are allowed, so the cluster can be dropped while
# the tunnels stay. Left that way for long, though, the stage pays for a VPN
# with nothing behind it.
check "pandora_sites_have_a_cluster" {
  assert {
    condition     = var.pandora_db != null || length(local.pandora_sites) == 0
    error_message = "Stage ${var.stage} has compatibility server sites (${join(", ", keys(local.pandora_sites))}) but no pandora_db, so their VPN connections cost about $44 a month each with no cluster to reach. Set pandora_db, or remove the sites."
  }
}

module "appliance_machines" {
  source = "./appliance-machines"

  appliances        = var.appliances
  legacy_appliances = var.legacy_appliances
}

locals {
  appliance_regions = module.appliance_machines.regions
}

module "storage" {
  source = "./storage"

  stage            = var.stage
  force_destroy    = !var.protect_stateful_resources
  versioning       = var.protect_stateful_resources
  pitr_window_days = var.pitr_window_days
}

# The appliances' backup target. Its writer users follow appliances, so
# retiring a region also deletes the user and the key its node writes with.
module "appliance_backups" {
  source = "./appliance-backups"
  count  = var.appliance_backups == null ? 0 : 1

  stage          = var.stage
  account_id     = local.account_id
  regions        = local.appliance_regions
  retention_days = var.appliance_backups.retention_days
}

module "ingress" {
  source = "./ingress"

  stage                     = var.stage
  zone_name                 = var.zone_name
  hostname_suffix           = var.hostname_suffix
  hostnames                 = values(local.public_hostnames)
  public_subnet_ids         = module.network.public_subnet_ids
  security_group_id         = module.network.alb_security_group_id
  deletion_protection       = var.protect_stateful_resources
  enable_global_accelerator = var.enable_global_accelerator
}

resource "aws_ecs_cluster" "this" {
  name = local.name

  setting {
    name  = "containerInsights"
    value = var.container_insights ? "enabled" : "disabled"
  }
}

# The role CloudWatch Logs assumes to ship this stage's log groups to Grafana,
# and the ARN of the Firehose it ships them to. The Firehose is created by the
# regional bootstrap root; this only names it. Every module below that owns a
# log group takes the pair, and the apps root reads it from this root's outputs.
# A stage without a Firehose turns the module off and every consumer receives
# null instead of the pair.
module "log_forwarding" {
  source = "./log-forwarding"
  count  = var.enable_log_forwarding ? 1 : 0

  stage      = var.stage
  region     = local.region
  account_id = local.account_id
}

locals {
  log_forwarding = one(module.log_forwarding[*].log_forwarding)
}

module "provision" {
  source = "./provision"

  stage      = var.stage
  region     = local.region
  account_id = local.account_id

  log_forwarding = local.log_forwarding

  hostname_suffix       = var.hostname_suffix
  ingot_hostname_suffix = var.ingot_hostname_suffix
  chain                 = var.chain
  image_repository_url  = var.provision_image_repository_url
  image_digest          = var.provision_image_digest

  subnet_ids        = module.network.private_subnet_ids
  security_group_id = module.network.lambda_security_group_id

  db_host                      = local.database.address
  db_port                      = local.database.port
  db_master_secret_arn         = local.database.master_secret_arn
  db_master_secret_kms_key_arn = local.database.master_secret_kms_key_arn

  pandora_db_connection = var.pandora_db == null ? null : {
    host                      = module.pandora_db[0].address
    port                      = module.pandora_db[0].port
    master_secret_arn         = module.pandora_db[0].master_secret_arn
    master_secret_kms_key_arn = module.pandora_db[0].master_secret_kms_key_arn
  }

  openbao_address = "http://openbao.${module.network.namespace_name}:8200"
  private_cidrs   = module.network.private_subnet_cidrs


  backup_replica_region = var.backup_replica_region

  # The raw input, not local.payer_address: that falls back to an address the
  # seed phase returns, and the seed phase runs this function.
  payer_address = var.payer_address

  appliance_backups = var.appliance_backups == null ? null : {
    bucket_name = module.appliance_backups[0].bucket_name
    user_prefix = module.appliance_backups[0].user_prefix
  }
}

# Mints every identity, wallet and password, and creates the per-service
# databases. Safe to re-run at any time: nothing that already exists is
# regenerated, which is what protects the funded wallets.
resource "aws_lambda_invocation" "seed" {
  function_name = module.provision.function_name

  # The pandora host and the replica region are here so that changing either
  # re-invokes the phase. The function reads both from its environment.
  # The replica region joins the input only when set, so a stage that keeps no
  # replicas sees the same input as before replication existed.
  input = jsonencode(merge({
    phase           = "seed"
    trigger         = var.seed_trigger
    pandora_db_host = try(module.pandora_db[0].address, null)
    }, var.backup_replica_region == null ? {} : {
    backup_replica_region = var.backup_replica_region
  }))

  # Static references only: depends_on cannot read local.database, and only one
  # of the two modules exists.
  #
  # module.provision is here for its role policy. function_name depends only on
  # the function, so without it an apply that adds a grant and a phase that
  # needs it could invoke the phase first and fail with AccessDenied. Ordering
  # alone does not cover IAM propagation, so the function also retries a denied
  # replication for up to five minutes in total.
  depends_on = [module.database, module.aurora, module.pandora_db, module.provision]

  # The function echoes the region it replicated to. An image built before
  # replication existed ignores the setting and echoes nothing, and without
  # this the apply would succeed with no replica made. After publishing a
  # newer image, bump seed_trigger to re-run the phase.
  lifecycle {
    postcondition {
      condition     = var.backup_replica_region == null || try(jsondecode(self.result).backup_replica_region, null) == var.backup_replica_region
      error_message = "The seed phase did not replicate the keys to ${coalesce(var.backup_replica_region, "-")}. The provision image predates replication: publish a newer one, then bump seed_trigger."
    }
  }
}

# Restores the planner's statistics after the stage's database changes
# version, which a major upgrade discards. The engine version is in the input,
# so each version change re-invokes the phase, after the database module has
# finished upgrading. It exists only while the stage allows a major upgrade and
# applies it at once: without apply_immediately the upgrade waits for the
# maintenance window, and analyzing at apply time would analyze the old
# version. The check below warns about that case.
#
# An image built before the phase existed answers with "unknown phase" and
# fails the apply after the upgrade itself succeeded. Publish a newer image,
# pin it, and apply again; the invocation runs then.
resource "aws_lambda_invocation" "analyze" {
  count         = var.db_allow_major_version_upgrade && var.db_apply_immediately ? 1 : 0
  function_name = module.provision.function_name

  input = jsonencode({
    phase          = "analyze"
    engine_version = var.db_engine_version
  })

  depends_on = [module.database, module.aurora, aws_lambda_invocation.seed]
}

check "major_upgrade_is_analyzed" {
  assert {
    condition     = !var.db_allow_major_version_upgrade || var.db_apply_immediately
    error_message = "Stage ${var.stage} allows a major upgrade of its database without db_apply_immediately, so AWS holds a version change until the next maintenance window and this apply does not run ANALYZE. Once the upgrade has finished, run it by hand: aws lambda invoke --region ${local.region} --function-name ${module.provision.function_name} --cli-binary-format raw-in-base64-out --payload '{\"phase\":\"analyze\"}' /dev/stdout"
  }
}

# The same for the pandora cluster, whose version and switches pandora_db sets
# apart from the stage's own database. try() covers a stage without the
# cluster, where pandora_db is null.
resource "aws_lambda_invocation" "analyze_pandora" {
  count         = try(var.pandora_db.allow_major_version_upgrade && var.pandora_db.apply_immediately, false) ? 1 : 0
  function_name = module.provision.function_name

  input = jsonencode({
    phase          = "analyze"
    target         = "pandora"
    engine_version = var.pandora_db.engine_version
  })

  depends_on = [module.pandora_db, aws_lambda_invocation.seed]
}

check "pandora_major_upgrade_is_analyzed" {
  assert {
    condition     = !try(var.pandora_db.allow_major_version_upgrade, false) || try(var.pandora_db.apply_immediately, false)
    error_message = "Stage ${var.stage} allows a major upgrade of its pandora cluster without pandora_db.apply_immediately, so AWS holds a version change until the next maintenance window and this apply does not run ANALYZE. Once the upgrade has finished, run it by hand: aws lambda invoke --region ${local.region} --function-name ${module.provision.function_name} --cli-binary-format raw-in-base64-out --payload '{\"phase\":\"analyze\",\"target\":\"pandora\"}' /dev/stdout"
  }
}

module "openbao" {
  source = "./openbao"

  stage      = var.stage
  region     = local.region
  account_id = local.account_id

  image            = var.openbao_image
  kms_plugin_image = var.openbao_kms_plugin_image
  max_parallel     = var.openbao_max_parallel
  hostname         = local.public_hostnames.openbao

  cluster_arn       = aws_ecs_cluster.this.arn
  vpc_id            = module.network.vpc_id
  subnet_ids        = module.network.private_subnet_ids
  security_group_id = module.network.service_security_group_id
  alb_cidrs         = module.network.public_subnet_cidrs

  # KMS accepts an ARN wherever it takes a key id, and the seal stanza is the
  # only place OpenBao uses the id.
  kms_key_id  = coalesce(var.openbao_kms_key_arn, one(module.kms[*].key_id))
  kms_key_arn = coalesce(var.openbao_kms_key_arn, one(module.kms[*].key_arn))
  ssm_prefix  = "/forge-central/${var.stage}/openbao"

  listener_arn      = module.ingress.listener_arn
  listener_priority = 100
  route53_zone_id   = module.ingress.route53_zone_ids[local.public_hostnames.openbao]
  alb_dns_name      = module.ingress.public_dns_name
  alb_zone_id       = module.ingress.public_zone_id

  namespace_id   = module.network.namespace_id
  namespace_name = module.network.namespace_name

  log_forwarding = local.log_forwarding

  # OpenBao's database is created by the seed phase. An input rather than
  # depends_on on this module: that would defer reading OpenBao's IAM policy
  # documents to apply time whenever seed or anything upstream of it changes,
  # including every provision image bump, and the plan would show OpenBao's
  # roles and policies as updated.
  start_after = aws_lambda_invocation.seed.id
}

# Initialises OpenBao, mounts KV v2 at forge-central/hilt and the transit
# engine, and issues hilt's AppRole. The function waits out the task's cold
# start, so this is slow on the first apply of a stage and fast afterwards.
resource "aws_lambda_invocation" "vault" {
  function_name = module.provision.function_name

  # The region lists are part of the input, so committing a label is what
  # re-invokes the phase to reconcile the keys against it. The replica region
  # is here for the same reason as in seed: setting it re-invokes the phase,
  # which replicates OpenBao's root token and recovery keys. It joins the input
  # only when set, so a stage that keeps no replicas sees an unchanged input.
  #
  # The machines join the input only for a stage that lists them, so a stage on
  # legacy_appliances keeps the input its provision image was built for.
  input = jsonencode(merge({
    phase                     = "vault"
    trigger                   = var.vault_trigger
    appliance_regions         = local.appliance_regions
    retired_appliance_regions = var.retired_appliance_regions
    }, var.backup_replica_region == null ? {} : {
    backup_replica_region = var.backup_replica_region
  }, module.appliance_machines.vault_input))

  depends_on = [module.openbao]

  # An image built before OpenBao's credentials moved to Secrets Manager
  # ignores the setting and echoes nothing; without this the apply would
  # succeed with the root token and recovery keys still only in this region.
  lifecycle {
    postcondition {
      condition     = var.backup_replica_region == null || try(jsondecode(self.result).backup_replica_region, null) == var.backup_replica_region
      error_message = "The vault phase did not replicate OpenBao's credentials to ${coalesce(var.backup_replica_region, "-")}. The provision image predates that: publish a newer one, then bump vault_trigger."
    }

    # An image built before machines had tokens of their own ignores the list
    # and echoes nothing, and the apply would succeed without removing a machine
    # the stage stopped listing.
    postcondition {
      condition     = length(module.appliance_machines.vault_input) == 0 || jsonencode(try(jsondecode(self.result).appliance_machines, {})) == jsonencode(module.appliance_machines.machines)
      error_message = "The vault phase did not reconcile the appliances' machines. The provision image predates machines: publish a newer one and set it in the same change as the appliances map."
    }
  }
}
