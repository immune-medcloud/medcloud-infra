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
# 2. Display Target AWS Account & Confirm
# ------------------------------------------------------------------------------
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
AWS_CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
AWS_TFSTATE_BUCKET="medcloud-tfstate-${AWS_ACCOUNT_ID}-${AWS_REGION}"
OIDC_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

echo "=================================================================="
echo " AWS OIDC & OpenTofu S3 State Bootstrap"
echo "=================================================================="
echo "  Caller Identity:   ${AWS_CALLER_ARN}"
echo "  AWS Account ID:    ${AWS_ACCOUNT_ID}"
echo "  Target Region:     ${AWS_REGION}"
echo "  State S3 Bucket:   ${AWS_TFSTATE_BUCKET}"
echo "  IAM OIDC Role:     ${AWS_OIDC_ROLE_NAME}"
echo "  GitHub Org/Repos:  ${GH_ORG} (${INFRA_REPO}, ${APP_REPO})"
echo "=================================================================="

read -r -p "Proceed with bootstrapping in this AWS account? [y/N]: " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "Aborted by user. Export AWS_PROFILE=<profile> if you need to switch accounts."
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. IAM OIDC Provider
# ------------------------------------------------------------------------------
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "${OIDC_ARN}" &>/dev/null; then
  echo "  → Creating AWS IAM OIDC provider..."
  aws iam create-open-id-connect-provider \
    --url "https://token.actions.githubusercontent.com" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "6938fd4d98bab03faadb97b34396831e3780aea1" >/dev/null
else
  echo "  → AWS IAM OIDC provider already exists."
fi

# ------------------------------------------------------------------------------
# 4. IAM Role Scoped to GitHub Organization
# ------------------------------------------------------------------------------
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
        "StringLike": { "token.actions.githubusercontent.com:sub": "repo:${GH_ORG}/*:*" }
      }
    }
  ]
}
EOF
)

if ! aws iam get-role --role-name "${AWS_OIDC_ROLE_NAME}" &>/dev/null; then
  echo "  → Creating IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam create-role \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --assume-role-policy-document "${TRUST_POLICY}" >/dev/null
  aws iam attach-role-policy \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-arn "arn:aws:iam::aws:policy/AdministratorAccess"
else
  echo "  → Updating trust policy on existing IAM Role: ${AWS_OIDC_ROLE_NAME}..."
  aws iam update-assume-role-policy \
    --role-name "${AWS_OIDC_ROLE_NAME}" \
    --policy-document "${TRUST_POLICY}" >/dev/null
fi

AWS_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${AWS_OIDC_ROLE_NAME}"

# ------------------------------------------------------------------------------
# 5. Versioned & Encrypted S3 Bucket for OpenTofu State
# ------------------------------------------------------------------------------
if ! aws s3api head-bucket --bucket "${AWS_TFSTATE_BUCKET}" 2>/dev/null; then
  echo "  → Creating S3 state bucket: ${AWS_TFSTATE_BUCKET}..."
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${AWS_TFSTATE_BUCKET}" >/dev/null
  else
    aws s3api create-bucket \
      --bucket "${AWS_TFSTATE_BUCKET}" \
      --region "${AWS_REGION}" \
      --create-bucket-configuration LocationConstraint="${AWS_REGION}" >/dev/null
  fi

  aws s3api put-bucket-versioning \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --versioning-configuration Status=Enabled

  aws s3api put-public-access-block \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
else
  echo "  → S3 state bucket already exists."
fi

# ------------------------------------------------------------------------------
# 6. Inject GitHub Variables & Secrets
# ------------------------------------------------------------------------------
echo "  → Injecting AWS variables and DB secret into GitHub repos..."
for REPO in "$INFRA_REPO" "$APP_REPO"; do
  gh variable set AWS_ROLE_ARN --body "${AWS_ROLE_ARN}" --repo "${GH_ORG}/${REPO}"
  gh variable set AWS_REGION --body "${AWS_REGION}" --repo "${GH_ORG}/${REPO}"
  gh secret set DB_PASSWORD --body "${DB_PASSWORD}" --repo "${GH_ORG}/${REPO}"
done
gh variable set AWS_TFSTATE_BUCKET --body "${AWS_TFSTATE_BUCKET}" --repo "${GH_ORG}/${INFRA_REPO}"

echo "✓ AWS OIDC and S3 state backend ready."