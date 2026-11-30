#!/usr/bin/env bash
# =============================================================================
# Build & Push Sockudo Linux Docker Image to Amazon ECR for ECS Fargate
#
# Automatically reads aws_region, aws_profile, ecr_repository_name,
# cpu_architecture, and image_tag from ops/aws-ecs/terraform/terraform.tfvars
# (if present), and allows overriding any setting via CLI flags or env vars.
#
# Usage:
#   ./ops/aws-ecs/build-push.sh
#   ./ops/aws-ecs/build-push.sh --arch amd64 --tag v5.2.0
#   ./ops/aws-ecs/build-push.sh --arch arm64
#   ./ops/aws-ecs/build-push.sh --multi-arch
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
TFVARS_FILE="${TFVARS_FILE:-${SCRIPT_DIR}/terraform/terraform.tfvars}"

usage() {
  cat <<'EOF'
Build & Push Sockudo Linux Docker Image to Amazon ECR

Usage:
  ./ops/aws-ecs/build-push.sh [options]

Options:
  --tfvars <path>      Read defaults from a terraform.tfvars file
                       (default: ops/aws-ecs/terraform/terraform.tfvars)
  --profile <name>     AWS CLI profile (overrides aws_profile from tfvars)
  --region <region>    AWS region (overrides aws_region from tfvars)
  --repo <name>        ECR repository name (overrides ecr_repository_name from tfvars)
  --arch <arch>        Target Linux arch: amd64 (X86_64) or arm64 (ARM64)
                       (overrides cpu_architecture from tfvars)
  --multi-arch         Build and push a multi-arch manifest (linux/amd64 + linux/arm64)
  --tag <tag>          Primary image tag to push (default: image_tag from tfvars or "latest")
  --features <list>    Cargo SOCKUDO_FEATURES build arg
                       (default: v2,redis,redis-cluster,postgres,mysql,dynamodb,sqs,sns,opentelemetry)
  --no-create-repo     Fail instead of creating the ECR repository if it does not exist yet
  --rollout            After pushing, trigger a rolling ECS deployment (--force-new-deployment)
  -h, --help           Show this help message
EOF
}

CLI_PROFILE=""
CLI_REGION=""
CLI_REPO=""
CLI_ARCH=""
CLI_TAG=""
CLI_FEATURES=""
MULTI_ARCH="false"
CREATE_REPO="true"
TRIGGER_ROLLOUT="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tfvars)
      TFVARS_FILE="$2"
      shift 2
      ;;
    --profile)
      CLI_PROFILE="$2"
      shift 2
      ;;
    --region)
      CLI_REGION="$2"
      shift 2
      ;;
    --repo)
      CLI_REPO="$2"
      shift 2
      ;;
    --arch)
      CLI_ARCH="$2"
      shift 2
      ;;
    --multi-arch)
      MULTI_ARCH="true"
      shift
      ;;
    --tag)
      CLI_TAG="$2"
      shift 2
      ;;
    --features)
      CLI_FEATURES="$2"
      shift 2
      ;;
    --no-create-repo)
      CREATE_REPO="false"
      shift
      ;;
    --rollout)
      TRIGGER_ROLLOUT="true"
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

log() { printf '[sockudo-build] %s\n' "$*"; }
die() { printf '[sockudo-build] ERROR: %s\n' "$*" >&2; exit 1; }

command -v aws >/dev/null 2>&1 || die "aws CLI is required."
command -v docker >/dev/null 2>&1 || die "docker is required."
command -v python3 >/dev/null 2>&1 || die "python3 is required."

# Read simple string assignments from terraform.tfvars if present
TF_REGION=""
TF_PROFILE=""
TF_REPO=""
TF_SERVICE=""
TF_STACK=""
TF_ARCH=""
TF_TAG=""
TF_CLUSTER=""
TF_ECS_SERVICE=""

if [[ -f "${TFVARS_FILE}" ]]; then
  eval "$(python3 - "${TFVARS_FILE}" <<'PYEOF'
import re, shlex, sys

keys = {
    "aws_region": "TF_REGION",
    "aws_profile": "TF_PROFILE",
    "ecr_repository_name": "TF_REPO",
    "service_name": "TF_SERVICE",
    "stack_name": "TF_STACK",
    "cpu_architecture": "TF_ARCH",
    "image_tag": "TF_TAG",
    "ecs_cluster_name": "TF_CLUSTER",
    "ecs_service_name": "TF_ECS_SERVICE",
}
found = {}
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for line in f:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m = re.match(r'^([a-zA-Z0-9_]+)\s*=\s*"([^"]*)"', stripped)
        if m and m.group(1) in keys:
            found[keys[m.group(1)]] = m.group(2)

for var, val in found.items():
    print(f"{var}={shlex.quote(val)}")
PYEOF
)"
fi

AWS_REGION="${CLI_REGION:-${AWS_REGION:-${TF_REGION:-ap-southeast-1}}}"
AWS_PROFILE="${CLI_PROFILE:-${AWS_PROFILE:-${TF_PROFILE:-}}}"
BASE_SERVICE="${TF_SERVICE:-${TF_STACK:-sockudo}}"
SAFE_SERVICE="$(printf '%s' "${BASE_SERVICE}" | tr '/.' '--')"
ECR_REPO="${CLI_REPO:-${ECR_REPO:-${TF_REPO:-${BASE_SERVICE}}}}"
IMAGE_TAG="${CLI_TAG:-${IMAGE_TAG:-${TF_TAG:-latest}}}"
ARCH="${CLI_ARCH:-${ARCH:-${TF_ARCH:-X86_64}}}"
SOCKUDO_FEATURES="${CLI_FEATURES:-${SOCKUDO_FEATURES:-v2,redis,redis-cluster,postgres,mysql,dynamodb,sqs,sns,opentelemetry}}"
GIT_SHA="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"
ECS_CLUSTER_NAME="${ECS_CLUSTER_NAME:-${TF_CLUSTER:-${SAFE_SERVICE}-cluster}}"
ECS_SERVICE_NAME="${ECS_SERVICE_NAME:-${TF_ECS_SERVICE:-${SAFE_SERVICE}-service}}"

