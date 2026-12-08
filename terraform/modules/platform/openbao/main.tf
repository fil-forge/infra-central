# The central OpenBao.
#
# It serves hilt's tenant secrets, and under fil-one/RFC#21 it is also the root
# of trust for regional appliances: each appliance's local OpenBao seals its
# storage with seal "transit" against this instance, authenticating here at
# boot to unseal. That is why it has a public hostname rather than living only
# on the private namespace, and why its availability is load-bearing.
#
# Three departures from smelt's Vault, all forced by Fargate having no durable
# local disk and no operator at the console:
#
#   storage    Postgres on the shared RDS, not raft on a volume.
#   seal       KMS, so there is no unseal key, no 1Password item holding it,
#              and no sidecar polling to apply it.
#   auth       hilt gets an AppRole scoped to its own mount, not the root token.

locals {
  config_path = "/tmp/forge/openbao.hcl"

  # Where OpenBao downloads the KMS seal plugin when kms_plugin_image is set.
  # The entrypoint creates it, as OpenBao's plugin installation guide asks.
  plugin_directory = "${dirname(local.config_path)}/plugins"

  # What the entrypoint creates under /tmp before writing the config. The
  # plugin directory is added only with a plugin, so a 2.6 stage renders the
  # same command and keeps its task definition.
  writable_dirs = concat(
    [dirname(local.config_path)],
    var.kms_plugin_image == null ? [] : [local.plugin_directory],
  )

  # Where standbys forward requests to the active task, beside the API port.
  cluster_port = var.port + 1

  # The stanzas OpenBao 2.7 needs ahead of the seal, empty for 2.6. Spliced in
  # at the start of the seal's line, with the blank line that separates them,
  # so a 2.6 stage renders the same config byte for byte and ECS does not
  # replace its tasks.
  #
  # From 2.7 the awskms seal is a plugin. Each task downloads it into the /tmp
  # tmpfs at startup, before it unseals, and exits if the download fails. The
  # plugin's name is the seal's name, and the plugin reports the same wrapper
  # type as the built-in seal it replaces, so keys sealed under 2.6 still
  # decrypt.
  #
  # 2.7 also lets standbys answer reads for PostgreSQL storage, which gives up
  # read-after-write consistency. It stays off, so every request reaches the
  # active task as it did under 2.6.
  kms_plugin_config = var.kms_plugin_image == null ? "" : <<-HCL
    plugin_directory     = "${local.plugin_directory}"
    plugin_auto_download = true

    plugin "kms" "awskms" {
      image = "${var.kms_plugin_image}"
    }

    disable_standby_reads = true

  HCL

  # Fargate gives a task no way to lock memory, so 2.6 has to be told not to
  # try. 2.7 dropped the setting and warns about it at every start. Spliced in
  # the same way as kms_plugin_config.
  disable_mlock_config = var.kms_plugin_image == null ? "disable_mlock = true\n" : ""

  # Written by the entrypoint rather than baked into the image because the
  # connection URL carries a password, the cluster address is known only once
  # the task has an IP, and OpenBao's HCL does not interpolate environment
  # variables. The heredoc is unquoted so the shell expands those two; every
  # other value is fixed by Terraform.
  config = <<-HCL
    storage "postgresql" {
      connection_url = "$OPENBAO_POSTGRES_DSN"
      max_parallel   = "${var.max_parallel}"
      ha_enabled     = "true"
    }

    listener "tcp" {
      address         = "0.0.0.0:${var.port}"
      cluster_address = "0.0.0.0:${local.cluster_port}"
      tls_disable     = 1

      # An appliance authenticates here with a token bound to its Elastic IP,
      # and it arrives through the ALB, which connects from its own address.
      # Checking the raw connection would compare the ALB against the node's
      # address and refuse every one of those tokens at first unseal.
      #
      # The ALB appends the caller's address as the last entry of
      # X-Forwarded-For, and with no hops skipped that last entry is what the
      # listener takes as the client. A header a client sends itself arrives
      # earlier in the chain and loses to the append.
      x_forwarded_for_authorized_addrs = "${join(",", var.alb_cidrs)}"
      x_forwarded_for_hop_skips        = 0

      # hilt and the provision Lambda connect directly inside the VPC and send
      # no header, so a request without one is checked on its own address.
      # One that carries a header from anywhere but the ALB is refused rather
      # than quietly downgraded, which turns a workload trying to claim a
      # node's address into an error somebody sees.
      x_forwarded_for_reject_not_present    = false
      x_forwarded_for_reject_not_authorized = true
    }

    ${local.kms_plugin_config}seal "awskms" {
      region     = "${var.region}"
      kms_key_id = "${var.kms_key_id}"
    }

    # Who read or wrote which path, to the task's log group and on to Loki.
    # OpenBao HMACs secret values in each entry. It takes audit devices only
    # from this file and applies the stanza at every start, so an existing
    # instance gains the device at its next deployment.
    #
    # OpenBao refuses every request while its only audit device cannot write,
    # which is why the service's log driver below must never block.
    audit "file" "stdout" {
      description = "Every request and response, to the task log."
      options {
        file_path = "stdout"
      }
    }

    # Both the ALB and private DNS send requests to standbys as well as to the
    # active task, and a standby forwards each one to the active task's
    # cluster_addr. Left unset, OpenBao derives it from api_addr, which names
    # the ALB, and forwarding fails. It is https although tls_disable is set:
    # that applies to the API alone, and the cluster port always speaks mutual
    # TLS with certificates OpenBao issues itself.
    api_addr      = "https://${var.hostname}"
    cluster_addr  = "https://$OPENBAO_TASK_IP:${local.cluster_port}"
    ${local.disable_mlock_config}ui            = ${var.enable_ui}
  HCL

  # The task's own address, from the ECS task metadata endpoint. A task that
  # cannot read it stops here: as a standby it could not be forwarded to, and
  # as the active task no standby could forward to it. Whitespace is stripped
  # first so the match holds whether the JSON arrives compact or formatted.
  task_ip_command = <<-SH
    OPENBAO_TASK_IP=$(wget -q -O - "$ECS_CONTAINER_METADATA_URI_V4" | tr -d ' \t\r\n' | sed -n 's/.*"IPv4Addresses":\["\([^"]*\)".*/\1/p')
    [ -n "$OPENBAO_TASK_IP" ] || { echo "openbao: no IPv4 address in the task metadata" >&2; exit 1; }
  SH

  # exec, via dumb-init, because setting shell_command replaces the image
  # entrypoint with /bin/sh -c. Without exec, bao runs as a child of that shell
  # and never sees the SIGTERM ECS sends, so a deployment ends in a forced kill
  # once the stop timeout expires. A killed active task also keeps the HA lock
  # until it lapses, where a stopped one hands it over at once. dumb-init
  # is what upstream's entrypoint runs as PID 1 (`#!/usr/bin/dumb-init /bin/sh`)
  # to forward signals and reap children; the rest of that entrypoint only fills
  # in dev-mode flags and drops a root privilege this image never holds.
  shell_command = "exec dumb-init bao server -config=${local.config_path}"
}

