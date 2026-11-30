# =============================================================================
# Core Deployment Settings
# =============================================================================

variable "aws_region" {
  description = "AWS region to deploy Sockudo into (must match existing_alb_arn if reusing an ALB)."
  type        = string
  default     = "ap-southeast-1"
}

variable "aws_profile" {
  description = "Optional AWS CLI named profile from ~/.aws/credentials or ~/.aws/config. Leave null/empty to use the default credential chain or AWS_PROFILE env var."
  type        = string
  default     = null
}

variable "stack_name" {
  description = "Base prefix used for naming AWS resources (cluster, service, target group, IAM roles, logs)."
  type        = string
  default     = "sockudo"

  validation {
    condition     = can(regex("^[a-zA-Z0-9-]{1,24}$", var.stack_name))
    error_message = "stack_name must be 1-24 alphanumeric or hyphen characters."
  }
}

variable "service_name" {
  description = "Optional custom service name used for ECR, ECS, and the Service tag. Defaults to stack_name."
  type        = string
  default     = ""

  validation {
    condition     = var.service_name == "" || can(regex("^[a-zA-Z0-9._/-]{1,64}$", var.service_name))
    error_message = "service_name must be 1-64 characters matching [a-zA-Z0-9._/-]."
  }
}

variable "tags" {
  description = "Additional AWS resource tags applied to all Terraform-managed resources."
  type        = map(string)
  default     = {}
}

# =============================================================================
# ALB Settings (Reuse Existing Shared ALB or Create New ALB)
# =============================================================================

variable "existing_alb_arn" {
  description = "ARN of an existing ALB to reuse (read-only data lookup; Terraform will NOT modify or delete the ALB). Leave empty to create a new ALB."
  type        = string
  default     = ""
}

variable "alb_listener_arn" {
  description = "Optional explicit listener ARN on existing_alb_arn. When empty, Terraform looks up the listener by alb_listener_port."
  type        = string
  default     = ""
}

variable "alb_listener_port" {
  description = "Listener port on existing_alb_arn to attach Sockudo's routing rule to (e.g. 443 for HTTPS/WSS or 80 for HTTP/WS)."
  type        = number
  default     = 443
}

variable "alb_host_headers" {
  description = "Host header(s) for the ALB listener rule when reusing existing_alb_arn (recommended, e.g. [\"ws.example.com\"])."
  type        = list(string)
  default     = []
}

variable "alb_path_patterns" {
  description = "Optional path pattern(s) for the ALB listener rule when reusing existing_alb_arn (e.g. [\"/app/*\", \"/apps/*\", \"/ready\", \"/up\"])."
  type        = list(string)
  default     = []
}

variable "alb_rule_priority" {
  description = "Optional numeric priority (1-50000) for the existing ALB listener rule. Leave null to let AWS pick the next available priority."
  type        = number
  default     = null
}

variable "acm_certificate_arn" {
  description = "Optional ACM certificate ARN (used only when creating a new ALB) to enable HTTPS/WSS on 443 with HTTP->HTTPS redirect."
  type        = string
  default     = ""
}

variable "alb_ingress_cidr" {
  description = "CIDR block allowed to connect to a newly created ALB (ignored when reusing existing_alb_arn)."
  type        = string
  default     = "0.0.0.0/0"
}

variable "alb_idle_timeout" {
  description = "ALB idle timeout in seconds (must exceed Sockudo ACTIVITY_TIMEOUT=120 for quiet WebSockets)."
  type        = number
  default     = 180
}

variable "alb_deregistration_delay" {
  description = "Target Group deregistration delay in seconds during rolling deploys."
  type        = number
  default     = 30
}

# =============================================================================
# Networking Overrides
# =============================================================================

variable "vpc_id" {
  description = "VPC ID (auto-discovered from existing_alb_arn, or default VPC when creating a new ALB)."
  type        = string
  default     = ""
}

variable "alb_subnet_ids" {
  description = "Public subnet IDs for a newly created ALB (ignored when reusing existing_alb_arn)."
  type        = list(string)
  default     = []
}

variable "task_subnet_ids" {
  description = "Subnet IDs for ECS Fargate tasks. Defaults to the ALB subnets when left empty."
  type        = list(string)
  default     = []
}

variable "assign_public_ip" {
  description = "Assign public IP to Fargate tasks. Set false when placing tasks in private subnets with a NAT Gateway or VPC endpoints."
  type        = bool
  default     = true
}

