locals {
  use_existing_alb  = var.existing_alb_arn != ""
  service_name      = var.service_name != "" ? var.service_name : var.stack_name
  safe_service_name = replace(replace(local.service_name, "/", "-"), ".", "-")

  ecr_repo_name      = var.ecr_repository_name != "" ? var.ecr_repository_name : local.service_name
  ecs_cluster_name   = var.ecs_cluster_name != "" ? var.ecs_cluster_name : "${local.safe_service_name}-cluster"
  ecs_service_name   = var.ecs_service_name != "" ? var.ecs_service_name : "${local.safe_service_name}-service"
  ecs_task_family    = var.ecs_task_family != "" ? var.ecs_task_family : local.safe_service_name
  tg_name            = "${substr(local.safe_service_name, 0, 29)}-tg"
  alb_name           = "${substr(local.safe_service_name, 0, 28)}-alb"
  alb_sg_name        = "${local.safe_service_name}-alb-sg"
  task_sg_name       = "${local.safe_service_name}-task-sg"
  exec_role_name     = "${local.safe_service_name}-ecs-exec-role"
  task_role_name     = "${local.safe_service_name}-ecs-task-role"
  log_group_name     = "/ecs/${local.safe_service_name}"
  listener_rule_name = "${local.ecs_service_name}-rule"

  vpc_id = local.use_existing_alb ? data.aws_lb.existing[0].vpc_id : (
    var.vpc_id != "" ? var.vpc_id : data.aws_vpc.default[0].id
  )

  alb_subnet_ids = local.use_existing_alb ? tolist(data.aws_lb.existing[0].subnets) : (
    length(var.alb_subnet_ids) > 0 ? var.alb_subnet_ids : data.aws_subnets.default[0].ids
  )

  task_subnet_ids = length(var.task_subnet_ids) > 0 ? var.task_subnet_ids : local.alb_subnet_ids

  ecr_repository_url = var.create_ecr_repository ? aws_ecr_repository.sockudo[0].repository_url : (
    var.image_uri == "" ? data.aws_ecr_repository.existing[0].repository_url : null
  )

  container_image = var.image_uri != "" ? var.image_uri : "${local.ecr_repository_url}:${var.image_tag}"

  # Optional dotenv file parsing so users can either manage env vars directly in
  # terraform.tfvars (sockudo_env) or reference an existing sockudo.env file.
  env_file_lines = var.sockudo_env_file != "" ? [
    for raw in split("\n", file(var.sockudo_env_file)) : trimspace(raw)
    if trimspace(raw) != "" && !startswith(trimspace(raw), "#") && strcontains(raw, "=")
  ] : []

  env_from_file = {
    for line in local.env_file_lines :
    trimspace(trimprefix(split("=", line)[0], "export ")) =>
    trim(join("=", slice(split("=", line), 1, length(split("=", line)))), "\"'")
  }

  # Minimal ECS/ALB runtime defaults. Values defined in config/config.toml
  # (mode, max_connections, activity_timeout, shutdown_grace_period, metrics)
  # are intentionally NOT overridden here so config.toml stays the source of truth
  # unless you explicitly override them in sockudo_env.
  default_env = {
    HOST                        = "0.0.0.0"
    PORT                        = tostring(var.container_port)
    LOG_OUTPUT_FORMAT           = "json"
    LOG_COLORS_ENABLED          = "false"
    RUST_LOG                    = "info"
    RATE_LIMITER_API_TRUST_HOPS = "1"
    RATE_LIMITER_WS_TRUST_HOPS  = "1"
  }

  merged_env_raw = merge(local.default_env, local.env_from_file, var.sockudo_env)

  # Normalize SSM parameter paths (starting with "/") into full ARNs so both
  # ECS valueFrom and scoped IAM policies work seamlessly.
  resolved_secrets = {
    for k, v in var.sockudo_secrets : k => (
      startswith(v, "/")
      ? "arn:${data.aws_partition.current.partition}:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${v}"
      : v
    )
  }

  # Strip any key that is injected from AWS Secrets Manager / SSM Parameter Store,
  # and sort keys deterministically to prevent noisy Terraform plan diffs.
  container_environment = [
    for k in sort(keys(local.merged_env_raw)) : {
      name  = k
      value = local.merged_env_raw[k]
    }
    if !contains(keys(local.resolved_secrets), k)
  ]

  container_secrets = [
    for k in sort(keys(local.resolved_secrets)) : {
      name      = k
      valueFrom = local.resolved_secrets[k]
    }
  ]

  # Extract base secret ARNs for scoped IAM execution-role permissions
  secretsmanager_arns = distinct([
    for arn in values(local.resolved_secrets) :
    join(":", slice(split(":", arn), 0, min(length(split(":", arn)), 7)))
    if strcontains(arn, ":secretsmanager:")
  ])

  ssm_parameter_arns = distinct([
    for arn in values(local.resolved_secrets) : arn
    if strcontains(arn, ":ssm:")
  ])

  active_protocol = local.use_existing_alb ? data.aws_lb_listener.existing[0].protocol : (
    var.acm_certificate_arn != "" ? "HTTPS" : "HTTP"
  )

  alb_dns_name = local.use_existing_alb ? data.aws_lb.existing[0].dns_name : aws_lb.new[0].dns_name
  public_host  = length(var.alb_host_headers) > 0 ? var.alb_host_headers[0] : local.alb_dns_name
}