module "service" {
  source = "../../shared/ecs-service"

  stage      = var.stage
  service    = "openbao"
  region     = var.region
  account_id = var.account_id

  image          = var.image
  container_port = var.port

  cluster_arn       = var.cluster_arn
  vpc_id            = var.vpc_id
  subnet_ids        = var.subnet_ids
  security_group_id = var.security_group_id

  secrets = {
    OPENBAO_POSTGRES_DSN = "arn:aws:ssm:${var.region}:${var.account_id}:parameter${var.ssm_prefix}/postgres-dsn"
  }

  # TLS terminates at the ALB, so the listener above is plaintext inside the
  # VPC. Both hilt and the provision Lambda reach it that way.
  environment = {
    BAO_ADDR = "http://127.0.0.1:${var.port}"
  }

  # The config is assembled here rather than through secret_files because it is
  # a template around a secret, not a secret in its own right. The heredoc
  # delimiter is deliberately unquoted so the shell substitutes the DSN and the
  # task's address; the config contains no other shell metacharacters.
  shell_command = join("\n", [
    local.task_ip_command,
    "umask 077",
    "mkdir -p ${join(" ", local.writable_dirs)}",
    "cat > ${local.config_path} <<EOF",
    local.config,
    "EOF",
    local.shell_command,
  ])

  # standbyok=true keeps standbys healthy in both checks. ECS replaces a task
  # that fails either one, so an active-only check would have it kill every
  # standby in turn; forwarding is what makes a standby safe to route to.
  #
  # uninitcode=200 matters: a fresh OpenBao answers /sys/health with 501 until
  # it is initialised, and the provision Lambda cannot initialise a task that
  # ECS has already killed for failing its health check. A sealed instance
  # still reports 503, because with a KMS seal that is a real fault.
  health_check_path    = "/v1/sys/health?standbyok=true&uninitcode=200"
  health_check_command = "wget -q -O - http://127.0.0.1:${var.port}/v1/sys/health?standbyok=true\\&uninitcode=200 > /dev/null"

  hostname          = var.hostname
  listener_arn      = var.listener_arn
  listener_priority = var.listener_priority
  route53_zone_id   = var.route53_zone_id
  alb_dns_name      = var.alb_dns_name
  alb_zone_id       = var.alb_zone_id

  register_internal = true
  namespace_id      = var.namespace_id
  namespace_name    = var.namespace_name

  log_forwarding = var.log_forwarding

  # The audit device writes to stdout. A blocked stdout would stop OpenBao
  # answering, so entries are dropped instead when CloudWatch falls behind.
  log_non_blocking = true

  start_after = var.start_after

  task_policies = { "service-permissions" = data.aws_iam_policy_document.seal.json }

  # One active task and two standbys, which ECS spreads across the stage's
  # availability zones. The active task holds a lock in Postgres that a standby
  # takes over once it lapses, at most 15 seconds after the active task is lost.
  desired_count = 3

  # Without it, the tasks a lost zone moved elsewhere stay there after it
  # recovers, so the next zone lost can take two of the three. ECS starts the
  # replacement before stopping the task it moves, and a stopped active task
  # hands the lock over at once.
  availability_zone_rebalancing = "ENABLED"

  # A target in a lost zone leaves the ALB's rotation after 20 seconds rather
  # than the default 90.
  alb_health_check_interval            = 10
  alb_health_check_unhealthy_threshold = 2

  cpu    = var.cpu
  memory = var.memory

  # Room for the KMS seal plugin, an 18 MB binary, and exec to run it. Both
  # stay at the module defaults while the seal is built in.
  tmp_size_mib = var.kms_plugin_image == null ? null : 64
  tmp_exec     = var.kms_plugin_image != null
}

# Unsealing is a direct KMS operation, so unlike the parameter-decryption grant
# this one carries no kms:ViaService condition.
data "aws_iam_policy_document" "seal" {
  statement {
    sid       = "UnsealWithKMS"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:DescribeKey"]
    resources = [var.kms_key_arn]
  }
}
