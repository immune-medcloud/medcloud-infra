#!/usr/bin/env bash
set -euo pipefail

# Bootstraps AWS OIDC federation (immutable org/repo IDs), the aws-standby GitHub
# Environment gate, optional opt-in region activation (e.g., eu-south-2), and the
# versioned/private S3 state bucket for OpenTofu.
#
# Usage: ./scripts/bootstrap-aws.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/bootstrap.env"

# ------------------------------------------------------------------------------
# 1. Pre-Flight CLI & Config Checks
# ------------------------------------------------------------------------------
if ! command -v aws &>/dev/null; then
  echo "ERROR: AWS CLI ('aws') is not installed."
  echo "Install it using one of the following methods, then authenticate ('aws login', 'aws sso login', or 'aws configure'):"
  printf "  • %-18s %s\n" \
    "Fedora / RHEL:"   "sudo dnf install -y awscli2" \
    "Debian / Ubuntu:" "sudo apt-get update && sudo apt-get install -y awscli" \
    "macOS:"           "brew install awscli"
  exit 1
fi

if ! command -v gh &>/dev/null; then
  echo "ERROR: GitHub CLI ('gh') is not installed."
  echo "Install it using one of the following methods, then run 'gh auth login':"
  printf "  • %-18s %s\n" \
    "Fedora / RHEL:"   "sudo dnf install -y gh" \
    "Debian / Ubuntu:" "sudo apt-get update && sudo apt-get install -y gh" \
    "macOS:"           "brew install gh"
  exit 1
fi

if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: ${ENV_FILE} not found. Run: cp scripts/bootstrap.env.example scripts/bootstrap.env"
  exit 1
fi
# shellcheck source=/dev/null
source "$ENV_FILE"

: "${GH_ORG:?Set GH_ORG in ${ENV_FILE}}"
: "${INFRA_REPO:?Set INFRA_REPO in ${ENV_FILE}}"
: "${APP_REPO:?Set APP_REPO in ${ENV_FILE}}"
: "${AWS_REGION:?Set AWS_REGION in ${ENV_FILE}}"
: "${AWS_OIDC_ROLE_NAME:?Set AWS_OIDC_ROLE_NAME in ${ENV_FILE}}"
: "${DB_PASSWORD:?Set DB_PASSWORD in ${ENV_FILE}}"

AWS_ENV_NAME="${AWS_ENV_NAME:-aws-standby}"

if ! gh auth status &>/dev/null; then
  echo "ERROR: GitHub CLI is not authenticated. Run 'gh auth login' first."
  exit 1
fi

# Query global STS endpoint in us-east-1 so auth check works even before an opt-in region is enabled
if ! aws sts get-caller-identity --region us-east-1 &>/dev/null; then
  cat >&2 <<'EOF'
ERROR: No active AWS CLI credentials found. Authenticate first, then re-run:
  • Interactive login (no SSO needed): aws login
  • IAM Identity Center (if setup):    aws sso login --profile <profile>
  • Static keys (fallback):            aws configure
(Note: 'aws login' requires a recent AWS CLI v2 build.)
EOF
  exit 1
fi

# Verify dedicated OpenTofu state encryption secret before running AWS checks
EXISTING_SECRETS="$(gh secret list --repo "${GH_ORG}/${INFRA_REPO}" --json name --jq '.[].name')"
if ! grep -qx "STATE_PASSPHRASE" <<< "${EXISTING_SECRETS}"; then
  echo "ERROR: GitHub secret 'STATE_PASSPHRASE' is missing in ${GH_ORG}/${INFRA_REPO}." >&2
  echo "Run ./scripts/bootstrap-state-passphrase.sh first." >&2
  exit 1
fi

if [[ -n "${STATE_PASSPHRASE:-}" ]]; then
  if [[ "${#STATE_PASSPHRASE}" -lt 16 ]]; then
    echo "ERROR: Local STATE_PASSPHRASE in ${ENV_FILE} must be at least 16 characters (OpenTofu pbkdf2 requirement)." >&2
    exit 1
  fi
  PLAN_PASSPHRASE="[EXISTS] GitHub Secret 'STATE_PASSPHRASE' (${INFRA_REPO}; local length OK: ${#STATE_PASSPHRASE} chars)"
else
  PLAN_PASSPHRASE="[EXISTS] GitHub Secret 'STATE_PASSPHRASE' (${INFRA_REPO}; remote presence verified)"
fi

# ------------------------------------------------------------------------------
# 2. Inspect Current State & Build Execution Plan
# ------------------------------------------------------------------------------
echo "Inspecting AWS account, region opt-in status, and GitHub OIDC / Environment state..."

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --region us-east-1 --query Account --output text)
AWS_CALLER_ARN=$(aws sts get-caller-identity --region us-east-1 --query Arn --output text)
AWS_TFSTATE_BUCKET="medcloud-tfstate-${AWS_ACCOUNT_ID}-${AWS_REGION}"
OIDC_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