# =============================================================================
# Amazon ECR Repository
# =============================================================================

resource "aws_ecr_repository" "sockudo" {
  count                = var.create_ecr_repository ? 1 : 0
  name                 = local.ecr_repo_name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name = local.ecr_repo_name
  }
}

resource "aws_ecr_lifecycle_policy" "sockudo" {
  count      = var.create_ecr_repository ? 1 : 0
  repository = aws_ecr_repository.sockudo[0].name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep the 20 most recent images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 20
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}

# =============================================================================
# CloudWatch Logs
# =============================================================================

resource "aws_cloudwatch_log_group" "sockudo" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days

  tags = {
    Name = local.log_group_name
  }
}

# =============================================================================
# IAM Roles (ECS Task Execution Role & Task Role)
# =============================================================================

data "aws_iam_policy_document" "ecs_tasks_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = local.exec_role_name
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json

  tags = {
    Name = local.exec_role_name
  }
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  count = length(local.secretsmanager_arns) > 0 || length(local.ssm_parameter_arns) > 0 ? 1 : 0

  dynamic "statement" {
    for_each = length(local.secretsmanager_arns) > 0 ? [1] : []
    content {
      effect    = "Allow"
      actions   = ["secretsmanager:GetSecretValue"]
      resources = local.secretsmanager_arns
    }
  }

  dynamic "statement" {
    for_each = length(local.ssm_parameter_arns) > 0 ? [1] : []
    content {
      effect    = "Allow"
      actions   = ["ssm:GetParameters", "ssm:GetParameter"]
      resources = local.ssm_parameter_arns
    }
  }

  dynamic "statement" {
    for_each = length(var.ssm_kms_key_arns) > 0 ? [1] : []
    content {
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = var.ssm_kms_key_arns
    }
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  count  = length(data.aws_iam_policy_document.execution_secrets)
  name   = "${local.safe_service_name}-secrets-read"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets[0].json
}

resource "aws_iam_role" "task" {
  name               = local.task_role_name
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume_role.json

  tags = {
    Name = local.task_role_name
  }
}

# =============================================================================
# Security Groups
# =============================================================================

