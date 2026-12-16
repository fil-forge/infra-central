# One Forge service: task definition, service, ALB routing, DNS and IAM.
#
# Two things here are less obvious than they look.
#
# The entrypoint wrapper exists because ECS injects secrets as environment
# variables, while hilt and swarf accept their identity key only as a file path
# and the delegator's UCAN proofs are file-only in current code. Rather than
# mounting a volume or shipping a sidecar, the container writes what it needs to
# the /tmp tmpfs at startup and then execs the real process. A binary secret
# arrives base64-encoded, because an environment variable cannot carry a NUL
# byte.
#
# The IAM scoping is per service, not per stage. Each execution role can read
# only /forge-central/<stage>/<service>/*, so a compromised sprue task cannot
# read hilt's AppRole secret_id or the delegator's transactor key.

locals {
  name = "fc-${var.stage}-${var.service}"

  # Every file-borne secret lands in one directory, so the path is a single
  # known one rather than something derived from the caller's filenames.
  #
  # Under /tmp because the task definition mounts a tmpfs there, which is what
  # lets the root filesystem be read-only. Secrets written to it live in memory
  # and never touch the task's ephemeral disk. An ephemeral volume could not do
  # this job: volumes mount root-owned with no uid or gid option, and the
  # delegator and the signing service both end their images with USER nobody,
  # whereas a tmpfs takes mode=1777 and stays writable for them.
  secret_dir = "/tmp/forge"

  # format() rather than interpolation because these are *shell* variable
  # references: the container expands $IDENTITY_PEM at startup, Terraform must
  # not try to. %% is a literal percent for printf. The destination path is
  # single-quoted, and variables.tf restricts each filename to a plain
  # basename, so the caller's value never reaches the shell as syntax.
  file_writes = concat(
    [
      for env_var, filename in var.secret_files :
      format("printf '%%s' \"$%s\" > '%s/%s' && chmod 400 '%s/%s'",
      env_var, local.secret_dir, filename, local.secret_dir, filename)
    ],
    [
      for env_var, filename in var.secret_files_base64 :
      format("printf '%%s' \"$%s\" | base64 -d > '%s/%s' && chmod 400 '%s/%s'",
      env_var, local.secret_dir, filename, local.secret_dir, filename)
    ],
  )

  wrapper_prelude = length(local.file_writes) > 0 ? join(" && ", concat(
    [format("umask 077 && mkdir -p '%s'", local.secret_dir)],
    local.file_writes,
  )) : ""

  wrapped_command = var.shell_command == null ? null : (
    local.wrapper_prelude == "" ? var.shell_command : "${local.wrapper_prelude} && exec ${var.shell_command}"
  )

  ssm_prefix_arn    = "arn:aws:ssm:${var.region}:${var.account_id}:parameter/forge-central/${var.stage}/${var.service}/*"
  secret_prefix_arn = "arn:aws:secretsmanager:${var.region}:${var.account_id}:secret:forge-central/${var.stage}/${var.service}/*"
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/forge-central/${var.stage}/${var.service}"
  retention_in_days = var.log_retention_days
}

# Ships every event in the group to the stage's Firehose, and from there to
# Grafana Loki, where the group name becomes the `aws_log_group` label. The
# group itself stays, with its retention, for `aws logs tail` and the deploy
# workflow's diagnose job.
#
# count on the object being null rather than on a field inside it: whether the
# caller passed the pair is known at plan time even when the role it names is
# created in the same apply, as it is in the platform root.
resource "aws_cloudwatch_log_subscription_filter" "grafana" {
  count = var.log_forwarding == null ? 0 : 1

  name            = "grafana-loki"
  log_group_name  = aws_cloudwatch_log_group.this.name
  filter_pattern  = ""
  destination_arn = var.log_forwarding.firehose_arn
  role_arn        = var.log_forwarding.role_arn
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([
    merge(
      {
        name      = var.service
        image     = var.image
        essential = true

        portMappings = [{
          containerPort = var.container_port
          protocol      = "tcp"
        }]

        # Nothing writes to the image. The only writable path is the tmpfs
        # below, which is memory-backed, size-capped and gone when the task is,
        # so neither a compromised process nor a careless one can leave
        # anything behind on disk. mode=1777 because Fargate mounts a tmpfs
        # root-owned and two of the images run as USER nobody; the sticky bit
        # keeps it from being a shared scratch space between them.
        readonlyRootFilesystem = true

        linuxParameters = {
          tmpfs = [{
            containerPath = "/tmp"
            size          = var.tmp_size_mib
            mountOptions  = concat(["mode=1777"], var.tmp_exec ? ["exec"] : [])
          }]
        }

        environment = [
          for key, value in var.environment : { name = key, value = value }
        ]

        secrets = [
          for key, arn in var.secrets : { name = key, valueFrom = arn }
        ]

        logConfiguration = {
          logDriver = "awslogs"
          options = merge(
            {
              "awslogs-group"         = aws_cloudwatch_log_group.this.name
              "awslogs-region"        = var.region
              "awslogs-stream-prefix" = var.service
            },
            var.log_non_blocking ? {
              "mode"            = "non-blocking"
              "max-buffer-size" = "25m"
            } : {},
          )
        }

        # ECS restarts an unhealthy container without waiting for the ALB to
        # drain it, which matters most for the services with no ALB route.
        # ECS caps startPeriod at 300 seconds; a longer start window comes
        # from health_check_retries and health_check_interval.
        healthCheck = {
          command     = ["CMD-SHELL", "${var.health_check_command} || exit 1"]
          interval    = var.health_check_interval
          timeout     = 5
          retries     = var.health_check_retries
          startPeriod = min(var.health_check_start_period, 300)
        }
      },
      local.wrapped_command == null ? {} : {
        entryPoint = ["/bin/sh", "-c"]
        command    = [local.wrapped_command]
      },
    )
  ])
}

resource "aws_ecs_service" "this" {
  name            = local.name
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  availability_zone_rebalancing = var.availability_zone_rebalancing

  # Migrations run in-process via goose for sprue, hilt, swarf, plc and the
  # delegator, and concurrent starts race on the goose advisory lock. At desired_count 1 that
  # cannot happen; above it, set the service's *_SKIP_MIGRATIONS and run them
  # deliberately.
  deployment_minimum_healthy_percent = var.desired_count > 1 ? 100 : 0
  deployment_maximum_percent         = 200

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [var.security_group_id]
    assign_public_ip = false
  }

  dynamic "load_balancer" {
    for_each = var.hostname == null ? [] : [1]

    content {
      target_group_arn = aws_lb_target_group.this[0].arn
      container_name   = var.service
      container_port   = var.container_port
    }
  }

  dynamic "service_registries" {
    for_each = var.register_internal ? [1] : []

    content {
      registry_arn = aws_service_discovery_service.this[0].arn
    }
  }

  # Gives the container time to start before the ALB starts counting failures,
  # which the Postgres-backed services need for their migrations.
  health_check_grace_period_seconds = var.hostname == null ? null : var.health_check_start_period

  depends_on = [aws_lb_listener_rule.this, var.start_after]
}
