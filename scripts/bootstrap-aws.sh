#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/bootstrap.env"

# ------------------------------------------------------------------------------
# 1. Pre-Flight CLI & Config Checks
# ------------------------------------------------------------------------------
if ! command -v aws &>/dev/null; then
  echo "ERROR: AWS CLI ('aws') is not installed."
  echo "Install it using one of the following methods, then authenticate ('aws configure' or 'aws sso login'):"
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

if ! gh auth status &>/dev/null; then
  echo "ERROR: GitHub CLI is not authenticated. Run 'gh auth login' first."
  exit 1
fi

if ! aws sts get-caller-identity &>/dev/null; then
  echo "ERROR: No active AWS CLI credentials found. Run 'aws configure' or 'aws sso login' first."
  exit 1
fi

# ------------------------------------------------------------------------------
# 2. Inspect Current State & Build Execution Plan
# ------------------------------------------------------------------------------
echo "Inspecting AWS account and GitHub OIDC state..."

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
AWS_CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
AWS_TFSTATE_BUCKET="medcloud-tfstate-${AWS_ACCOUNT_ID}-${AWS_REGION}"
OIDC_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"
GH_ORG_ID=$(gh api "orgs/${GH_ORG}" --jq '.id')

if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "${OIDC_ARN}" &>/dev/null; then
  OIDC_EXISTS="true"
  PLAN_OIDC="[EXISTS] IAM OIDC Provider (token.actions.githubusercontent.com)"
else
  OIDC_EXISTS="false"
  PLAN_OIDC="[CREATE] IAM OIDC Provider (token.actions.githubusercontent.com)"
fi

if aws iam get-role --role-name "${AWS_OIDC_ROLE_NAME}" &>/dev/null; then
  ROLE_EXISTS="true"
  PLAN_ROLE="[UPDATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (sync trust policy for ${GH_ORG}@${GH_ORG_ID})"
  ATTACHED_ADMIN=$(aws iam list-attached-role-policies \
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
  POLICY_ATTACHED="false"
  PLAN_ROLE="[CREATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (scoped to ${GH_ORG}@${GH_ORG_ID})"
  PLAN_POLICY="[CREATE] Attach Managed Policy 'AdministratorAccess'"
fi

if aws s3api head-bucket --bucket "${AWS_TFSTATE_BUCKET}" 2>/dev/null; then
  BUCKET_EXISTS="true"
  PLAN_BUCKET="[EXISTS] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (verify versioning & public block)"
else
  BUCKET_EXISTS="false"
  PLAN_BUCKET="[CREATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (versioned, private)"
fi

# ------------------------------------------------------------------------------
# 3. Display Target AWS Account & Execution Plan
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo " AWS OIDC & OpenTofu S3 State Bootstrap — Execution Plan"
echo "=================================================================="
echo "  Caller Identity:   ${AWS_CALLER_ARN}"
echo "  AWS Account ID:    ${AWS_ACCOUNT_ID}"
echo "  Target Region:     ${AWS_REGION}"
echo "  GitHub Org:        ${GH_ORG} (ID: ${GH_ORG_ID})"
echo "------------------------------------------------------------------"
echo " Planned Resource Actions:"
echo "  • ${PLAN_OIDC}"
echo "  • ${PLAN_ROLE}"
echo "  • ${PLAN_POLICY}"
echo "  • ${PLAN_BUCKET}"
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
if [[ "$OIDC_EXISTS" != "true" ]]; then
  echo "  → Creating AWS IAM OIDC provider..."
  aws iam create-open-id-connect-provider \
    --url "https://token.actions.githubusercontent.com" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "6938fd4d98bab03faadb97b34396831e3780aea1" >/dev/null
fi

TRUST_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "${OIDC_ARN}" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:${GH_ORG}@${GH_ORG_ID}/*:*",
            "repo:${GH_ORG}/*:*"
          ]
        }
      }
    }
  ]
}
EOF
)

if [[ "$ROLE_EXISTS" != "true" ]]; then
  echo "  → Creating IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam create-role \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --assume-role-policy-document "${TRUST_POLICY}" >/dev/null
else
  echo "  → Updating trust policy on IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam update-assume-role-policy \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-document "${TRUST_POLICY}" >/dev/null
fi

if [[ "$POLICY_ATTACHED" != "true" ]]; then
  echo "  → Attaching AdministratorAccess policy..."
  aws iam attach-role-policy \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-arn "arn:aws:iam::aws:policy/AdministratorAccess"
fi

AWS_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${AWS_OIDC_ROLE_NAME}"

if [[ "$BUCKET_EXISTS" != "true" ]]; then
  echo "  → Creating S3 state bucket: ${AWS_TFSTATE_BUCKET}..."
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${AWS_TFSTATE_BUCKET}" >/dev/null
  else
    aws s3api create-bucket \
      --bucket "${AWS_TFSTATE_BUCKET}" \
      --region "${AWS_REGION}" \
      --create-bucket-configuration LocationConstraint="${AWS_REGION}" >/dev/null
  fi
fi

echo "  → Enforcing S3 bucket versioning and public access block..."
aws s3api put-bucket-versioning \
  --bucket "${AWS_TFSTATE_BUCKET}" \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --bucket "${AWS_TFSTATE_BUCKET}" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "  → Syncing GitHub repository variables and secrets..."
for REPO in "$INFRA_REPO" "$APP_REPO"; do
  gh variable set AWS_ROLE_ARN --body "${AWS_ROLE_ARN}" --repo "${GH_ORG}/${REPO}"
  gh variable set AWS_REGION --body "${AWS_REGION}" --repo "${GH_ORG}/${REPO}"
  gh secret set DB_PASSWORD --body "${DB_PASSWORD}" --repo "${GH_ORG}/${REPO}"
done
gh variable set AWS_TFSTATE_BUCKET --body "${AWS_TFSTATE_BUCKET}" --repo "${GH_ORG}/${INFRA_REPO}"

echo "✓ AWS OIDC and S3 state backend are synced and ready."