resource "aws_security_group" "alb" {
  count       = local.use_existing_alb ? 0 : 1
  name        = local.alb_sg_name
  description = "ALB ingress for ${local.service_name}"
  vpc_id      = local.vpc_id

  tags = {
    Name = local.alb_sg_name
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  count             = local.use_existing_alb ? 0 : 1
  security_group_id = aws_security_group.alb[0].id
  description       = "Allow HTTP to ALB"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = var.alb_ingress_cidr

  tags = {
    Name = "${local.alb_sg_name}-http-in"
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  count             = !local.use_existing_alb && var.acm_certificate_arn != "" ? 1 : 0
  security_group_id = aws_security_group.alb[0].id
  description       = "Allow HTTPS/WSS to ALB"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.alb_ingress_cidr

  tags = {
    Name = "${local.alb_sg_name}-https-in"
  }
}

resource "aws_vpc_security_group_egress_rule" "alb_egress" {
  count             = local.use_existing_alb ? 0 : 1
  security_group_id = aws_security_group.alb[0].id
  description       = "Allow outbound from ALB"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = {
    Name = "${local.alb_sg_name}-all-out"
  }
}

resource "aws_security_group" "task" {
  name        = local.task_sg_name
  description = "ECS Fargate tasks for ${local.service_name} (ALB ingress only)"
  vpc_id      = local.vpc_id

  tags = {
    Name = local.task_sg_name
  }
}

# Allow traffic on container_port ONLY from the existing ALB's security group(s)
resource "aws_vpc_security_group_ingress_rule" "task_from_existing_alb" {
  for_each                     = local.use_existing_alb ? toset(data.aws_lb.existing[0].security_groups) : toset([])
  security_group_id            = aws_security_group.task.id
  description                  = "Allow Sockudo traffic from existing ALB SG ${each.value}"
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
  referenced_security_group_id = each.value

  tags = {
    Name = "${local.task_sg_name}-from-${each.value}"
  }
}

# Allow traffic on container_port ONLY from the newly created ALB's security group
resource "aws_vpc_security_group_ingress_rule" "task_from_new_alb" {
  count                        = local.use_existing_alb ? 0 : 1
  security_group_id            = aws_security_group.task.id
  description                  = "Allow Sockudo traffic from ALB"
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
  referenced_security_group_id = aws_security_group.alb[0].id

  tags = {
    Name = "${local.task_sg_name}-from-alb"
  }
}

resource "aws_vpc_security_group_egress_rule" "task_all_outbound" {
  security_group_id = aws_security_group.task.id
  description       = "Allow outbound (ECR, CloudWatch, Redis, DB, webhooks)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = {
    Name = "${local.task_sg_name}-all-out"
  }
}

# Optional private Prometheus scraping on metrics_port (9601) — never exposed via ALB
resource "aws_vpc_security_group_ingress_rule" "task_metrics_cidr" {
  for_each          = var.metrics_port > 0 ? toset(var.metrics_ingress_cidrs) : toset([])
  security_group_id = aws_security_group.task.id
  description       = "Allow Prometheus metrics scrape from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = var.metrics_port
  to_port           = var.metrics_port
  cidr_ipv4         = each.value

  tags = {
    Name = "${local.task_sg_name}-metrics-cidr"
  }
}

resource "aws_vpc_security_group_ingress_rule" "task_metrics_sg" {
  for_each                     = var.metrics_port > 0 ? toset(var.metrics_ingress_security_group_ids) : toset([])
  security_group_id            = aws_security_group.task.id
  description                  = "Allow Prometheus metrics scrape from SG ${each.value}"
  ip_protocol                  = "tcp"
  from_port                    = var.metrics_port
  to_port                      = var.metrics_port
  referenced_security_group_id = each.value

  tags = {
    Name = "${local.task_sg_name}-metrics-${each.value}"
  }
}

# =============================================================================
# Target Group & ALB Wiring (Existing Listener Rule OR New Dedicated ALB)
# =============================================================================

resource "aws_lb_target_group" "sockudo" {
  name                 = local.tg_name
  port                 = var.container_port
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = local.vpc_id
  deregistration_delay = var.alb_deregistration_delay

  health_check {
    enabled             = true
    protocol            = "HTTP"
    path                = var.health_check_path
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = {
    Name = local.tg_name
  }
}

# Attach a listener rule to the existing shared ALB without modifying the ALB itself
resource "aws_lb_listener_rule" "existing_alb" {
  count        = local.use_existing_alb ? 1 : 0
  listener_arn = data.aws_lb_listener.existing[0].arn
  priority     = var.alb_rule_priority

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.sockudo.arn
  }

  dynamic "condition" {
    for_each = length(var.alb_host_headers) > 0 ? [1] : []
    content {
      host_header {
        values = var.alb_host_headers
      }
    }
  }

  dynamic "condition" {
    for_each = length(var.alb_path_patterns) > 0 ? [1] : []
    content {
      path_pattern {
        values = var.alb_path_patterns
      }
    }
  }

  tags = {
    Name = local.listener_rule_name
  }

  lifecycle {
    precondition {
      condition     = length(var.alb_host_headers) > 0 || length(var.alb_path_patterns) > 0
      error_message = "When reusing existing_alb_arn, set at least one of alb_host_headers (recommended) or alb_path_patterns."
    }
  }
}

# Optional dedicated ALB (created only when existing_alb_arn is empty)
resource "aws_lb" "new" {
  count              = local.use_existing_alb ? 0 : 1
  name               = local.alb_name
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb[0].id]
  subnets            = local.alb_subnet_ids
  idle_timeout       = var.alb_idle_timeout

  tags = {
    Name = local.alb_name
  }
}