GH_ORG_ID=$(gh api "orgs/${GH_ORG}" --jq '.id')
GH_USER_LOGIN=$(gh api user --jq '.login')
GH_USER_ID=$(gh api user --jq '.id')
INFRA_REPO_ID=$(gh api "repos/${GH_ORG}/${INFRA_REPO}" --jq '.id')
APP_REPO_ID=$(gh api "repos/${GH_ORG}/${APP_REPO}" --jq '.id')

# Check opt-in status for target AWS region (global Account API hosted in us-east-1)
if REGION_OPT_STATUS=$(aws account get-region-opt-status \
  --region us-east-1 \
  --region-name "${AWS_REGION}" \
  --query "RegionOptStatus" \
  --output text 2>/dev/null); then
  case "${REGION_OPT_STATUS}" in
    ENABLED|ENABLED_BY_DEFAULT)
      REGION_ACTION="SKIP"
      PLAN_REGION="[EXISTS] AWS Region '${AWS_REGION}' (${REGION_OPT_STATUS})"
      ;;
    DISABLED)
      REGION_ACTION="ENABLE"
      PLAN_REGION="[ENABLE] AWS Region '${AWS_REGION}' (currently DISABLED; will enable and wait)"
      ;;
    ENABLING)
      REGION_ACTION="WAIT"
      PLAN_REGION="[WAIT]   AWS Region '${AWS_REGION}' (currently ENABLING; will wait until ready)"
      ;;
    DISABLING)
      echo "ERROR: AWS Region '${AWS_REGION}' is currently DISABLING. Wait until settled and check AWS Console." >&2
      exit 1
      ;;
    *)
      REGION_ACTION="UNKNOWN"
      PLAN_REGION="[WARN]   Unexpected region opt-in status '${REGION_OPT_STATUS}' for '${AWS_REGION}'"
      ;;
  esac
else
  REGION_ACTION="UNKNOWN"
  PLAN_REGION="[WARN]   Cannot query opt-in status for '${AWS_REGION}' (missing account:GetRegionOptStatus? Verify in Console)"
fi

# Check IAM OIDC Provider
if aws iam get-open-id-connect-provider --region us-east-1 --open-id-connect-provider-arn "${OIDC_ARN}" &>/dev/null; then
  OIDC_EXISTS="true"
  PLAN_OIDC="[EXISTS] IAM OIDC Provider (token.actions.githubusercontent.com)"
else
  OIDC_EXISTS="false"
  PLAN_OIDC="[CREATE] IAM OIDC Provider (token.actions.githubusercontent.com)"
fi

# Build exact least-scope OIDC trust policy matching bootstrap-azure.sh
SUB_INFRA_MAIN="repo:${GH_ORG}@${GH_ORG_ID}/${INFRA_REPO}@${INFRA_REPO_ID}:ref:refs/heads/main"
SUB_INFRA_ENV="repo:${GH_ORG}@${GH_ORG_ID}/${INFRA_REPO}@${INFRA_REPO_ID}:environment:${AWS_ENV_NAME}"
SUB_APP_MAIN="repo:${GH_ORG}@${GH_ORG_ID}/${APP_REPO}@${APP_REPO_ID}:ref:refs/heads/main"

TRUST_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "${OIDC_ARN}" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub": [
            "${SUB_INFRA_MAIN}",
            "${SUB_INFRA_ENV}",
            "${SUB_APP_MAIN}"
          ]
        }
      }
    }
  ]
}
EOF
)

