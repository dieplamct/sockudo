output "ecr_repository_url" {
  description = "Amazon ECR repository URL for pushing Sockudo Docker images."
  value       = local.ecr_repository_url
}

output "alb_dns_name" {
  description = "ALB DNS name (point your DNS CNAME / Route53 ALIAS here when using host-header routing)."
  value       = local.alb_dns_name
}

output "http_health_url" {
  description = "Public HTTP(S) readiness endpoint."
  value       = "${lower(local.active_protocol)}://${local.public_host}${var.health_check_path}"
}

output "websocket_url" {
  description = "Public WebSocket endpoint template for Pusher/Sockudo clients."
  value       = "${local.active_protocol == "HTTPS" ? "wss" : "ws"}://${local.public_host}/app/<SOCKUDO_DEFAULT_APP_KEY>?protocol=7"
}

output "alb_idle_timeout_check" {
  description = "Checks whether the existing ALB idle timeout is high enough for Sockudo WebSockets (>= alb_idle_timeout)."
  value = local.use_existing_alb ? (
    data.aws_lb.existing[0].idle_timeout < var.alb_idle_timeout
    ? "WARNING: Existing ALB idle_timeout is ${data.aws_lb.existing[0].idle_timeout}s (< ${var.alb_idle_timeout}s). Raise it so quiet WebSockets are not dropped: aws --region ${var.aws_region} elbv2 modify-load-balancer-attributes --load-balancer-arn ${var.existing_alb_arn} --attributes Key=idle_timeout.timeout_seconds,Value=${var.alb_idle_timeout}"
    : "OK (${data.aws_lb.existing[0].idle_timeout}s)"
  ) : "Managed by Terraform (${var.alb_idle_timeout}s)"
}

output "ecs_cluster_name" {
  description = "ECS cluster name."
  value       = aws_ecs_cluster.sockudo.name
}

output "ecs_service_name" {
  description = "ECS service name."
  value       = aws_ecs_service.sockudo.name
}

output "task_definition_arn" {
  description = "Active ECS task definition ARN."
  value       = aws_ecs_task_definition.sockudo.arn
}

output "target_group_arn" {
  description = "Sockudo ALB target group ARN."
  value       = aws_lb_target_group.sockudo.arn
}

output "task_security_group_id" {
  description = "ECS Fargate task security group ID."
  value       = aws_security_group.task.id
}

output "cloudwatch_log_group" {
  description = "CloudWatch Logs group name."
  value       = aws_cloudwatch_log_group.sockudo.name
}