resource "aws_lb_listener" "new_https" {
  count             = !local.use_existing_alb && var.acm_certificate_arn != "" ? 1 : 0
  load_balancer_arn = aws_lb.new[0].arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.acm_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.sockudo.arn
  }

  tags = {
    Name = "${local.alb_name}-https-443"
  }
}

resource "aws_lb_listener" "new_http" {
  count             = local.use_existing_alb ? 0 : 1
  load_balancer_arn = aws_lb.new[0].arn
  port              = 80
  protocol          = "HTTP"

  dynamic "default_action" {
    for_each = var.acm_certificate_arn != "" ? [1] : []
    content {
      type = "redirect"
      redirect {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
  }

  dynamic "default_action" {
    for_each = var.acm_certificate_arn == "" ? [1] : []
    content {
      type             = "forward"
      target_group_arn = aws_lb_target_group.sockudo.arn
    }
  }

  tags = {
    Name = "${local.alb_name}-http-80"
  }
}

# =============================================================================
# ECS Cluster, Task Definition & Fargate Service
# =============================================================================

resource "aws_ecs_cluster" "sockudo" {
  name = local.ecs_cluster_name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = {
    Name = local.ecs_cluster_name
  }
}

resource "aws_ecs_task_definition" "sockudo" {
  family                   = local.ecs_task_family
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = tostring(var.task_cpu)
  memory                   = tostring(var.task_memory)
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    cpu_architecture        = var.cpu_architecture
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([
    merge(
      {
        name      = "sockudo"
        image     = local.container_image
        essential = true

        portMappings = concat(
          [
            {
              name          = "sockudo-http-ws"
              containerPort = var.container_port
              hostPort      = var.container_port
              protocol      = "tcp"
            }
          ],
          var.metrics_port > 0 ? [
            {
              name          = "sockudo-metrics"
              containerPort = var.metrics_port
              hostPort      = var.metrics_port
              protocol      = "tcp"
            }
          ] : []
        )

        environment = local.container_environment
        stopTimeout = var.task_stop_timeout

        ulimits = [
          {
            name      = "nofile"
            softLimit = var.nofile_limit
            hardLimit = var.nofile_limit
          }
        ]

        # /live for container liveness so a brief broker hiccup does not restart every task at once;
        # ALB target routing uses capacity-aware /ready.
        healthCheck = {
          command     = ["CMD-SHELL", "curl -fsS http://127.0.0.1:${var.container_port}/live || exit 1"]
          interval    = 15
          timeout     = 5
          retries     = 3
          startPeriod = 20
        }

        logConfiguration = {
          logDriver = "awslogs"
          options = {
            "awslogs-group"         = aws_cloudwatch_log_group.sockudo.name
            "awslogs-region"        = var.aws_region
            "awslogs-stream-prefix" = "sockudo"
          }
        }
      },
      var.config_file != "" ? { command = ["sockudo", "--config", var.config_file] } : {},
      length(local.container_secrets) > 0 ? { secrets = local.container_secrets } : {}
    )
  ])

  tags = {
    Name = local.ecs_task_family
  }
}

resource "aws_ecs_service" "sockudo" {
  name                               = local.ecs_service_name
  cluster                            = aws_ecs_cluster.sockudo.id
  task_definition                    = aws_ecs_task_definition.sockudo.arn
  desired_count                      = var.desired_count
  launch_type                        = "FARGATE"
  platform_version                   = "LATEST"
  health_check_grace_period_seconds  = var.health_check_grace_period_seconds
  enable_execute_command             = true
  propagate_tags                     = "SERVICE"
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.task_subnet_ids
    security_groups  = [aws_security_group.task.id]
    assign_public_ip = var.assign_public_ip
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.sockudo.arn
    container_name   = "sockudo"
    container_port   = var.container_port
  }

  tags = {
    Name = local.ecs_service_name
  }

  depends_on = [
    aws_lb_listener_rule.existing_alb,
    aws_lb_listener.new_http,
    aws_lb_listener.new_https,
  ]
}
