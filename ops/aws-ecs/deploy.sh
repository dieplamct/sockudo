#!/usr/bin/env bash
# =============================================================================
# Sockudo AWS ECS Fargate + ALB Deployment Script
#
# Builds the Sockudo Docker image, pushes it to Amazon ECR, provisions/updates
# an ECS Fargate service behind either a new ALB or an existing shared ALB
# (via listener rules), and syncs runtime configuration from env files and
# optional Secrets Manager or SSM Parameter Store ARNs.
#
# Usage:
#   ./ops/aws-ecs/deploy.sh [deploy|update-env|build-push|status|logs|destroy] [options]
#
# See ops/aws-ecs/README.md for full documentation.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# -----------------------------------------------------------------------------
# Load deploy.env first if it exists, without clobbering already-exported vars.
# -----------------------------------------------------------------------------
DEPLOY_CONFIG="${DEPLOY_CONFIG:-${SCRIPT_DIR}/deploy.env}"

load_deploy_config() {
  local cfg="$1"
  [[ -f "${cfg}" ]] || return 0
  while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
    raw_line="${raw_line%$'\r'}"
    [[ "${raw_line}" =~ ^[[:space:]]*$ ]] && continue
    [[ "${raw_line}" =~ ^[[:space:]]*# ]] && continue
    if [[ "${raw_line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      local key="${BASH_REMATCH[2]}"
      local val="${BASH_REMATCH[3]}"
      if [[ "${val}" =~ ^\"(.*)\"$ ]]; then
        val="${BASH_REMATCH[1]}"
      elif [[ "${val}" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      if [[ -z "${!key+x}" ]]; then
        export "${key}=${val}"
      fi
    fi
  done < "${cfg}"
}

usage() {
  cat <<'EOF'
Sockudo AWS ECS Fargate + ALB Deployment Script

Usage:
  ./ops/aws-ecs/deploy.sh <command> [options]

Commands:
  deploy       Build image, push to ECR, attach/provision ALB + ECS Fargate, wait for rollout (default)
  update-env   Register new Task Definition with updated env/secrets (reuses current image) and roll out
  build-push   Build Docker image and push to ECR only
  status       Show ALB URLs, service status, target health, and configured env var names
  logs         Tail CloudWatch Logs for the ECS service
  destroy      Delete Sockudo ECS resources (and only our listener rule/TG when reusing an existing ALB)

Options:
  --config <path>        Infrastructure config file (default: ops/aws-ecs/deploy.env)
  --env-file <path>      Sockudo runtime env file (default: ops/aws-ecs/sockudo.env)
  --secrets-file <path>  Optional Secrets Manager / SSM ARN map (default: ops/aws-ecs/secrets.env)
  --alb-arn <arn>        Reuse an existing ALB ARN instead of creating a new ALB
  --host <hostname>      Host header routing rule on existing ALB (e.g. ws.example.com)
  --image <uri>          Use a pre-built container image URI instead of building locally
  --yes                  Skip confirmation prompt on destroy
  --delete-ecr           Also delete the ECR repository during destroy
  -h, --help             Show this help message

Key environment / deploy.env variables:
  AWS_REGION              AWS region (auto-inferred from EXISTING_ALB_ARN if set; else us-east-1)
  STACK_NAME              Resource name prefix (default: sockudo)
  ARCH                    Container CPU arch: amd64 or arm64 (default: amd64)
  SOCKUDO_FEATURES        Cargo features for Docker build
                          (default: v2,redis,redis-cluster,postgres,mysql,dynamodb,sqs,sns,opentelemetry)
  TASK_CPU                Fargate CPU units: 256, 512, 1024, 2048, 4096 (default: 512)
  TASK_MEMORY             Fargate memory MiB (default: 1024)
  DESIRED_COUNT           Number of Fargate tasks (default: 1)
  CONTAINER_PORT          Sockudo HTTP/WS port (default: 6001)
  ALB_IDLE_TIMEOUT        Desired ALB idle timeout in seconds (default: 180; keep > ACTIVITY_TIMEOUT)
  HEALTH_CHECK_PATH       ALB target health check path (default: /ready)

Existing ALB reuse variables (set EXISTING_ALB_ARN to reuse a shared ALB):
  EXISTING_ALB_ARN                  ARN of an existing ALB to attach Sockudo's target group to
  ALB_LISTENER_ARN                  Optional listener ARN on EXISTING_ALB_ARN (auto-picks 443, else 80)
  ALB_LISTENER_PORT                 Optional listener port to match on EXISTING_ALB_ARN (e.g. 443 or 80)
  ALB_HOST_HEADER                   Comma-separated hostname(s) for listener rule (e.g. ws.example.com)
  ALB_PATH_PATTERNS                 Optional comma-separated path patterns (e.g. /app/*,/apps/*,/ready,/up)
  ALB_RULE_PRIORITY                 Optional rule priority 1-50000 (auto-picks next free >= 100 if unset)
  ALB_USE_DEFAULT_ACTION            Set true ONLY if you want to overwrite the existing listener default action
  UPDATE_EXISTING_ALB_IDLE_TIMEOUT  Set true to raise existing ALB idle_timeout if currently < ALB_IDLE_TIMEOUT

New ALB variables (used only when EXISTING_ALB_ARN is unset):
  ACM_CERTIFICATE_ARN     Optional ACM cert ARN to enable HTTPS/WSS (443) + HTTP->HTTPS redirect
  VPC_ID                  Target VPC ID (auto-discovers default VPC if unset)
  ALB_SUBNET_IDS          Comma-separated public subnet IDs for ALB (auto-discovered if unset)
  TASK_SUBNET_IDS         Comma-separated subnet IDs for ECS tasks (defaults to ALB subnets)
  ASSIGN_PUBLIC_IP        ENABLED or DISABLED for ECS tasks (default: ENABLED)
EOF
}

COMMAND="deploy"
if [[ $# -gt 0 && ! "$1" =~ ^- ]]; then
  COMMAND="$1"
  shift
fi

CLI_ENV_FILE=""
CLI_SECRETS_FILE=""
CLI_IMAGE_URI=""
CLI_ALB_ARN=""
CLI_HOST_HEADER=""
AUTO_APPROVE="false"
DELETE_ECR="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      DEPLOY_CONFIG="$2"
      shift 2
      ;;
    --env-file)
      CLI_ENV_FILE="$2"
      shift 2
      ;;
    --secrets-file)
      CLI_SECRETS_FILE="$2"
      shift 2
      ;;
    --alb-arn)
      CLI_ALB_ARN="$2"
      shift 2
      ;;
    --host)
      CLI_HOST_HEADER="$2"
      shift 2
      ;;
    --image)
      CLI_IMAGE_URI="$2"
      shift 2
      ;;
    --yes|-y)
      AUTO_APPROVE="true"
      shift
      ;;
    --delete-ecr)
      DELETE_ECR="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

load_deploy_config "${DEPLOY_CONFIG}"

EXISTING_ALB_ARN="${CLI_ALB_ARN:-${EXISTING_ALB_ARN:-}}"
ALB_HOST_HEADER="${CLI_HOST_HEADER:-${ALB_HOST_HEADER:-}}"
ALB_LISTENER_ARN="${ALB_LISTENER_ARN:-}"
ALB_LISTENER_PORT="${ALB_LISTENER_PORT:-}"
ALB_PATH_PATTERNS="${ALB_PATH_PATTERNS:-}"
ALB_RULE_PRIORITY="${ALB_RULE_PRIORITY:-}"
ALB_USE_DEFAULT_ACTION="${ALB_USE_DEFAULT_ACTION:-false}"
UPDATE_EXISTING_ALB_IDLE_TIMEOUT="${UPDATE_EXISTING_ALB_IDLE_TIMEOUT:-false}"

# Infer or validate AWS_REGION from EXISTING_ALB_ARN if provided
if [[ -n "${EXISTING_ALB_ARN}" ]]; then
  ALB_ARN_REGION="$(printf '%s' "${EXISTING_ALB_ARN}" | awk -F: '{print $4}')"
  if [[ -z "${ALB_ARN_REGION}" ]]; then
    echo "ERROR: Invalid EXISTING_ALB_ARN '${EXISTING_ALB_ARN}'." >&2
    exit 1
  fi
  if [[ -z "${AWS_REGION:-}" ]]; then
    AWS_REGION="${ALB_ARN_REGION}"
  elif [[ "${AWS_REGION}" != "${ALB_ARN_REGION}" ]]; then
    echo "ERROR: AWS_REGION='${AWS_REGION}' does not match EXISTING_ALB_ARN region '${ALB_ARN_REGION}'." >&2
    exit 1
  fi
fi

AWS_REGION="${AWS_REGION:-us-east-1}"
STACK_NAME="${STACK_NAME:-sockudo}"
ECR_REPO="${ECR_REPO:-${STACK_NAME}}"
IMAGE_TAG="${IMAGE_TAG:-$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)}"
ARCH="${ARCH:-amd64}"
SOCKUDO_FEATURES="${SOCKUDO_FEATURES:-v2,redis,redis-cluster,postgres,mysql,dynamodb,sqs,sns,opentelemetry}"
DOCKERFILE_PATH="${DOCKERFILE_PATH:-${REPO_ROOT}/Dockerfile}"

TASK_CPU="${TASK_CPU:-512}"
TASK_MEMORY="${TASK_MEMORY:-1024}"
DESIRED_COUNT="${DESIRED_COUNT:-1}"
CONTAINER_PORT="${CONTAINER_PORT:-6001}"
ALB_IDLE_TIMEOUT="${ALB_IDLE_TIMEOUT:-180}"
ALB_DEREGISTRATION_DELAY="${ALB_DEREGISTRATION_DELAY:-30}"
TASK_STOP_TIMEOUT="${TASK_STOP_TIMEOUT:-45}"
NOFILE_LIMIT="${NOFILE_LIMIT:-65536}"
HEALTH_CHECK_PATH="${HEALTH_CHECK_PATH:-/ready}"
HEALTH_CHECK_GRACE_PERIOD="${HEALTH_CHECK_GRACE_PERIOD:-60}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-14}"
ALB_INGRESS_CIDR="${ALB_INGRESS_CIDR:-0.0.0.0/0}"
ACM_CERTIFICATE_ARN="${ACM_CERTIFICATE_ARN:-}"

VPC_ID="${VPC_ID:-}"
ALB_SUBNET_IDS="${ALB_SUBNET_IDS:-}"
TASK_SUBNET_IDS="${TASK_SUBNET_IDS:-}"
ASSIGN_PUBLIC_IP="${ASSIGN_PUBLIC_IP:-ENABLED}"

ENV_FILE="${CLI_ENV_FILE:-${ENV_FILE:-${SCRIPT_DIR}/sockudo.env}}"
SECRETS_FILE="${CLI_SECRETS_FILE:-${SECRETS_FILE:-${SCRIPT_DIR}/secrets.env}}"
IMAGE_URI="${CLI_IMAGE_URI:-${IMAGE_URI:-}}"

# Derived AWS resource names (ALB/TG names have a 32-char limit in AWS)
SHORT_NAME="$(printf '%s' "${STACK_NAME}" | cut -c1-24)"
CLUSTER_NAME="${CLUSTER_NAME:-${STACK_NAME}-cluster}"
SERVICE_NAME="${SERVICE_NAME:-${STACK_NAME}-service}"
TASK_FAMILY="${TASK_FAMILY:-${STACK_NAME}}"
CONTAINER_NAME="${CONTAINER_NAME:-sockudo}"
ALB_NAME="${ALB_NAME:-${SHORT_NAME}-alb}"
TG_NAME="${TG_NAME:-${SHORT_NAME}-tg}"
ALB_SG_NAME="${ALB_SG_NAME:-${STACK_NAME}-alb-sg}"
TASK_SG_NAME="${TASK_SG_NAME:-${STACK_NAME}-task-sg}"
EXEC_ROLE_NAME="${EXEC_ROLE_NAME:-${STACK_NAME}-ecs-exec-role}"
TASK_ROLE_NAME="${TASK_ROLE_NAME:-${STACK_NAME}-ecs-task-role}"
LOG_GROUP_NAME="${LOG_GROUP_NAME:-/ecs/${STACK_NAME}}"

# Runtime state populated during execution
EXISTING_ALB_SG_IDS=""
ACTIVE_LISTENER_PROTOCOL=""

# Map ARCH -> Docker platform & ECS cpuArchitecture
case "${ARCH}" in
  amd64|x86_64|X86_64)
    DOCKER_PLATFORM="linux/amd64"
    ECS_CPU_ARCH="X86_64"
    ;;
  arm64|aarch64|ARM64)
    DOCKER_PLATFORM="linux/arm64"
    ECS_CPU_ARCH="ARM64"
    ;;
  *)
    echo "ERROR: Unsupported ARCH '${ARCH}'. Use 'amd64' or 'arm64'." >&2
    exit 1
    ;;
esac

log()  { printf '[sockudo-ecs] %s\n' "$*"; }
warn() { printf '[sockudo-ecs] WARNING: %s\n' "$*" >&2; }
die()  { printf '[sockudo-ecs] ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required tool '$1' is not installed or not in PATH."
}

aws_cli() {
  aws --region "${AWS_REGION}" --no-cli-pager "$@"
}

check_prerequisites() {
  require_cmd aws
  require_cmd python3
  if [[ "${COMMAND}" == "deploy" && -z "${IMAGE_URI}" ]] || [[ "${COMMAND}" == "build-push" ]]; then
    require_cmd docker
  fi
  AWS_ACCOUNT_ID="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)" \
    || die "AWS CLI is not authenticated. Run 'aws configure' or set AWS_PROFILE / credentials."
  log "Authenticated to AWS account ${AWS_ACCOUNT_ID} in region ${AWS_REGION} (stack: ${STACK_NAME})"
  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    log "Reusing existing ALB: ${EXISTING_ALB_ARN}"
  fi
}

# -----------------------------------------------------------------------------
# Env file & existing-ALB routing validation (never prints secret values)
# -----------------------------------------------------------------------------
validate_existing_alb_routing() {
  [[ -n "${EXISTING_ALB_ARN}" ]] || return 0
  if [[ -z "${ALB_HOST_HEADER}" && -z "${ALB_PATH_PATTERNS}" && "${ALB_USE_DEFAULT_ACTION}" != "true" ]]; then
    die "When reusing EXISTING_ALB_ARN, set ALB_HOST_HEADER (recommended, e.g. ws.example.com) and/or ALB_PATH_PATTERNS (e.g. /app/*,/apps/*,/ready,/up) so we attach a listener rule without overwriting existing traffic on the shared ALB.
(If this ALB is dedicated to Sockudo and you intentionally want to replace the listener default action, set ALB_USE_DEFAULT_ACTION=true.)"
  fi
}

validate_env_file() {
  [[ -f "${ENV_FILE}" ]] || die "Env file not found: ${ENV_FILE}
Copy ${SCRIPT_DIR}/sockudo.env.example to ${ENV_FILE} and configure your app settings first."

  python3 - "${ENV_FILE}" "${SECRETS_FILE}" "${DESIRED_COUNT}" "${SOCKUDO_FEATURES}" "${CONTAINER_PORT}" <<'PYEOF'
import os, sys

env_path, secrets_path, desired_str, features, container_port = sys.argv[1:6]
desired = int(desired_str)

def parse_kv(path):
    data = {}
    if not path or not os.path.isfile(path):
        return data
    with open(path, "r", encoding="utf-8") as f:
        for idx, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].lstrip()
            if "=" not in line:
                print(f"[sockudo-ecs] ERROR: Invalid line {idx} in {path} (expected KEY=VALUE)", file=sys.stderr)
                sys.exit(1)
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and ((v[0] == '"' and v[-1] == '"') or (v[0] == "'" and v[-1] == "'")):
                v = v[1:-1]
            data[k] = v
    return data

env = parse_kv(env_path)
secrets = parse_kv(secrets_path)

for bad_key in ("SOCKUDO_DEFAULT_APP_SECRET", "DATABASE_REDIS_PASSWORD", "DATABASE_POSTGRES_PASSWORD"):
    if bad_key not in secrets and env.get(bad_key) in ("CHANGE_ME_GENERATE_A_STRONG_SECRET", "CHANGE_ME"):
        print(f"[sockudo-ecs] ERROR: {bad_key} in {env_path} still has a placeholder value. Set a real secret or move it to {secrets_path}.", file=sys.stderr)
        sys.exit(1)

if env.get("PORT") and env["PORT"] != container_port:
    print(f"[sockudo-ecs] WARNING: PORT={env['PORT']} in {env_path} differs from CONTAINER_PORT={container_port}. Keeping them aligned is strongly recommended.", file=sys.stderr)

adapter = env.get("ADAPTER_DRIVER", "local").lower()
fallback = env.get("ADAPTER_FALLBACK_TO_LOCAL", "true").lower()
if desired > 1:
    if adapter == "local":
        print("[sockudo-ecs] WARNING: DESIRED_COUNT > 1 with ADAPTER_DRIVER=local splits WebSocket clients across isolated tasks. Use ADAPTER_DRIVER=redis (or nats/etc.) for multi-task deployments.", file=sys.stderr)
    if fallback not in ("false", "0", "no", "off"):
        print("[sockudo-ecs] WARNING: Set ADAPTER_FALLBACK_TO_LOCAL=false for multi-task deployments so a broken broker fails startup instead of splitting the cluster.", file=sys.stderr)

mode = env.get("ENVIRONMENT", "production").lower()
feature_set = {f.strip() for f in features.split(",") if f.strip()}
has_push = bool(feature_set & {"full", "push", "push-fcm", "push-apns", "push-webpush", "push-hms", "push-wns", "ably-compat"})
push_storage = env.get("PUSH_STORAGE_DRIVER", "memory").lower()
push_allow_mem = env.get("PUSH_ALLOW_MEMORY_DRIVERS", "false").lower() in ("true", "1", "yes", "on")
if has_push and mode == "production" and push_storage == "memory" and not push_allow_mem:
    print("[sockudo-ecs] WARNING: Built features include 'push' with ENVIRONMENT=production and memory push driver. Startup will fail unless you set PUSH_STORAGE_DRIVER (postgres/mysql/dynamodb) + PUSH_QUEUE_DRIVER (redis/sqs), or set PUSH_ALLOW_MEMORY_DRIVERS=true, or build without 'push'.", file=sys.stderr)

print(f"[sockudo-ecs] Loaded {len(env)} env var(s) from {env_path} and {len(secrets)} secret ARN(s) from {secrets_path if os.path.isfile(secrets_path) else 'none'}")
PYEOF
}

# -----------------------------------------------------------------------------
# ECR + Docker Build & Push
# -----------------------------------------------------------------------------
ensure_ecr_repo() {
  if ! aws_cli ecr describe-repositories --repository-names "${ECR_REPO}" >/dev/null 2>&1; then
    log "Creating ECR repository '${ECR_REPO}'..."
    aws_cli ecr create-repository \
      --repository-name "${ECR_REPO}" \
      --image-scanning-configuration scanOnPush=true \
      --encryption-configuration encryptionType=AES256 >/dev/null
  fi
  ECR_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${ECR_REPO}"
}

build_and_push_image() {
  ensure_ecr_repo
  IMAGE_URI="${ECR_URI}:${IMAGE_TAG}"

  log "Logging in to Amazon ECR (${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com)..."
  aws_cli ecr get-login-password | docker login --username AWS --password-stdin "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com" >/dev/null

  log "Building Docker image ${IMAGE_URI} (platform=${DOCKER_PLATFORM}, features=${SOCKUDO_FEATURES})..."
  docker build \
    --platform "${DOCKER_PLATFORM}" \
    --file "${DOCKERFILE_PATH}" \
    --build-arg "SOCKUDO_FEATURES=${SOCKUDO_FEATURES}" \
    --tag "${IMAGE_URI}" \
    --tag "${ECR_URI}:latest" \
    "${REPO_ROOT}"

  log "Pushing ${IMAGE_URI} and ${ECR_URI}:latest..."
  docker push "${IMAGE_URI}"
  docker push "${ECR_URI}:latest"
}

# -----------------------------------------------------------------------------
# Networking (VPC, Subnets, Security Groups)
# -----------------------------------------------------------------------------
resolve_network() {
  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    local alb_json
    alb_json="$(aws_cli elbv2 describe-load-balancers --load-balancer-arns "${EXISTING_ALB_ARN}" --output json)" \
      || die "Could not describe EXISTING_ALB_ARN '${EXISTING_ALB_ARN}'. Check the ARN, AWS_REGION, and IAM permissions."

    local parsed
    parsed="$(python3 - "${alb_json}" <<'PYEOF'
import json, sys
data = json.loads(sys.argv[1])
lbs = data.get("LoadBalancers", [])
if not lbs:
    sys.exit(1)
lb = lbs[0]
vpc = lb.get("VpcId", "")
dns = lb.get("DNSName", "")
subnets = ",".join(az["SubnetId"] for az in lb.get("AvailabilityZones", []) if az.get("SubnetId"))
sgs = ",".join(lb.get("SecurityGroups", []))
print(f"{vpc}\t{dns}\t{subnets}\t{sgs}")
PYEOF
)" || die "EXISTING_ALB_ARN '${EXISTING_ALB_ARN}' was not found."

    local alb_vpc alb_dns alb_subnets alb_sgs
    IFS=$'\t' read -r alb_vpc alb_dns alb_subnets alb_sgs <<< "${parsed}"

    if [[ -n "${VPC_ID}" && "${VPC_ID}" != "${alb_vpc}" ]]; then
      die "Configured VPC_ID='${VPC_ID}' does not match existing ALB VPC '${alb_vpc}'."
    fi
    VPC_ID="${alb_vpc}"
    ALB_DNS="${alb_dns}"
    ALB_SUBNET_IDS="${ALB_SUBNET_IDS:-${alb_subnets}}"
    TASK_SUBNET_IDS="${TASK_SUBNET_IDS:-${alb_subnets}}"
    EXISTING_ALB_SG_IDS="${alb_sgs}"

    log "Resolved from existing ALB: VPC=${VPC_ID}, DNS=${ALB_DNS}, ALB SGs=${EXISTING_ALB_SG_IDS}, Task subnets=${TASK_SUBNET_IDS}"
    return 0
  fi

  if [[ -z "${VPC_ID}" ]]; then
    VPC_ID="$(aws_cli ec2 describe-vpcs \
      --filters Name=is-default,Values=true \
      --query 'Vpcs[0].VpcId' --output text)"
    [[ -n "${VPC_ID}" && "${VPC_ID}" != "None" ]] \
      || die "No default VPC found in ${AWS_REGION}. Set VPC_ID and ALB_SUBNET_IDS in ${DEPLOY_CONFIG}."
    log "Using default VPC: ${VPC_ID}"
  fi

  if [[ -z "${ALB_SUBNET_IDS}" ]]; then
    # Pick one subnet per Availability Zone (ALB requires >= 2 AZs)
    ALB_SUBNET_IDS="$(aws_cli ec2 describe-subnets \
      --filters "Name=vpc-id,Values=${VPC_ID}" \
      --query 'Subnets[*].[SubnetId,AvailabilityZone]' --output text | python3 -c '
import sys
seen = set()
chosen = []
for line in sys.stdin:
    parts = line.strip().split()
    if len(parts) == 2 and parts[1] not in seen:
        seen.add(parts[1])
        chosen.append(parts[0])
print(",".join(chosen))
')"
  fi

  local subnet_count
  subnet_count="$(python3 -c 'import sys; print(len([s for s in sys.argv[1].split(",") if s.strip()]))' "${ALB_SUBNET_IDS}")"
  (( subnet_count >= 2 )) || die "ALB requires at least 2 subnets in different AZs; found '${ALB_SUBNET_IDS}'."

  if [[ -z "${TASK_SUBNET_IDS}" ]]; then
    TASK_SUBNET_IDS="${ALB_SUBNET_IDS}"
  fi
  log "Network resolved: VPC=${VPC_ID}, ALB subnets=${ALB_SUBNET_IDS}, Task subnets=${TASK_SUBNET_IDS}"
}

ensure_security_groups() {
  TASK_SG_ID="$(aws_cli ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${TASK_SG_NAME}" \
    --query 'SecurityGroups[0].GroupId' --output text)"
  if [[ -z "${TASK_SG_ID}" || "${TASK_SG_ID}" == "None" ]]; then
    log "Creating ECS task security group '${TASK_SG_NAME}'..."
    TASK_SG_ID="$(aws_cli ec2 create-security-group \
      --vpc-id "${VPC_ID}" \
      --group-name "${TASK_SG_NAME}" \
      --description "ECS Fargate tasks for ${STACK_NAME} (ALB ingress only)" \
      --query 'GroupId' --output text)"
  fi

  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    # Allow Container port ONLY from the security group(s) attached to the existing ALB
    local sg_list=()
    IFS=',' read -r -a sg_list <<< "${EXISTING_ALB_SG_IDS}"
    local sg
    for sg in "${sg_list[@]}"; do
      [[ -n "${sg}" ]] || continue
      log "Authorizing TCP ${CONTAINER_PORT} on ${TASK_SG_ID} from existing ALB SG ${sg}..."
      aws_cli ec2 authorize-security-group-ingress \
        --group-id "${TASK_SG_ID}" \
        --protocol tcp --port "${CONTAINER_PORT}" --source-group "${sg}" >/dev/null 2>&1 || true
    done
    return 0
  fi

  ALB_SG_ID="$(aws_cli ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${ALB_SG_NAME}" \
    --query 'SecurityGroups[0].GroupId' --output text)"
  if [[ -z "${ALB_SG_ID}" || "${ALB_SG_ID}" == "None" ]]; then
    log "Creating ALB security group '${ALB_SG_NAME}'..."
    ALB_SG_ID="$(aws_cli ec2 create-security-group \
      --vpc-id "${VPC_ID}" \
      --group-name "${ALB_SG_NAME}" \
      --description "ALB ingress for ${STACK_NAME}" \
      --query 'GroupId' --output text)"
  fi

  aws_cli ec2 authorize-security-group-ingress \
    --group-id "${ALB_SG_ID}" \
    --protocol tcp --port 80 --cidr "${ALB_INGRESS_CIDR}" >/dev/null 2>&1 || true
  if [[ -n "${ACM_CERTIFICATE_ARN}" ]]; then
    aws_cli ec2 authorize-security-group-ingress \
      --group-id "${ALB_SG_ID}" \
      --protocol tcp --port 443 --cidr "${ALB_INGRESS_CIDR}" >/dev/null 2>&1 || true
  fi

  # Expose Sockudo container port ONLY to the ALB security group
  aws_cli ec2 authorize-security-group-ingress \
    --group-id "${TASK_SG_ID}" \
    --protocol tcp --port "${CONTAINER_PORT}" --source-group "${ALB_SG_ID}" >/dev/null 2>&1 || true
}

# -----------------------------------------------------------------------------
# CloudWatch Logs & IAM Roles
# -----------------------------------------------------------------------------
ensure_log_group() {
  if ! aws_cli logs describe-log-groups --log-group-name-prefix "${LOG_GROUP_NAME}" \
    --query "logGroups[?logGroupName=='${LOG_GROUP_NAME}'].logGroupName" --output text | grep -qx "${LOG_GROUP_NAME}"; then
    log "Creating CloudWatch log group '${LOG_GROUP_NAME}'..."
    aws_cli logs create-log-group --log-group-name "${LOG_GROUP_NAME}"
  fi
  aws_cli logs put-retention-policy \
    --log-group-name "${LOG_GROUP_NAME}" \
    --retention-in-days "${LOG_RETENTION_DAYS}" >/dev/null
}

ensure_iam_roles() {
  local trust_policy
  trust_policy='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

  if ! aws_cli iam get-role --role-name "${EXEC_ROLE_NAME}" >/dev/null 2>&1; then
    log "Creating IAM execution role '${EXEC_ROLE_NAME}'..."
    aws_cli iam create-role \
      --role-name "${EXEC_ROLE_NAME}" \
      --assume-role-policy-document "${trust_policy}" >/dev/null
    aws_cli iam attach-role-policy \
      --role-name "${EXEC_ROLE_NAME}" \
      --policy-arn "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
    sleep 5
  fi
  EXEC_ROLE_ARN="$(aws_cli iam get-role --role-name "${EXEC_ROLE_NAME}" --query 'Role.Arn' --output text)"

  # Grant scoped Secrets Manager / SSM read access if SECRETS_FILE lists ARNs
  if [[ -f "${SECRETS_FILE}" ]]; then
    local secrets_policy
    secrets_policy="$(python3 - "${SECRETS_FILE}" <<'PYEOF'
import json, sys

sm_arns, ssm_arns = [], []
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        _, arn = line.split("=", 1)
        arn = arn.strip().strip('"').strip("'")
        if ":secretsmanager:" in arn:
            parts = arn.split(":")
            base_arn = ":".join(parts[:7]) if len(parts) > 7 else arn
            if base_arn not in sm_arns:
                sm_arns.append(base_arn)
        elif ":ssm:" in arn:
            if arn not in ssm_arns:
                ssm_arns.append(arn)

stmts = []
if sm_arns:
    stmts.append({"Effect": "Allow", "Action": ["secretsmanager:GetSecretValue"], "Resource": sm_arns})
if ssm_arns:
    stmts.append({"Effect": "Allow", "Action": ["ssm:GetParameters", "ssm:GetParameter"], "Resource": ssm_arns})
if stmts:
    print(json.dumps({"Version": "2012-10-17", "Statement": stmts}))
PYEOF
)"
    if [[ -n "${secrets_policy}" ]]; then
      log "Updating inline secrets policy on '${EXEC_ROLE_NAME}'..."
      aws_cli iam put-role-policy \
        --role-name "${EXEC_ROLE_NAME}" \
        --policy-name "${STACK_NAME}-secrets-read" \
        --policy-document "${secrets_policy}"
    fi
  fi

  if ! aws_cli iam get-role --role-name "${TASK_ROLE_NAME}" >/dev/null 2>&1; then
    log "Creating IAM task role '${TASK_ROLE_NAME}'..."
    aws_cli iam create-role \
      --role-name "${TASK_ROLE_NAME}" \
      --assume-role-policy-document "${trust_policy}" >/dev/null
    sleep 5
  fi
  TASK_ROLE_ARN="$(aws_cli iam get-role --role-name "${TASK_ROLE_NAME}" --query 'Role.Arn' --output text)"
}

# -----------------------------------------------------------------------------
# Target Group & Application Load Balancer (new or existing shared ALB)
# -----------------------------------------------------------------------------
ensure_target_group() {
  TG_ARN="$(aws_cli elbv2 describe-target-groups --names "${TG_NAME}" \
    --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
  if [[ -z "${TG_ARN}" || "${TG_ARN}" == "None" ]]; then
    log "Creating Target Group '${TG_NAME}' (VPC ${VPC_ID}, port ${CONTAINER_PORT}, health check ${HEALTH_CHECK_PATH})..."
    TG_ARN="$(aws_cli elbv2 create-target-group \
      --name "${TG_NAME}" \
      --protocol HTTP \
      --port "${CONTAINER_PORT}" \
      --vpc-id "${VPC_ID}" \
      --target-type ip \
      --health-check-protocol HTTP \
      --health-check-path "${HEALTH_CHECK_PATH}" \
      --health-check-interval-seconds 15 \
      --health-check-timeout-seconds 5 \
      --healthy-threshold-count 2 \
      --unhealthy-threshold-count 3 \
      --matcher HttpCode=200 \
      --query 'TargetGroups[0].TargetGroupArn' --output text)"
  else
    log "Updating Target Group '${TG_NAME}' health check (${HEALTH_CHECK_PATH})..."
    aws_cli elbv2 modify-target-group \
      --target-group-arn "${TG_ARN}" \
      --health-check-path "${HEALTH_CHECK_PATH}" \
      --health-check-interval-seconds 15 \
      --health-check-timeout-seconds 5 \
      --healthy-threshold-count 2 \
      --unhealthy-threshold-count 3 \
      --matcher HttpCode=200 >/dev/null
  fi

  aws_cli elbv2 modify-target-group-attributes \
    --target-group-arn "${TG_ARN}" \
    --attributes "Key=deregistration_delay.timeout_seconds,Value=${ALB_DEREGISTRATION_DELAY}" >/dev/null
}

resolve_existing_alb_listener() {
  local listeners_json
  listeners_json="$(aws_cli elbv2 describe-listeners --load-balancer-arn "${EXISTING_ALB_ARN}" --output json)"

  local selected
  selected="$(python3 - "${listeners_json}" "${ALB_LISTENER_ARN}" "${ALB_LISTENER_PORT}" <<'PYEOF'
import json, sys

data = json.loads(sys.argv[1])
want_arn = sys.argv[2].strip()
want_port = sys.argv[3].strip()
listeners = data.get("Listeners", [])
if not listeners:
    print("ERROR: No listeners found on existing ALB.", file=sys.stderr)
    sys.exit(1)

chosen = None
if want_arn:
    for l in listeners:
        if l.get("ListenerArn") == want_arn:
            chosen = l
            break
    if not chosen:
        print(f"ERROR: ALB_LISTENER_ARN '{want_arn}' not found on existing ALB.", file=sys.stderr)
        sys.exit(1)
elif want_port:
    port_int = int(want_port)
    for l in listeners:
        if l.get("Port") == port_int:
            chosen = l
            break
    if not chosen:
        print(f"ERROR: No listener on port {port_int} found on existing ALB.", file=sys.stderr)
        sys.exit(1)
else:
    # Prefer HTTPS (443), then HTTP (80), then first available listener
    by_port = {l.get("Port"): l for l in listeners}
    chosen = by_port.get(443) or by_port.get(80) or listeners[0]

print(f"{chosen['ListenerArn']}\t{chosen.get('Protocol', 'HTTP')}\t{chosen.get('Port', '')}")
PYEOF
)" || die "Failed to select a listener on existing ALB '${EXISTING_ALB_ARN}'."

  IFS=$'\t' read -r TARGET_LISTENER_ARN ACTIVE_LISTENER_PROTOCOL ACTIVE_LISTENER_PORT <<< "${selected}"
  log "Selected existing ALB listener: ${TARGET_LISTENER_ARN} (${ACTIVE_LISTENER_PROTOCOL}:${ACTIVE_LISTENER_PORT})"
}

attach_to_existing_alb() {
  ALB_ARN="${EXISTING_ALB_ARN}"
  ensure_target_group

  # Check idle timeout on the shared ALB for WebSocket compatibility
  local current_idle
  current_idle="$(aws_cli elbv2 describe-load-balancer-attributes --load-balancer-arn "${ALB_ARN}" \
    --query "Attributes[?Key=='idle_timeout.timeout_seconds'].Value | [0]" --output text)"
  if [[ -n "${current_idle}" && "${current_idle}" != "None" ]] && (( current_idle < ALB_IDLE_TIMEOUT )); then
    if [[ "${UPDATE_EXISTING_ALB_IDLE_TIMEOUT}" == "true" ]]; then
      log "Raising existing ALB idle_timeout.timeout_seconds from ${current_idle}s to ${ALB_IDLE_TIMEOUT}s..."
      aws_cli elbv2 modify-load-balancer-attributes \
        --load-balancer-arn "${ALB_ARN}" \
        --attributes "Key=idle_timeout.timeout_seconds,Value=${ALB_IDLE_TIMEOUT}" >/dev/null
    else
      warn "Existing ALB idle_timeout.timeout_seconds is ${current_idle}s (< recommended ${ALB_IDLE_TIMEOUT}s for Sockudo WebSockets). Quiet sockets may drop after ${current_idle}s."
      warn "Set UPDATE_EXISTING_ALB_IDLE_TIMEOUT=true in deploy.env, or run:"
      warn "  aws --region ${AWS_REGION} elbv2 modify-load-balancer-attributes --load-balancer-arn ${ALB_ARN} --attributes Key=idle_timeout.timeout_seconds,Value=${ALB_IDLE_TIMEOUT}"
    fi
  else
    log "Existing ALB idle_timeout.timeout_seconds is ${current_idle}s (OK for WebSockets)."
  fi

  resolve_existing_alb_listener

  if [[ -z "${ALB_HOST_HEADER}" && -z "${ALB_PATH_PATTERNS}" && "${ALB_USE_DEFAULT_ACTION}" == "true" ]]; then
    log "Updating default action on listener ${TARGET_LISTENER_ARN} -> ${TG_ARN} (ALB_USE_DEFAULT_ACTION=true)..."
    aws_cli elbv2 modify-listener \
      --listener-arn "${TARGET_LISTENER_ARN}" \
      --default-actions "Type=forward,TargetGroupArn=${TG_ARN}" >/dev/null
    return 0
  fi

  local rules_json
  rules_json="$(aws_cli elbv2 describe-rules --listener-arn "${TARGET_LISTENER_ARN}" --output json)"

  local plan_json
  plan_json="$(python3 - "${rules_json}" "${TG_ARN}" "${ALB_HOST_HEADER}" "${ALB_PATH_PATTERNS}" "${ALB_RULE_PRIORITY}" <<'PYEOF'
import json, sys

rules_data = json.loads(sys.argv[1])
tg_arn = sys.argv[2]
hosts = [h.strip() for h in sys.argv[3].split(",") if h.strip()]
paths = [p.strip() for p in sys.argv[4].split(",") if p.strip()]
want_priority = sys.argv[5].strip()

conditions = []
if hosts:
    conditions.append({"Field": "host-header", "HostHeaderConfig": {"Values": hosts}})
if paths:
    conditions.append({"Field": "path-pattern", "PathPatternConfig": {"Values": paths}})
if not conditions:
    print("ERROR: At least one of ALB_HOST_HEADER or ALB_PATH_PATTERNS is required.", file=sys.stderr)
    sys.exit(1)

existing_rule_arn = ""
used_priorities = set()
for r in rules_data.get("Rules", []):
    if r.get("IsDefault"):
        continue
    try:
        used_priorities.add(int(r["Priority"]))
    except (KeyError, ValueError):
        pass
    for act in r.get("Actions", []):
        if act.get("Type") == "forward":
            if act.get("TargetGroupArn") == tg_arn:
                existing_rule_arn = r["RuleArn"]
            for tg in act.get("ForwardConfig", {}).get("TargetGroups", []):
                if tg.get("TargetGroupArn") == tg_arn:
                    existing_rule_arn = r["RuleArn"]

priority = None
if not existing_rule_arn:
    if want_priority:
        priority = int(want_priority)
        if priority in used_priorities:
            print(f"ERROR: ALB_RULE_PRIORITY={priority} is already in use on this listener.", file=sys.stderr)
            sys.exit(1)
    else:
        p = 100
        while p in used_priorities and p < 50000:
            p += 1
        priority = p

print(json.dumps({
    "existing_rule_arn": existing_rule_arn,
    "priority": priority,
    "conditions": conditions,
    "actions": [{"Type": "forward", "TargetGroupArn": tg_arn}],
}))
PYEOF
)" || die "Failed to plan ALB listener rule."

  local existing_rule_arn rule_priority cond_file act_file
  cond_file="$(mktemp)"
  act_file="$(mktemp)"
  trap 'rm -f "${cond_file}" "${act_file}"' RETURN

  read -r existing_rule_arn rule_priority < <(python3 - "${plan_json}" "${cond_file}" "${act_file}" <<'PYEOF'
import json, sys
plan = json.loads(sys.argv[1])
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(plan["conditions"], f)
with open(sys.argv[3], "w", encoding="utf-8") as f:
    json.dump(plan["actions"], f)
print(plan["existing_rule_arn"] or "NONE", plan["priority"] or "NONE")
PYEOF
)

  if [[ "${existing_rule_arn}" != "NONE" ]]; then
    log "Updating existing listener rule ${existing_rule_arn} -> ${TG_NAME}..."
    aws_cli elbv2 modify-rule \
      --rule-arn "${existing_rule_arn}" \
      --conditions "file://${cond_file}" \
      --actions "file://${act_file}" >/dev/null
  else
    log "Creating listener rule (priority=${rule_priority}) on ${TARGET_LISTENER_ARN} -> ${TG_NAME}..."
    aws_cli elbv2 create-rule \
      --listener-arn "${TARGET_LISTENER_ARN}" \
      --priority "${rule_priority}" \
      --conditions "file://${cond_file}" \
      --actions "file://${act_file}" >/dev/null
  fi
}

ensure_alb() {
  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    attach_to_existing_alb
    return 0
  fi

  local alb_subnets=()
  IFS=',' read -r -a alb_subnets <<< "${ALB_SUBNET_IDS}"

  ALB_ARN="$(aws_cli elbv2 describe-load-balancers --names "${ALB_NAME}" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
  if [[ -z "${ALB_ARN}" || "${ALB_ARN}" == "None" ]]; then
    log "Creating Application Load Balancer '${ALB_NAME}'..."
    ALB_ARN="$(aws_cli elbv2 create-load-balancer \
      --name "${ALB_NAME}" \
      --type application \
      --scheme internet-facing \
      --subnets "${alb_subnets[@]}" \
      --security-groups "${ALB_SG_ID}" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
  fi

  ALB_DNS="$(aws_cli elbv2 describe-load-balancers --load-balancer-arns "${ALB_ARN}" \
    --query 'LoadBalancers[0].DNSName' --output text)"

  log "Setting ALB idle_timeout.timeout_seconds=${ALB_IDLE_TIMEOUT}..."
  aws_cli elbv2 modify-load-balancer-attributes \
    --load-balancer-arn "${ALB_ARN}" \
    --attributes "Key=idle_timeout.timeout_seconds,Value=${ALB_IDLE_TIMEOUT}" >/dev/null

  ensure_target_group

  local http_listener_arn
  http_listener_arn="$(aws_cli elbv2 describe-listeners --load-balancer-arn "${ALB_ARN}" \
    --query 'Listeners[?Port==`80`].ListenerArn | [0]' --output text)"

  if [[ -n "${ACM_CERTIFICATE_ARN}" ]]; then
    ACTIVE_LISTENER_PROTOCOL="HTTPS"
    local https_listener_arn
    https_listener_arn="$(aws_cli elbv2 describe-listeners --load-balancer-arn "${ALB_ARN}" \
      --query 'Listeners[?Port==`443`].ListenerArn | [0]' --output text)"
    if [[ -z "${https_listener_arn}" || "${https_listener_arn}" == "None" ]]; then
      log "Creating HTTPS (443) listener with ACM certificate..."
      aws_cli elbv2 create-listener \
        --load-balancer-arn "${ALB_ARN}" \
        --protocol HTTPS --port 443 \
        --certificates "CertificateArn=${ACM_CERTIFICATE_ARN}" \
        --ssl-policy "ELBSecurityPolicy-TLS13-1-2-2021-06" \
        --default-actions "Type=forward,TargetGroupArn=${TG_ARN}" >/dev/null
    fi
    local redirect_action='Type=redirect,RedirectConfig={Protocol=HTTPS,Port=443,StatusCode=HTTP_301}'
    if [[ -z "${http_listener_arn}" || "${http_listener_arn}" == "None" ]]; then
      log "Creating HTTP (80) -> HTTPS (443) redirect listener..."
      aws_cli elbv2 create-listener \
        --load-balancer-arn "${ALB_ARN}" \
        --protocol HTTP --port 80 \
        --default-actions "${redirect_action}" >/dev/null
    else
      aws_cli elbv2 modify-listener \
        --listener-arn "${http_listener_arn}" \
        --default-actions "${redirect_action}" >/dev/null
    fi
  else
    ACTIVE_LISTENER_PROTOCOL="HTTP"
    if [[ -z "${http_listener_arn}" || "${http_listener_arn}" == "None" ]]; then
      log "Creating HTTP (80) listener forwarding to ${TG_NAME}..."
      aws_cli elbv2 create-listener \
        --load-balancer-arn "${ALB_ARN}" \
        --protocol HTTP --port 80 \
        --default-actions "Type=forward,TargetGroupArn=${TG_ARN}" >/dev/null
    fi
  fi
}

# -----------------------------------------------------------------------------
# ECS Cluster, Task Definition & Service
# -----------------------------------------------------------------------------
ensure_ecs_cluster() {
  local status
  status="$(aws_cli ecs describe-clusters --clusters "${CLUSTER_NAME}" \
    --query 'clusters[0].status' --output text 2>/dev/null || true)"
  if [[ "${status}" != "ACTIVE" ]]; then
    log "Creating ECS cluster '${CLUSTER_NAME}'..."
    aws_cli ecs create-cluster \
      --cluster-name "${CLUSTER_NAME}" \
      --settings name=containerInsights,value=enabled >/dev/null
  fi
}

register_task_definition() {
  local image_uri="$1"
  local tmp_td
  tmp_td="$(mktemp)"
  trap 'rm -f "${tmp_td}"' RETURN

  python3 - "${tmp_td}" "${ENV_FILE}" "${SECRETS_FILE}" \
    "${TASK_FAMILY}" "${CONTAINER_NAME}" "${image_uri}" \
    "${TASK_CPU}" "${TASK_MEMORY}" "${ECS_CPU_ARCH}" \
    "${CONTAINER_PORT}" "${TASK_STOP_TIMEOUT}" "${NOFILE_LIMIT}" \
    "${EXEC_ROLE_ARN}" "${TASK_ROLE_ARN}" "${LOG_GROUP_NAME}" "${AWS_REGION}" <<'PYEOF'
import json, os, sys

(
    out_path, env_path, secrets_path,
    family, container_name, image_uri,
    cpu, memory, cpu_arch,
    port_str, stop_timeout_str, nofile_str,
    exec_role_arn, task_role_arn, log_group, region
) = sys.argv[1:17]

port = int(port_str)
stop_timeout = int(stop_timeout_str)
nofile = int(nofile_str)

def parse_kv(path):
    items = []
    seen = {}
    if not path or not os.path.isfile(path):
        return items
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].lstrip()
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and ((v[0] == '"' and v[-1] == '"') or (v[0] == "'" and v[-1] == "'")):
                v = v[1:-1]
            if k in seen:
                items[seen[k]] = (k, v)
            else:
                seen[k] = len(items)
                items.append((k, v))
    return items

env_pairs = parse_kv(env_path)
secret_pairs = parse_kv(secrets_path)
secret_keys = {k for k, _ in secret_pairs}

env_dict = dict(env_pairs)
if "HOST" not in env_dict:
    env_pairs.append(("HOST", "0.0.0.0"))
if "PORT" not in env_dict:
    env_pairs.append(("PORT", str(port)))

environment = [{"name": k, "value": v} for k, v in env_pairs if k not in secret_keys]
secrets = [{"name": k, "valueFrom": v} for k, v in secret_pairs]

container_def = {
    "name": container_name,
    "image": image_uri,
    "essential": True,
    "portMappings": [
        {
            "containerPort": port,
            "hostPort": port,
            "protocol": "tcp",
            "name": "sockudo-http-ws",
        }
    ],
    "environment": environment,
    "stopTimeout": stop_timeout,
    "ulimits": [
        {
            "name": "nofile",
            "softLimit": nofile,
            "hardLimit": nofile,
        }
    ],
    "healthCheck": {
        "command": ["CMD-SHELL", f"curl -fsS http://127.0.0.1:{port}/live || exit 1"],
        "interval": 15,
        "timeout": 5,
        "retries": 3,
        "startPeriod": 20,
    },
    "logConfiguration": {
        "logDriver": "awslogs",
        "options": {
            "awslogs-group": log_group,
            "awslogs-region": region,
            "awslogs-stream-prefix": "sockudo",
        },
    },
}

if secrets:
    container_def["secrets"] = secrets

task_def = {
    "family": family,
    "networkMode": "awsvpc",
    "requiresCompatibilities": ["FARGATE"],
    "cpu": str(cpu),
    "memory": str(memory),
    "runtimePlatform": {
        "cpuArchitecture": cpu_arch,
        "operatingSystemFamily": "LINUX",
    },
    "executionRoleArn": exec_role_arn,
    "taskRoleArn": task_role_arn,
    "containerDefinitions": [container_def],
}

with open(out_path, "w", encoding="utf-8") as f:
    json.dump(task_def, f, indent=2)
PYEOF

  log "Registering ECS task definition '${TASK_FAMILY}' (image=${image_uri}, cpu=${TASK_CPU}, mem=${TASK_MEMORY}, arch=${ECS_CPU_ARCH})..."
  TASK_DEF_ARN="$(aws_cli ecs register-task-definition \
    --cli-input-json "file://${tmp_td}" \
    --query 'taskDefinition.taskDefinitionArn' --output text)"
  log "Registered ${TASK_DEF_ARN}"
}

ensure_or_update_service() {
  local svc_status
  svc_status="$(aws_cli ecs describe-services \
    --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" \
    --query 'services[0].status' --output text 2>/dev/null || true)"

  local net_cfg="awsvpcConfiguration={subnets=[${TASK_SUBNET_IDS}],securityGroups=[${TASK_SG_ID}],assignPublicIp=${ASSIGN_PUBLIC_IP}}"

  if [[ "${svc_status}" != "ACTIVE" ]]; then
    log "Creating ECS Fargate service '${SERVICE_NAME}' (desiredCount=${DESIRED_COUNT})..."
    aws_cli ecs create-service \
      --cluster "${CLUSTER_NAME}" \
      --service-name "${SERVICE_NAME}" \
      --task-definition "${TASK_DEF_ARN}" \
      --desired-count "${DESIRED_COUNT}" \
      --launch-type FARGATE \
      --platform-version LATEST \
      --health-check-grace-period-seconds "${HEALTH_CHECK_GRACE_PERIOD}" \
      --network-configuration "${net_cfg}" \
      --load-balancers "targetGroupArn=${TG_ARN},containerName=${CONTAINER_NAME},containerPort=${CONTAINER_PORT}" \
      --deployment-configuration "minimumHealthyPercent=100,maximumPercent=200,deploymentCircuitBreaker={enable=true,rollback=true}" \
      --enable-execute-command >/dev/null
  else
    log "Updating ECS Fargate service '${SERVICE_NAME}' to ${TASK_DEF_ARN}..."
    aws_cli ecs update-service \
      --cluster "${CLUSTER_NAME}" \
      --service "${SERVICE_NAME}" \
      --task-definition "${TASK_DEF_ARN}" \
      --desired-count "${DESIRED_COUNT}" \
      --health-check-grace-period-seconds "${HEALTH_CHECK_GRACE_PERIOD}" \
      --force-new-deployment >/dev/null
  fi

  log "Waiting for ECS service '${SERVICE_NAME}' to stabilize..."
  aws_cli ecs wait services-stable --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}"
  log "Deployment stabilized!"
}

get_alb_dns() {
  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    aws_cli elbv2 describe-load-balancers --load-balancer-arns "${EXISTING_ALB_ARN}" \
      --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null || true
  else
    aws_cli elbv2 describe-load-balancers --names "${ALB_NAME}" \
      --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null || true
  fi
}

print_endpoints() {
  local alb_dns endpoint_host
  alb_dns="$(get_alb_dns)"
  if [[ -n "${ALB_HOST_HEADER}" ]]; then
    endpoint_host="$(printf '%s' "${ALB_HOST_HEADER}" | cut -d',' -f1 | tr -d '[:space:]')"
  else
    endpoint_host="${alb_dns}"
  fi

  if [[ -n "${endpoint_host}" && "${endpoint_host}" != "None" ]]; then
    local http_scheme="http"
    local ws_scheme="ws"
    if [[ "${ACTIVE_LISTENER_PROTOCOL}" == "HTTPS" || -n "${ACM_CERTIFICATE_ARN}" ]]; then
      http_scheme="https"
      ws_scheme="wss"
    fi
    cat <<EOF

=============================================================================
Sockudo ECS Fargate Deployment Ready
=============================================================================
HTTP API / Health:  ${http_scheme}://${endpoint_host}${HEALTH_CHECK_PATH}
WebSocket Endpoint: ${ws_scheme}://${endpoint_host}/app/<SOCKUDO_DEFAULT_APP_KEY>?protocol=7
ALB DNS Target:     ${alb_dns}
Cluster / Service:  ${CLUSTER_NAME} / ${SERVICE_NAME}
CloudWatch Logs:    ${LOG_GROUP_NAME}
EOF
    if [[ -n "${ALB_HOST_HEADER}" && -n "${alb_dns}" && "${alb_dns}" != "None" ]]; then
      printf 'DNS Reminder:       Point %s (CNAME / Route53 ALIAS) -> %s\n' "${endpoint_host}" "${alb_dns}"
    fi
    cat <<EOF

Fast env-var update (no Docker rebuild):
  ./ops/aws-ecs/deploy.sh update-env --env-file ${ENV_FILE}
=============================================================================
EOF
  fi
}

# -----------------------------------------------------------------------------
# Commands
# -----------------------------------------------------------------------------
cmd_deploy() {
  check_prerequisites
  validate_existing_alb_routing
  validate_env_file
  if [[ -z "${IMAGE_URI}" ]]; then
    build_and_push_image
  else
    log "Using provided image URI: ${IMAGE_URI}"
  fi
  resolve_network
  ensure_security_groups
  ensure_log_group
  ensure_iam_roles
  ensure_alb
  ensure_ecs_cluster
  register_task_definition "${IMAGE_URI}"
  ensure_or_update_service
  print_endpoints
}

cmd_update_env() {
  check_prerequisites
  validate_env_file

  if [[ -z "${IMAGE_URI}" ]]; then
    local current_td
    current_td="$(aws_cli ecs describe-services \
      --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" \
      --query 'services[0].taskDefinition' --output text 2>/dev/null || true)"
    [[ -n "${current_td}" && "${current_td}" != "None" ]] \
      || die "Service '${SERVICE_NAME}' not found in cluster '${CLUSTER_NAME}'. Run 'deploy' first."

    IMAGE_URI="$(aws_cli ecs describe-task-definition \
      --task-definition "${current_td}" \
      --query "taskDefinition.containerDefinitions[?name=='${CONTAINER_NAME}'].image | [0]" --output text)"
    [[ -n "${IMAGE_URI}" && "${IMAGE_URI}" != "None" ]] \
      || die "Could not determine current image from ${current_td}."
    log "Reusing current container image: ${IMAGE_URI}"
  fi

  ensure_iam_roles
  register_task_definition "${IMAGE_URI}"
  ensure_or_update_service
  print_endpoints
}

cmd_build_push() {
  check_prerequisites
  build_and_push_image
  log "Pushed image: ${IMAGE_URI}"
}

cmd_status() {
  check_prerequisites
  local alb_dns tg_arn current_td
  alb_dns="$(get_alb_dns)"
  [[ -n "${alb_dns}" ]] || alb_dns="not-found"
  tg_arn="$(aws_cli elbv2 describe-target-groups --names "${TG_NAME}" \
    --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"

  log "ALB DNS: ${alb_dns}"
  if [[ -n "${ALB_HOST_HEADER}" ]]; then
    log "Routed Host(s): ${ALB_HOST_HEADER}"
  fi
  aws_cli ecs describe-services --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" \
    --query 'services[0].{Status:status,Desired:desiredCount,Running:runningCount,Pending:pendingCount,TaskDef:taskDefinition}' \
    --output table || true

  if [[ -n "${tg_arn}" && "${tg_arn}" != "None" ]]; then
    log "Target Group health (${TG_NAME}):"
    aws_cli elbv2 describe-target-health --target-group-arn "${tg_arn}" \
      --query 'TargetHealthDescriptions[*].{IP:Target.Id,Port:Target.Port,State:TargetHealth.State,Reason:TargetHealth.Reason}' \
      --output table || true
  fi

  current_td="$(aws_cli ecs describe-services --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" \
    --query 'services[0].taskDefinition' --output text 2>/dev/null || true)"
  if [[ -n "${current_td}" && "${current_td}" != "None" ]]; then
    log "Configured env var names (values hidden):"
    aws_cli ecs describe-task-definition --task-definition "${current_td}" \
      --query "taskDefinition.containerDefinitions[?name=='${CONTAINER_NAME}'].environment[*].name" \
      --output text | tr '\t' '\n' | sort | sed 's/^/  - /'
    local secret_names
    secret_names="$(aws_cli ecs describe-task-definition --task-definition "${current_td}" \
      --query "taskDefinition.containerDefinitions[?name=='${CONTAINER_NAME}'].secrets[*].name" \
      --output text)"
    if [[ -n "${secret_names}" && "${secret_names}" != "None" ]]; then
      log "Configured secret names (from Secrets Manager / SSM):"
      printf '%s\n' "${secret_names}" | tr '\t' '\n' | sort | sed 's/^/  - /'
    fi
  fi
}

cmd_logs() {
  check_prerequisites
  log "Tailing CloudWatch logs from ${LOG_GROUP_NAME}..."
  aws_cli logs tail "${LOG_GROUP_NAME}" --follow --since 10m
}

delete_rules_for_target_group() {
  local alb_arn="$1"
  local tg_arn="$2"
  local listeners
  listeners="$(aws_cli elbv2 describe-listeners --load-balancer-arn "${alb_arn}" \
    --query 'Listeners[*].ListenerArn' --output text 2>/dev/null || true)"
  local l_arn
  for l_arn in ${listeners}; do
    local rules_json rule_arns
    rules_json="$(aws_cli elbv2 describe-rules --listener-arn "${l_arn}" --output json 2>/dev/null || echo '{}')"
    rule_arns="$(python3 - "${rules_json}" "${tg_arn}" <<'PYEOF'
import json, sys
data = json.loads(sys.argv[1])
tg_arn = sys.argv[2]
for r in data.get("Rules", []):
    if r.get("IsDefault"):
        continue
    matched = False
    for act in r.get("Actions", []):
        if act.get("TargetGroupArn") == tg_arn:
            matched = True
        for tg in act.get("ForwardConfig", {}).get("TargetGroups", []):
            if tg.get("TargetGroupArn") == tg_arn:
                matched = True
    if matched:
        print(r["RuleArn"])
PYEOF
)"
    local r_arn
    for r_arn in ${rule_arns}; do
      log "Deleting listener rule ${r_arn} pointing to ${TG_NAME}..."
      aws_cli elbv2 delete-rule --rule-arn "${r_arn}" || true
    done
  done
}

cmd_destroy() {
  check_prerequisites
  if [[ "${AUTO_APPROVE}" != "true" ]]; then
    read -r -p "Destroy ECS stack '${STACK_NAME}' in ${AWS_REGION}? Type '${STACK_NAME}' to confirm: " confirm
    [[ "${confirm}" == "${STACK_NAME}" ]] || die "Aborted."
  fi

  log "Deleting ECS service '${SERVICE_NAME}'..."
  if aws_cli ecs describe-services --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" \
    --query 'services[0].status' --output text 2>/dev/null | grep -qx "ACTIVE"; then
    aws_cli ecs update-service --cluster "${CLUSTER_NAME}" --service "${SERVICE_NAME}" --desired-count 0 >/dev/null || true
    aws_cli ecs delete-service --cluster "${CLUSTER_NAME}" --service "${SERVICE_NAME}" --force >/dev/null || true
    aws_cli ecs wait services-inactive --cluster "${CLUSTER_NAME}" --services "${SERVICE_NAME}" || true
  fi

  log "Deleting ECS cluster '${CLUSTER_NAME}'..."
  aws_cli ecs delete-cluster --cluster "${CLUSTER_NAME}" >/dev/null 2>&1 || true

  local tg_arn
  tg_arn="$(aws_cli elbv2 describe-target-groups --names "${TG_NAME}" \
    --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"

  if [[ -n "${EXISTING_ALB_ARN}" ]]; then
    if [[ -n "${tg_arn}" && "${tg_arn}" != "None" ]]; then
      delete_rules_for_target_group "${EXISTING_ALB_ARN}" "${tg_arn}"
      log "Deleting Target Group '${TG_NAME}'..."
      aws_cli elbv2 delete-target-group --target-group-arn "${tg_arn}" || true
    fi
    log "Preserved shared ALB '${EXISTING_ALB_ARN}' and its listeners/security groups."
  else
    local alb_arn
    alb_arn="$(aws_cli elbv2 describe-load-balancers --names "${ALB_NAME}" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
    if [[ -n "${alb_arn}" && "${alb_arn}" != "None" ]]; then
      log "Deleting ALB '${ALB_NAME}'..."
      aws_cli elbv2 delete-load-balancer --load-balancer-arn "${alb_arn}"
      aws_cli elbv2 wait load-balancers-deleted --load-balancer-arns "${alb_arn}" || true
    fi
    if [[ -n "${tg_arn}" && "${tg_arn}" != "None" ]]; then
      log "Deleting Target Group '${TG_NAME}'..."
      aws_cli elbv2 delete-target-group --target-group-arn "${tg_arn}" || true
    fi
  fi

  sleep 10
  local sg_names=("${TASK_SG_NAME}")
  if [[ -z "${EXISTING_ALB_ARN}" ]]; then
    sg_names+=("${ALB_SG_NAME}")
  fi
  for sg_name in "${sg_names[@]}"; do
    local sg_id
    if [[ -n "${VPC_ID}" ]]; then
      sg_id="$(aws_cli ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${sg_name}" \
        --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)"
    else
      sg_id="$(aws_cli ec2 describe-security-groups --filters "Name=group-name,Values=${sg_name}" \
        --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)"
    fi
    if [[ -n "${sg_id}" && "${sg_id}" != "None" ]]; then
      log "Deleting security group '${sg_name}' (${sg_id})..."
      aws_cli ec2 delete-security-group --group-id "${sg_id}" 2>/dev/null || warn "Could not delete ${sg_id} yet (ENI still detaching); retry shortly."
    fi
  done

  log "Deleting CloudWatch log group '${LOG_GROUP_NAME}'..."
  aws_cli logs delete-log-group --log-group-name "${LOG_GROUP_NAME}" 2>/dev/null || true

  if [[ "${DELETE_ECR}" == "true" ]]; then
    log "Deleting ECR repository '${ECR_REPO}'..."
    aws_cli ecr delete-repository --repository-name "${ECR_REPO}" --force >/dev/null 2>&1 || true
  fi

  log "Stack '${STACK_NAME}' destroyed. (IAM roles ${EXEC_ROLE_NAME} and ${TASK_ROLE_NAME} were left in place for safety.)"
}

case "${COMMAND}" in
  deploy)     cmd_deploy ;;
  update-env) cmd_update_env ;;
  build-push) cmd_build_push ;;
  status)     cmd_status ;;
  logs)       cmd_logs ;;
  destroy)    cmd_destroy ;;
  *)
    echo "ERROR: Unknown command '${COMMAND}'." >&2
    usage >&2
    exit 1
    ;;
esac
