# =============================================================================
# Read-Only Lookups (AWS Identity, Existing ALB, Listeners, or Default VPC)
# =============================================================================

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_lb" "existing" {
  count = local.use_existing_alb ? 1 : 0
  arn   = var.existing_alb_arn
}

data "aws_lb_listener" "existing" {
  count             = local.use_existing_alb ? 1 : 0
  arn               = var.alb_listener_arn != "" ? var.alb_listener_arn : null
  load_balancer_arn = var.alb_listener_arn == "" ? data.aws_lb.existing[0].arn : null
  port              = var.alb_listener_arn == "" ? var.alb_listener_port : null
}

data "aws_vpc" "default" {
  count   = !local.use_existing_alb && var.vpc_id == "" ? 1 : 0
  default = true
}

data "aws_subnets" "default" {
  count = !local.use_existing_alb && length(var.alb_subnet_ids) == 0 ? 1 : 0

  filter {
    name   = "vpc-id"
    values = [local.vpc_id]
  }
}

data "aws_ecr_repository" "existing" {
  count = !var.create_ecr_repository && var.image_uri == "" ? 1 : 0
  name  = local.ecr_repo_name
}
