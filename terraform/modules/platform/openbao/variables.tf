variable "stage" {
  type = string
}

variable "region" {
  type = string
}

variable "account_id" {
  type = string
}

variable "image" {
  description = <<-EOT
    OpenBao image, pinned by digest. fil-one/RFC#21 benchmarked the 2.6.x
    series; 2.7 needs kms_plugin_image alongside it.

    The digest for the same reason this project's own images are deployed by
    digest: a task ECS replaces at three in the morning has to pull the bytes
    the stage was reviewed against, and a tag repointed upstream must not be
    able to change that. The validation is here because the default is only the
    default, and a caller passing a bare tag would reintroduce the problem
    silently.
  EOT
  type        = string
  default     = "openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9"

  validation {
    condition     = can(regex("@sha256:[0-9a-f]{64}$", var.image))
    error_message = "The OpenBao image must be pinned by digest, as openbao/openbao:<version>@sha256:<digest>. A mutable tag lets a replacement task run bytes nobody reviewed."
  }
}

variable "kms_plugin_image" {
  description = <<-EOT
    The awskms seal plugin's OCI image, pinned by digest, for OpenBao 2.7 and
    later. Set it to null for a 2.6 image, which builds the awskms seal in.

    2.7 ships the cloud KMS seals only as plugins from openbao/openbao-plugins.
    Set, it makes every task download the plugin into /tmp at startup and run
    it from there. It also turns standby reads off, which 2.7 enables by
    default for PostgreSQL storage, and leaves out disable_mlock, which 2.7
    no longer accepts.
  EOT
  type        = string
  default     = "ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c"

  validation {
    condition     = var.kms_plugin_image == null || can(regex("@sha256:[0-9a-f]{64}$", var.kms_plugin_image))
    error_message = "The KMS plugin image must be pinned by digest, as ghcr.io/openbao/openbao-plugin-kms-aws:<version>@sha256:<digest>."
  }

  validation {
    condition     = var.kms_plugin_image != null || can(regex(":2\\.[0-6]\\.[0-9]+@sha256:", var.image))
    error_message = "OpenBao 2.7 removed the built-in awskms seal. Set kms_plugin_image alongside an image of 2.7 or later, or the tasks start without a seal and stay sealed."
  }
}

variable "port" {
  type    = number
  default = 8200
}

variable "max_parallel" {
  description = <<-EOT
    Postgres connections each OpenBao task may open. Its own default is 128,
    which is fine for a dedicated database and rude to one shared with four
    application services.

    Budget three times this, one per task, against the RDS instance's or the Aurora writer's real
    max_connections (roughly DBInstanceClassMemory/9531392, about 112 on a
    db.t4g.micro and at most about 1,800 on a db.r8g.large) alongside the
    application services' pools, which default to 20 for sprue and 10 each
    for hilt, swarf and plc. RDS Proxy is the escape hatch if the budget gets
    tight.
  EOT
  type        = number
  default     = 16

  validation {
    condition     = var.max_parallel >= 4 && var.max_parallel <= 64
    error_message = "max_parallel should stay between 4 and 64: below that OpenBao serialises under load, above it starves the application services of connections."
  }
}

variable "hostname" {
  description = "Public hostname. Regional appliances authenticate here at boot to unseal, so this cannot be internal-only."
  type        = string
}

variable "cluster_arn" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  type = list(string)
}

variable "security_group_id" {
  type = string
}

variable "kms_key_id" {
  type = string
}

variable "kms_key_arn" {
  type = string
}

variable "ssm_prefix" {
  description = "Parameter prefix for openbao, e.g. /forge-central/dev/openbao."
  type        = string
}

variable "alb_cidrs" {
  description = "The ALB's own subnets. A forwarded-for header is trusted from these addresses and from nowhere else, which is what lets OpenBao check a CIDR-bound token against the caller rather than the ALB. Widening this to the whole VPC would let any workload inside it claim an appliance's address."
  type        = list(string)
}

variable "listener_arn" {
  type = string
}

variable "listener_priority" {
  type    = number
  default = 100
}

variable "route53_zone_id" {
  type = string
}

variable "alb_dns_name" {
  type = string
}

variable "alb_zone_id" {
  type = string
}

variable "namespace_id" {
  type = string
}

variable "namespace_name" {
  type    = string
  default = "forge-central.internal"
}

variable "start_after" {
  description = "Whatever creates OpenBao's database. The task waits for it; see the ecs-service variable of the same name for why this is not a depends_on on the module call."
  type        = any
  default     = null
}

variable "enable_ui" {
  type    = bool
  default = false
}

variable "cpu" {
  type    = number
  default = 512
}

variable "memory" {
  type    = number
  default = 1024
}

variable "log_forwarding" {
  description = "Passed through to the ecs-service module. Null leaves OpenBao's log group in CloudWatch only."
  type = object({
    firehose_arn = string
    role_arn     = string
  })
  default = null
}