# Check IAM Role, trust policy drift & managed policy attachment
if aws iam get-role --region us-east-1 --role-name "${AWS_OIDC_ROLE_NAME}" &>/dev/null; then
  ROLE_EXISTS="true"
  if command -v jq &>/dev/null; then
    EXPECTED_NORM=$(jq -cS '.Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] |= sort' <<< "${TRUST_POLICY}")
    EXISTING_TRUST_RAW=$(aws iam get-role --region us-east-1 --role-name "${AWS_OIDC_ROLE_NAME}" \
      --query "Role.AssumeRolePolicyDocument" --output json 2>/dev/null || true)
    EXISTING_NORM=$(jq -cS '
      if (.Statement | type) == "array"
         and (.Statement[0].Condition.StringEquals | type) == "object"
         and (.Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] | type) == "array"
      then .Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] |= sort
      else . end' <<< "${EXISTING_TRUST_RAW}" 2>/dev/null || true)
    if [[ -n "${EXISTING_NORM}" && "${EXISTING_NORM}" == "${EXPECTED_NORM}" ]]; then
      ROLE_ACTION="SKIP"
      PLAN_ROLE="[EXISTS] IAM Role '${AWS_OIDC_ROLE_NAME}' (trust policy matches)"
    else
      ROLE_ACTION="UPDATE"
      PLAN_ROLE="[UPDATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (trust policy drift -> exact org/repo IDs)"
    fi
  else
    ROLE_ACTION="UPDATE"
    PLAN_ROLE="[UPDATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (sync trust policy -> exact org/repo IDs; install 'jq' for drift diff)"
  fi

  ATTACHED_ADMIN=$(aws iam list-attached-role-policies \
    --region us-east-1 \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --query "AttachedPolicies[?PolicyArn=='arn:aws:iam::aws:policy/AdministratorAccess'].PolicyArn" \
    --output text 2>/dev/null || true)
  if [[ -n "$ATTACHED_ADMIN" ]]; then
    POLICY_ATTACHED="true"
    PLAN_POLICY="[EXISTS] Managed Policy 'AdministratorAccess' attached"
  else
    POLICY_ATTACHED="false"
    PLAN_POLICY="[CREATE] Attach Managed Policy 'AdministratorAccess'"
  fi
else
  ROLE_EXISTS="false"
  ROLE_ACTION="CREATE"
  POLICY_ATTACHED="false"
  PLAN_ROLE="[CREATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (scoped to exact org/repo IDs)"
  PLAN_POLICY="[CREATE] Attach Managed Policy 'AdministratorAccess'"
fi

# Check GitHub Environment for Approval Gate
ENV_EXISTS=$(gh api "repos/${GH_ORG}/${INFRA_REPO}/environments/${AWS_ENV_NAME}" --jq '.name' 2>/dev/null || true)
if [[ -z "$ENV_EXISTS" ]]; then
  PLAN_GH_ENV="[CREATE] GitHub Environment '${AWS_ENV_NAME}' (reviewer: ${GH_USER_LOGIN}, self-approval: enabled)"
else
  PLAN_GH_ENV="[UPDATE] GitHub Environment '${AWS_ENV_NAME}' (reviewer: ${GH_USER_LOGIN}, self-approval: enabled)"
fi

# Check S3 State Bucket (defer query if region is not enabled yet)
if [[ "${REGION_ACTION}" == "ENABLE" || "${REGION_ACTION}" == "WAIT" ]]; then
  BUCKET_EXISTS="false"
  PLAN_BUCKET="[CREATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (checked/created after '${AWS_REGION}' is enabled)"
elif aws s3api head-bucket --bucket "${AWS_TFSTATE_BUCKET}" --region "${AWS_REGION}" 2>/dev/null; then
  BUCKET_EXISTS="true"
  PLAN_BUCKET="[EXISTS] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (verify versioning & public access block)"
else
  BUCKET_EXISTS="false"
  PLAN_BUCKET="[CREATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (versioned, private)"
fi

# ------------------------------------------------------------------------------
# 3. Display Target AWS Account & Execution Plan
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo " AWS OIDC, Approval Environment & State Bootstrap — Plan"
echo "=================================================================="
echo "  Caller Identity:   ${AWS_CALLER_ARN}"
echo "  AWS Account ID:    ${AWS_ACCOUNT_ID}"
echo "  Target Region:     ${AWS_REGION}"
echo "  Environment Gate:  ${AWS_ENV_NAME}"
echo "  GitHub Org:        ${GH_ORG} (ID: ${GH_ORG_ID})"
echo "------------------------------------------------------------------"
echo " Planned Resource Actions:"
echo "  • ${PLAN_REGION}"
echo "  • ${PLAN_OIDC}"
echo "  • ${PLAN_ROLE}"
echo "      - ${SUB_INFRA_MAIN}"
echo "      - ${SUB_INFRA_ENV}"
echo "      - ${SUB_APP_MAIN}"
echo "  • ${PLAN_POLICY}"
echo "  • ${PLAN_GH_ENV}"
echo "  • ${PLAN_BUCKET}"
echo "  • ${PLAN_PASSPHRASE}"
echo "  • [SYNC]   GitHub Actions variables & DB_PASSWORD secret (${INFRA_REPO}, ${APP_REPO})"
echo "=================================================================="

read -r -p "Apply this plan? [y/N]: " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "Aborted by user. Export AWS_PROFILE=<profile> if you need to switch accounts."
  exit 0
fi

# ------------------------------------------------------------------------------
# 4. Execute Idempotent Provisioning
# ------------------------------------------------------------------------------
if [[ "${REGION_ACTION}" == "ENABLE" ]]; then
  echo "  → Requesting opt-in enablement for AWS region '${AWS_REGION}'..."
  aws account enable-region --region us-east-1 --region-name "${AWS_REGION}"
