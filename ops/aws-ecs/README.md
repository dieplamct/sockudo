# Sockudo on AWS ECS Fargate + ALB

Deployment tooling for running Sockudo's Docker container on **AWS ECS Fargate** behind either an **existing shared ALB** or a **new dedicated ALB**, with easy environment-variable configuration.

Two workflows are included — pick whichever fits your team:
1. **Terraform (`ops/aws-ecs/terraform/`) — Recommended** for `terraform plan` previews (exact `+ create` / `~ update` / `-/+ replace` diffs before changing AWS) and managed state.
2. **Bash CLI script (`ops/aws-ecs/deploy.sh`)** — Zero-state AWS CLI wrapper for building/pushing Docker images to ECR (`build-push`) or deploying directly.

---

## Option 1: Terraform Workflow (Recommended — with `terraform plan`)

### Prerequisites

- Terraform `>= 1.6`
- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) authenticated (`aws sts get-caller-identity` succeeds)
- Docker (to build and push the Sockudo image to ECR)

### Steps

1. **Create your local `terraform.tfvars`** (gitignored):

   ```bash
   cp ops/aws-ecs/terraform/terraform.tfvars.example ops/aws-ecs/terraform/terraform.tfvars
   ```

   Edit `ops/aws-ecs/terraform/terraform.tfvars`:
   - Set `existing_alb_arn` + `alb_host_headers` (or leave `existing_alb_arn = ""` to create a new ALB).
   - Set your Sockudo runtime variables in `sockudo_env` (or point `sockudo_env_file = "../sockudo.env"`), and put secrets in `sockudo_secrets` (AWS Secrets Manager / SSM Parameter Store ARNs).

2. **Initialize & preview changes (`terraform plan`)**:

   ```bash
   cd ops/aws-ecs/terraform
   terraform init
   terraform plan
   ```

   `terraform plan` shows every exact resource that will be **created**, **updated in-place**, or **replaced** before touching AWS. When `existing_alb_arn` is set, Terraform reads the ALB via a **read-only `data` source** — it will **never modify or delete** your shared ALB.

3. **Create the ECR repo (optional) and push your Linux Docker image**:

   ```bash
   # Create ECR repo first with Terraform (or let build-push.sh create it)
   terraform apply -target=aws_ecr_repository.sockudo -target=aws_ecr_lifecycle_policy.sockudo

   # Build Linux image (auto-reads aws_region, aws_profile, ecr_repository_name, cpu_architecture from terraform.tfvars) and push to ECR
   cd ../../..
   ./ops/aws-ecs/build-push.sh
   ```

   To push a new image later and trigger an ECS rolling deploy in one command:
   ```bash
   ./ops/aws-ecs/build-push.sh --rollout
   ```

4. **Apply the full stack**:

   ```bash
   cd ops/aws-ecs/terraform
   terraform plan
   terraform apply
   ```

   Check the `alb_idle_timeout_check` output — if your shared ALB still has AWS's default `60s` idle timeout, Terraform outputs the exact command to raise it to `180s` for quiet WebSockets.

5. **Update environment variables later**:

   Edit `sockudo_env` (or `sockudo_secrets`) in `terraform.tfvars` and run:

   ```bash
   terraform plan    # Inspect exact env var diff + new ECS task definition revision
   terraform apply   # Zero-downtime rolling update
   ```

6. **Tear down safely**:

   ```bash
   terraform destroy
   ```

   When using `existing_alb_arn`, `terraform destroy` removes **only** Sockudo's listener rule, Target Group, ECS task security group, ECS service/cluster, IAM roles, log group, and ECR repo — leaving your shared ALB untouched.

---

## Option 2: Direct Bash Script (`deploy.sh`)

```bash
cp ops/aws-ecs/deploy.env.example ops/aws-ecs/deploy.env
cp ops/aws-ecs/sockudo.env.example ops/aws-ecs/sockudo.env

./ops/aws-ecs/deploy.sh deploy       # Build + push ECR + provision/attach ALB + ECS Fargate
./ops/aws-ecs/deploy.sh update-env   # Fast env-var-only rollout (no Docker rebuild)
./ops/aws-ecs/deploy.sh build-push   # Build & push Docker image to ECR only (works great with Terraform)
./ops/aws-ecs/deploy.sh status       # ALB URL, task counts, target health, env var names
./ops/aws-ecs/deploy.sh logs         # Tail CloudWatch Logs
./ops/aws-ecs/deploy.sh destroy      # Tear down Sockudo resources (preserves EXISTING_ALB_ARN)
```

## Production Checklist

- **WebSocket idle timeout:** AWS ALBs default to `60s`, which is below Sockudo's `120s` `ACTIVITY_TIMEOUT`. Keep `idle_timeout.timeout_seconds >= 180`.
- **Secrets hygiene:** Prefer `sockudo_secrets` (Terraform) or `ops/aws-ecs/secrets.env` (`deploy.sh`) with AWS Secrets Manager / SSM Parameter Store ARNs instead of plaintext secrets.
- **Multi-task scaling (`desired_count >= 2`):** Use Amazon ElastiCache Redis/Valkey with `ADAPTER_DRIVER=redis`, `ADAPTER_FALLBACK_TO_LOCAL=false`, `CACHE_DRIVER=redis`, `QUEUE_DRIVER=redis`, and `RATE_LIMITER_DRIVER=redis`.
- **Health probes:** ECS container liveness uses `/live` (so a transient Redis blip doesn't restart every task at once), while ALB target routing uses capacity-aware `/ready`.