if [[ "${MULTI_ARCH}" == "true" ]]; then
  DOCKER_PLATFORM="linux/amd64,linux/arm64"
else
  case "${ARCH}" in
    amd64|x86_64|X86_64|linux/amd64)
      DOCKER_PLATFORM="linux/amd64"
      ;;
    arm64|aarch64|ARM64|linux/arm64)
      DOCKER_PLATFORM="linux/arm64"
      ;;
    *)
      die "Unsupported arch '${ARCH}'. Use amd64 (X86_64), arm64 (ARM64), or --multi-arch."
      ;;
  esac
fi

aws_cli() {
  if [[ -n "${AWS_PROFILE}" ]]; then
    aws --profile "${AWS_PROFILE}" --region "${AWS_REGION}" --no-cli-pager "$@"
  else
    aws --region "${AWS_REGION}" --no-cli-pager "$@"
  fi
}

AWS_ACCOUNT_ID="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)" \
  || die "AWS authentication failed (profile='${AWS_PROFILE:-default}', region='${AWS_REGION}'). Run 'aws sso login' or check credentials."

REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
ECR_URI="${REGISTRY}/${ECR_REPO}"

log "AWS Account:  ${AWS_ACCOUNT_ID} (region=${AWS_REGION}, profile=${AWS_PROFILE:-default})"
log "ECR Repo:     ${ECR_URI}"
log "Platform:     ${DOCKER_PLATFORM}"
log "Tags:         ${IMAGE_TAG}, ${GIT_SHA}"
log "Features:     ${SOCKUDO_FEATURES}"

if ! aws_cli ecr describe-repositories --repository-names "${ECR_REPO}" >/dev/null 2>&1; then
  if [[ "${CREATE_REPO}" == "true" ]]; then
    log "ECR repository '${ECR_REPO}' not found — creating it..."
    aws_cli ecr create-repository \
      --repository-name "${ECR_REPO}" \
      --image-scanning-configuration scanOnPush=true \
      --encryption-configuration encryptionType=AES256 >/dev/null
  else
    die "ECR repository '${ECR_REPO}' does not exist. Create it first with Terraform or omit --no-create-repo."
  fi
fi

log "Logging Docker in to ${REGISTRY}..."
aws_cli ecr get-login-password | docker login --username AWS --password-stdin "${REGISTRY}" >/dev/null

TAG_ARGS=("--tag" "${ECR_URI}:${IMAGE_TAG}")
if [[ "${GIT_SHA}" != "${IMAGE_TAG}" ]]; then
  TAG_ARGS+=("--tag" "${ECR_URI}:${GIT_SHA}")
fi

if docker buildx version >/dev/null 2>&1; then
  log "Building and pushing with docker buildx (${DOCKER_PLATFORM})..."
  # --provenance=false --sbom=false avoids untagged attestation blobs in ECR
  # and ensures ECS Fargate pulls a clean single-arch or multi-arch manifest.
  docker buildx build \
    --platform "${DOCKER_PLATFORM}" \
    --file "${REPO_ROOT}/Dockerfile" \
    --build-arg "SOCKUDO_FEATURES=${SOCKUDO_FEATURES}" \
    --provenance=false \
    --sbom=false \
    "${TAG_ARGS[@]}" \
    --push \
    "${REPO_ROOT}"
else
  [[ "${MULTI_ARCH}" != "true" ]] || die "--multi-arch requires docker buildx."
  log "Building with docker build (${DOCKER_PLATFORM})..."
  docker build \
    --platform "${DOCKER_PLATFORM}" \
    --file "${REPO_ROOT}/Dockerfile" \
    --build-arg "SOCKUDO_FEATURES=${SOCKUDO_FEATURES}" \
    "${TAG_ARGS[@]}" \
    "${REPO_ROOT}"

  log "Pushing image tags to ECR..."
  docker push "${ECR_URI}:${IMAGE_TAG}"
  if [[ "${GIT_SHA}" != "${IMAGE_TAG}" ]]; then
    docker push "${ECR_URI}:${GIT_SHA}"
  fi
fi

log "Verifying image in ECR..."
aws_cli ecr describe-images \
  --repository-name "${ECR_REPO}" \
  --image-ids "imageTag=${IMAGE_TAG}" \
  --query 'imageDetails[0].{Repo:repositoryName,Tags:imageTags,Digest:imageDigest,SizeMB:imageSizeInBytes,PushedAt:imagePushedAt}' \
  --output table

if [[ "${TRIGGER_ROLLOUT}" == "true" ]]; then
  log "Triggering ECS rolling deployment on ${ECS_CLUSTER_NAME} / ${ECS_SERVICE_NAME}..."
  aws_cli ecs update-service \
    --cluster "${ECS_CLUSTER_NAME}" \
    --service "${ECS_SERVICE_NAME}" \
    --force-new-deployment >/dev/null
  log "Waiting for ECS service '${ECS_SERVICE_NAME}' to stabilize..."
  aws_cli ecs wait services-stable \
    --cluster "${ECS_CLUSTER_NAME}" \
    --services "${ECS_SERVICE_NAME}"
  log "ECS rollout complete!"
fi

log "Done! Image ready for ECS pull: ${ECR_URI}:${IMAGE_TAG}"