fi

if [[ "${REGION_ACTION}" == "ENABLE" || "${REGION_ACTION}" == "WAIT" ]]; then
  echo "  → Waiting for '${AWS_REGION}' to become ENABLED (typically takes 1–5 minutes)..."
  for i in $(seq 1 36); do
    STATUS=$(aws account get-region-opt-status \
      --region us-east-1 \
      --region-name "${AWS_REGION}" \
      --query "RegionOptStatus" \
      --output text)
    echo "    [${i}/36] ${AWS_REGION}: ${STATUS}"
    if [[ "${STATUS}" == "ENABLED" || "${STATUS}" == "ENABLED_BY_DEFAULT" ]]; then
      break
    fi
    if [[ "${i}" -eq 36 ]]; then
      echo "ERROR: '${AWS_REGION}' is still '${STATUS}' after 6 minutes. Wait a few more minutes and re-run this script." >&2
      exit 1
    fi
    sleep 10
  done
fi

if [[ "$OIDC_EXISTS" != "true" ]]; then
  echo "  → Creating AWS IAM OIDC provider..."
  aws iam create-open-id-connect-provider \
    --region us-east-1 \
    --url "https://token.actions.githubusercontent.com" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "6938fd4d98bab03faadb97b34396831e3780aea1" >/dev/null
fi

if [[ "$ROLE_ACTION" == "CREATE" ]]; then
  echo "  → Creating IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam create-role \
    --region us-east-1 \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --assume-role-policy-document "${TRUST_POLICY}" >/dev/null
elif [[ "$ROLE_ACTION" == "UPDATE" ]]; then
  echo "  → Updating trust policy on IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam update-assume-role-policy \
    --region us-east-1 \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-document "${TRUST_POLICY}" >/dev/null
fi

if [[ "$POLICY_ATTACHED" != "true" ]]; then
  echo "  → Attaching AdministratorAccess policy..."
  aws iam attach-role-policy \
    --region us-east-1 \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-arn "arn:aws:iam::aws:policy/AdministratorAccess"
fi

AWS_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${AWS_OIDC_ROLE_NAME}"

echo "  → Configuring GitHub Environment '${AWS_ENV_NAME}' with self-approval..."
gh api --method PUT "repos/${GH_ORG}/${INFRA_REPO}/environments/${AWS_ENV_NAME}" --input - >/dev/null <<EOF
{
  "wait_timer": 0,
  "prevent_self_review": false,
  "reviewers": [
    {
      "type": "User",
      "id": ${GH_USER_ID}
    }
  ]
}
EOF

# Re-check S3 bucket right before creation in case region was just enabled
if [[ "$BUCKET_EXISTS" != "true" ]]; then
  if ! aws s3api head-bucket --bucket "${AWS_TFSTATE_BUCKET}" --region "${AWS_REGION}" 2>/dev/null; then
    echo "  → Creating S3 state bucket: ${AWS_TFSTATE_BUCKET} (${AWS_REGION})..."
    if [[ "${AWS_REGION}" == "us-east-1" ]]; then
      aws s3api create-bucket --bucket "${AWS_TFSTATE_BUCKET}" --region us-east-1 >/dev/null
    else
      aws s3api create-bucket \
        --bucket "${AWS_TFSTATE_BUCKET}" \
        --region "${AWS_REGION}" \
        --create-bucket-configuration LocationConstraint="${AWS_REGION}" >/dev/null
    fi
  fi
fi

echo "  → Enforcing S3 bucket versioning and public access block..."
aws s3api put-bucket-versioning \
  --bucket "${AWS_TFSTATE_BUCKET}" \
  --region "${AWS_REGION}" \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --bucket "${AWS_TFSTATE_BUCKET}" \
  --region "${AWS_REGION}" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "  → Syncing GitHub repository variables and secrets..."
for REPO in "$INFRA_REPO" "$APP_REPO"; do
  gh variable set AWS_ROLE_ARN --body "${AWS_ROLE_ARN}" --repo "${GH_ORG}/${REPO}"
  gh variable set AWS_REGION --body "${AWS_REGION}" --repo "${GH_ORG}/${REPO}"
  printf '%s' "${DB_PASSWORD}" | gh secret set DB_PASSWORD --repo "${GH_ORG}/${REPO}"
done
gh variable set AWS_TFSTATE_BUCKET --body "${AWS_TFSTATE_BUCKET}" --repo "${GH_ORG}/${INFRA_REPO}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  GREEN=$'\033[0;32m'
  RESET=$'\033[0m'
else
  GREEN=''
  RESET=''
fi

echo "${GREEN}✓${RESET} AWS region, OIDC, approval environment, and S3 state backend are ready."