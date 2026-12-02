variable "stage" {
  type = string
}

variable "zone_name" {
  description = "Existing Route53 hosted zone every public record goes into, e.g. staging.fil-forge.com. Null means each public hostname is a delegated zone of its own, which is how prod is laid out; see the ingress module."
  type        = string
  default     = null
}

variable "hostname_suffix" {
  description = "Suffix every service hostname shares, e.g. dev.fil.one."
  type        = string
}

variable "ingot_hostname_suffix" {
  description = "Suffix for region-qualified Ingot identities, e.g. latest.dev.filonecontent.com."
  type        = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "provision_image_repository_url" {
  description = "ECR repository URL from the bootstrap workspace for this stage's region."
  type        = string
}

variable "provision_image_digest" {
  description = "Manifest digest from `make publish`. Dev reads it from the committed image.auto.tfvars that command writes; prod pins it in terraform.tfvars."
  type        = string
}

variable "chain" {
  description = "Chain and contract configuration for the stage. Single source of truth: the apps workspace reads it from this workspace's outputs rather than keeping its own copy, mirroring smelt's shared smart-contracts.env."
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

variable "db_engine" {
  description = <<-EOT
    "rds" for a single RDS PostgreSQL instance in the private subnets, "aurora"
    for an Aurora PostgreSQL cluster in subnets of its own. Fixed when the
    stage is created: switching replaces the database, and with it OpenBao's
    storage.
  EOT
  type        = string
  default     = "rds"

  validation {
    condition     = contains(["rds", "aurora"], var.db_engine)
    error_message = "db_engine must be \"rds\" or \"aurora\"."
  }
}

variable "db_engine_version" {
  description = <<-EOT
    PostgreSQL release of the stage's own database. RDS takes a major version
    such as "16" and moves through its minors on its own; Aurora takes a minor
    release such as "16.15". Moving to a new major version needs
    db_allow_major_version_upgrade.
  EOT
  type        = string
}

variable "db_allow_major_version_upgrade" {
  description = <<-EOT
    Lets a change of db_engine_version upgrade the stage's own database to a
    new major version, in place. A stage that keeps data it cannot lose turns
    it on only in the pull request that upgrades it. With db_apply_immediately
    also on, the provision Lambda runs ANALYZE in every central database after
    each version change. Without it, the upgrade waits for the next maintenance
    window, ANALYZE does not run, and the plan warns that it has to be run by
    hand. See docs/decisions/2026-11-database-major-upgrades.md.
  EOT
  type        = bool
  default     = false
}

variable "db_apply_immediately" {
  description = <<-EOT
    Applies every change to the stage's own database at once. Off, AWS holds a
    change that needs a restart or an outage, such as a version or class
    change, until the next maintenance window. An upgrade pull request turns it
    on beside db_allow_major_version_upgrade, so the outage starts when the
    apply runs.
  EOT
  type        = bool
  default     = false
}

variable "db_kms_key_arn" {
  description = "Customer-managed key for the Aurora cluster. Required with db_engine = \"aurora\"; the RDS instance uses the account's default RDS key."
  type        = string
  default     = null

  validation {
    condition     = var.db_engine != "aurora" || var.db_kms_key_arn != null
    error_message = "db_engine = \"aurora\" needs db_kms_key_arn."
  }
}

variable "pandora_db" {
  description = <<-EOT
    The SpiderOak compatibility server's pandora cluster, or null for a stage
    without one. It uses db_kms_key_arn, and needs the stage to have sites in
    the shared constants module's pandora_sites, because the appliances
    reach it only over the stage's VPN. See docs/pandora-vpn.md.

    engine_version is the cluster's Aurora PostgreSQL minor release, set apart
    from the stage's own database. allow_major_version_upgrade and
    apply_immediately work as db_allow_major_version_upgrade and
    db_apply_immediately do for the stage's own database, for this cluster
    alone: with both on, a new major engine_version upgrades the cluster in
    place and the provision Lambda then runs ANALYZE in the pandora database.
    Both default to off.
  EOT
  type = object({
    engine_version              = string
    instance_count              = number
    backup_retention_days       = number
    protect                     = bool
    allow_major_version_upgrade = optional(bool, false)
    apply_immediately           = optional(bool, false)
  })
  default = null

  validation {
    condition     = var.pandora_db == null || var.db_kms_key_arn != null
    error_message = "pandora_db needs db_kms_key_arn, the key its cluster is encrypted with."
  }
}

variable "openbao_kms_key_arn" {
  description = "Customer-managed key OpenBao seals with, for a stage whose key must outlive this module. When null, the module creates one that is destroyed with the stage."
  type        = string
  default     = null
}

variable "db_instance_class" {
  description = "The RDS instance's class, or the class of every Aurora instance. The aurora module rejects burstable classes."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_instance_count" {
  description = "Aurora only: the writer plus its readers."
  type        = number
  default     = 2
}

variable "db_allocated_storage" {
  description = "RDS only. Aurora storage grows on its own."
  type        = number
  default     = 20
}

variable "db_multi_az" {
  description = "RDS only. An Aurora cluster's high availability comes from db_instance_count."
  type        = bool
  default     = true
}

variable "pitr_window_days" {
  description = "How far back the stage can be restored: the database's backup retention, and how long Sprue's buckets keep noncurrent object versions. Keeping them equal means both can be restored to the same point. 1 to 35."
  type        = number
  default     = 7
}

variable "protect_stateful_resources" {
  description = "Deletion protection on the database and the ALB, a final snapshot on destroy, buckets that refuse to be destroyed while they hold objects, and, unless sprue_bucket_versioning says otherwise, versioning on Sprue's buckets. Losing the database means losing OpenBao's storage and with it every appliance's ability to unseal."
  type        = bool
  default     = true
}

variable "sprue_bucket_versioning" {
  description = "Versioning on Sprue's buckets, which keeps previous object versions for pitr_window_days. Null follows protect_stateful_resources. Set it to true on a stage that can be rebuilt and still restores its buckets to the point in time its database is restored to."
  type        = bool
  default     = null
}

variable "az_count" {
  description = "Availability zones the stage spans. Two is the minimum RDS multi-AZ and the ALB require. Read the network module's variable of the same name before changing this on a stage that exists: it is a create-time decision, and getting it wrong replaces the database."
  type        = number
  default     = 2
}

variable "nat_gateway_per_az" {
  description = "One NAT gateway per availability zone instead of a single shared one. Removes the stage's one egress point of failure at roughly az_count times the cost, and unlike az_count is safe to change on a live stage."
  type        = bool
  default     = false
}

variable "enable_global_accelerator" {
  description = "Front the ALB with Global Accelerator for static anycast addresses and edge termination. Worth its standing charge on a stage regional appliances dial into, not on one nothing does."
  type        = bool
  default     = false
}

variable "enable_log_forwarding" {
  description = "Ship every log group in the stage to Grafana through the Firehose the regional bootstrap root created for it. That Firehose exists only for stages in the constants module's stage lists, so a personal sandbox stage sets this to false or its first apply fails creating the subscription filters."
  type        = bool
  default     = true
}

variable "openbao_image" {
  description = "OpenBao image, pinned by digest so a replacement task can never pull different bytes. The openbao module requires the digest."
  type        = string
  default     = "openbao/openbao:2.6.0@sha256:900bb64d0671cd1d82b693c56206f7263b582445f3a3bb6ba6e5213f524a6653"
}

variable "openbao_kms_plugin_image" {
  description = "The awskms seal plugin's OCI image, pinned by digest. Required with an openbao_image of 2.7 or later, which no longer builds the seal in; null for 2.6. See the openbao module's kms_plugin_image."
  type        = string
  default     = null
}

variable "openbao_max_parallel" {
  description = "Postgres connections each of the three OpenBao tasks may open. Budget three times this against the RDS instance's or the Aurora writer's max_connections alongside the application services."
  type        = number
  default     = 16
}

variable "container_insights" {
  type    = bool
  default = false
}

variable "backup_replica_region" {
  description = "Region the seed phase replicates every identity and wallet secret to, and the vault phase replicates OpenBao's root token and recovery keys to, normally module.constants.dr_region. Null keeps no replicas."
  type        = string
  default     = null
}

variable "seed_trigger" {
  description = "Change to force the seed phase to run again."
  type        = string
  default     = "1"
}

variable "appliances" {
  description = "The appliances this stage serves: each region label and its node's egress IPv4 address. Each region gets a transit key its node's OpenBao seals against and, in a stage that takes backups, a writer user. The address is the only source the signing service admits for that node and what its unseal token is bound to."
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([
      for address in values(var.appliances) : can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", address)) && can(cidrhost("${address}/32", 0))
    ])
    error_message = "Each appliances value must be a bare IPv4 address, without a prefix length."
  }

  # A retired region's node must lose its signer access along with its unseal key.
  validation {
    condition     = length(setintersection(keys(var.appliances), var.retired_appliance_regions)) == 0
    error_message = "A region in retired_appliance_regions must not stay in appliances. Retiring a region removes its entry, address included."
  }
}

variable "retired_appliance_regions" {
  description = "Region labels whose appliance has been retired. The vault phase revokes the node's unseal token and destroys its transit key, and a label named by neither list fails the phase, so a retired label has to stay here rather than being deleted."
  type        = list(string)
  default     = []
}

variable "appliance_backups" {
  description = <<-EOT
    The bucket appliances push their database and OpenBao backups to, and a
    writer user for each region in appliances. Null for a stage whose
    appliances take no backups. retention_days is how long each backup is locked
    in compliance mode. See docs/decisions/2026-11-appliance-backup-target.md.
  EOT
  type = object({
    retention_days = number
  })
  default = null
}

variable "vault_trigger" {
  description = "Change to force the vault phase to run again, for example after rotating hilt's AppRole."
  type        = string
  default     = "1"
}