# =============================================================================
# Container Image & ECS Fargate Sizing
# =============================================================================

variable "create_ecr_repository" {
  description = "Create an Amazon ECR repository for Sockudo images. Set false to reuse an existing ECR repo (by ecr_repository_name) or pass image_uri."
  type        = bool
  default     = true
}

variable "ecr_repository_name" {
  description = "Custom ECR repository name (defaults to service_name, or stack_name if service_name is empty)."
  type        = string
  default     = ""
}

variable "ecs_cluster_name" {
  description = "Custom ECS cluster name (defaults to \"<service_name>-cluster\")."
  type        = string
  default     = ""
}

variable "ecs_service_name" {
  description = "Custom ECS service name (defaults to \"<service_name>-service\")."
  type        = string
  default     = ""
}

variable "ecs_task_family" {
  description = "Custom ECS task definition family name (defaults to service_name)."
  type        = string
  default     = ""
}

variable "image_uri" {
  description = "Optional full container image URI (overrides the Terraform-managed ECR repo + image_tag)."
  type        = string
  default     = ""
}

variable "image_tag" {
  description = "Image tag to deploy from the ECR repository when image_uri is empty."
  type        = string
  default     = "latest"
}

variable "cpu_architecture" {
  description = "Fargate CPU architecture: X86_64 or ARM64 (AWS Graviton)."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "cpu_architecture must be X86_64 or ARM64."
  }
}

variable "task_cpu" {
  description = "Fargate task CPU units (256, 512, 1024, 2048, 4096)."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Fargate task memory in MiB (must be a valid Fargate pairing for task_cpu)."
  type        = number
  default     = 1024
}

variable "desired_count" {
  description = "Desired number of running Sockudo Fargate tasks."
  type        = number
  default     = 1
}

variable "container_port" {
  description = "Sockudo HTTP/WebSocket listening port."
  type        = number
  default     = 6001
}

variable "config_file" {
  description = "Optional path to the Sockudo config file inside the container (e.g. \"/app/config/config.toml\"). When set, overrides the Dockerfile default CMD (which uses /app/config/config.json)."
  type        = string
  default     = ""
}

variable "metrics_port" {
  description = "Prometheus metrics port exposed inside the task (matches [metrics].port in config.toml). Set 0 to omit the metrics port mapping."
  type        = number
  default     = 9601
}

variable "metrics_ingress_cidrs" {
  description = "Optional private CIDR blocks allowed to scrape metrics_port (9601). Leave empty to keep port 9601 inaccessible from outside the task."
  type        = list(string)
  default     = []
}

variable "metrics_ingress_security_group_ids" {
  description = "Optional security group IDs (e.g. Prometheus/monitoring SG) allowed to scrape metrics_port (9601)."
  type        = list(string)
  default     = []
}

variable "nofile_limit" {
  description = "Open file descriptor ulimit (soft & hard) for high WebSocket concurrency."
  type        = number
  default     = 65536
}

variable "task_stop_timeout" {
  description = "Seconds ECS waits for Sockudo graceful drain before SIGKILL (max 120)."
  type        = number
  default     = 45
}

variable "health_check_path" {
  description = "ALB target group health check path (/ready is capacity-aware; /up checks dependencies)."
  type        = string
  default     = "/ready"
}

variable "health_check_grace_period_seconds" {
  description = "Seconds ECS ignores unhealthy ALB checks after task start."
  type        = number
  default     = 60
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 14
}

# =============================================================================
# Sockudo Runtime Environment Variables & Secrets
# =============================================================================

variable "sockudo_env" {
  description = "Plaintext Sockudo environment variables injected into the ECS container. Changes show clearly in `terraform plan`."
  type        = map(string)
  default     = {}
}

variable "sockudo_env_file" {
  description = "Optional path to a dotenv file (e.g. \"../sockudo.env\") whose KEY=VALUE entries are merged below sockudo_env."
  type        = string
  default     = ""
}

variable "sockudo_secrets" {
  description = "Map of ENV_VAR_NAME => AWS Secrets Manager ARN, SSM Parameter Store ARN, or SSM parameter path starting with \"/\" (e.g. \"/opswiz/sockudo/prod/app_secret\"). Keys listed here override plaintext duplicates and grant scoped IAM read access."
  type        = map(string)
  default     = {}
}

variable "ssm_kms_key_arns" {
  description = "Optional KMS key ARNs used to decrypt SecureString SSM parameters or KMS-encrypted Secrets Manager secrets."
  type        = list(string)
  default     = []
}
