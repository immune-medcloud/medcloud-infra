#!/usr/bin/env bash
set -euo pipefail

# Bootstraps AWS OIDC federation (immutable org/repo IDs), the aws-standby GitHub
# Environment gate, optional opt-in region activation (e.g., eu-south-2), and the
# versioned/private S3 state bucket for OpenTofu.
#
# Usage:
#   ./scripts/bootstrap-aws.sh
#   FORCE_SYNC_DB_PASSWORD=true ./scripts/bootstrap-aws.sh   # rotate DB_PASSWORD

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

AWS_ENV_NAME="${AWS_ENV_NAME:-aws-standby}"
GH_ENV_REVIEWERS="${GH_ENV_REVIEWERS:-}"
GH_ENV_ALLOW_SELF_APPROVAL="${GH_ENV_ALLOW_SELF_APPROVAL:-true}"
FORCE_SYNC_DB_PASSWORD="${FORCE_SYNC_DB_PASSWORD:-false}"

case "${GH_ENV_ALLOW_SELF_APPROVAL,,}" in
  true)
    PREVENT_SELF_REVIEW="false"
    SELF_APPROVAL_LABEL="enabled"
    ;;
  false)
    PREVENT_SELF_REVIEW="true"
    SELF_APPROVAL_LABEL="disabled"
    ;;
  *)
    echo "ERROR: GH_ENV_ALLOW_SELF_APPROVAL must be 'true' or 'false' (got '${GH_ENV_ALLOW_SELF_APPROVAL}')." >&2
    exit 1
    ;;
esac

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
AWS_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${AWS_OIDC_ROLE_NAME}"

GH_ORG_ID=$(gh api "orgs/${GH_ORG}" --jq '.id')
GH_USER_LOGIN=$(gh api user --jq '.login')
GH_USER_ID=$(gh api user --jq '.id')
INFRA_REPO_ID=$(gh api "repos/${GH_ORG}/${INFRA_REPO}" --jq '.id')
APP_REPO_ID=$(gh api "repos/${GH_ORG}/${APP_REPO}" --jq '.id')
REPOS=("$INFRA_REPO" "$APP_REPO")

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
  ROLE_ACTION="CREATE"
  POLICY_ATTACHED="false"
  PLAN_ROLE="[CREATE] IAM Role '${AWS_OIDC_ROLE_NAME}' (scoped to exact org/repo IDs)"
  PLAN_POLICY="[CREATE] Attach Managed Policy 'AdministratorAccess'"
fi

# Resolve GitHub Environment reviewers: signed-in user + optional GH_ENV_REVIEWERS (deduped, max 6)
declare -A SEEN_REVIEWER_IDS=()
declare -a REVIEWER_IDS=()
declare -a REVIEWER_LOGINS=()

SEEN_REVIEWER_IDS["$GH_USER_ID"]=1
REVIEWER_IDS+=("$GH_USER_ID")
REVIEWER_LOGINS+=("$GH_USER_LOGIN")

if [[ -n "${GH_ENV_REVIEWERS}" ]]; then
  IFS=',' read -r -a EXTRA_REVIEWERS <<< "${GH_ENV_REVIEWERS}"
  for raw_login in "${EXTRA_REVIEWERS[@]}"; do
    login="${raw_login#"${raw_login%%[![:space:]]*}"}"
    login="${login%"${login##*[![:space:]]}"}"
    [[ -z "$login" ]] && continue
    if [[ ! "$login" =~ ^[A-Za-z0-9-]+$ ]]; then
      echo "ERROR: Invalid GitHub username '${login}' in GH_ENV_REVIEWERS." >&2
      exit 1
    fi
    if [[ "${login,,}" == "${GH_USER_LOGIN,,}" ]]; then
      continue
    fi
    if ! uid=$(gh api "users/${login}" --jq '.id' 2>/dev/null) || [[ -z "$uid" ]]; then
      echo "ERROR: Could not resolve GitHub user '${login}' from GH_ENV_REVIEWERS." >&2
      exit 1
    fi
    if [[ -z "${SEEN_REVIEWER_IDS[$uid]:-}" ]]; then
      SEEN_REVIEWER_IDS["$uid"]=1
      REVIEWER_IDS+=("$uid")
      REVIEWER_LOGINS+=("$login")
    fi
  done
fi

if [[ "${#REVIEWER_IDS[@]}" -gt 6 ]]; then
  echo "ERROR: GitHub Environments support at most 6 reviewers (resolved ${#REVIEWER_IDS[@]})." >&2
  exit 1
fi

mapfile -t SORTED_REVIEWER_IDS < <(printf '%s\n' "${REVIEWER_IDS[@]}" | sort -n)
EXPECTED_REVIEWER_IDS_JSON="[$(IFS=,; echo "${SORTED_REVIEWER_IDS[*]}")]"
REVIEWERS_JSON="["
for i in "${!SORTED_REVIEWER_IDS[@]}"; do
  if [[ "$i" -gt 0 ]]; then
    REVIEWERS_JSON+=","
  fi
  REVIEWERS_JSON+="{\"type\":\"User\",\"id\":${SORTED_REVIEWER_IDS[$i]}}"
done
REVIEWERS_JSON+="]"
REVIEWERS_DISPLAY=$(printf '%s, ' "${REVIEWER_LOGINS[@]}")
REVIEWERS_DISPLAY="${REVIEWERS_DISPLAY%, }"

# Check GitHub Environment protection rules for Approval Gate
if ENV_CHECK=$(gh api "repos/${GH_ORG}/${INFRA_REPO}/environments/${AWS_ENV_NAME}" \
  --jq "
    (.protection_rules // []) as \$rules |
    ([\$rules[] | select(.type == \"wait_timer\") | .wait_timer][0] // 0) as \$wt |
    ([\$rules[] | select(.type == \"required_reviewers\")][0]) as \$rr |
    (\$rr.reviewers // []) as \$rev |
    if (\$wt == 0)
       and (\$rr != null)
       and ((\$rr.prevent_self_review // false) == ${PREVENT_SELF_REVIEW})
       and (([\$rev[] | select(.type != \"User\")] | length) == 0)
       and (([\$rev[].reviewer.id] | sort) == ${EXPECTED_REVIEWER_IDS_JSON})
    then \"MATCH\" else \"DRIFT\" end
  " 2>/dev/null); then
  :
else
  ENV_CHECK="MISSING"
fi

case "$ENV_CHECK" in
  MISSING) PLAN_GH_ENV="[CREATE] GitHub Environment '${AWS_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  DRIFT)   PLAN_GH_ENV="[UPDATE] GitHub Environment '${AWS_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  MATCH)   PLAN_GH_ENV="[EXISTS] GitHub Environment '${AWS_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  *)       ENV_CHECK="DRIFT"
           PLAN_GH_ENV="[UPDATE] GitHub Environment '${AWS_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
esac

# Check S3 State Bucket, versioning & public access block (defer query if region is not enabled yet)
BUCKET_VERSIONING_OK="false"
BUCKET_PAB_OK="false"
if [[ "${REGION_ACTION}" == "ENABLE" || "${REGION_ACTION}" == "WAIT" ]]; then
  BUCKET_EXISTS="false"
  PLAN_BUCKET="[CREATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (checked/created after '${AWS_REGION}' is enabled)"
elif aws s3api head-bucket --bucket "${AWS_TFSTATE_BUCKET}" --region "${AWS_REGION}" 2>/dev/null; then
  BUCKET_EXISTS="true"
  VER_STATUS=$(aws s3api get-bucket-versioning \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --query "Status" --output text 2>/dev/null || true)
  if [[ "${VER_STATUS}" == "Enabled" ]]; then
    BUCKET_VERSIONING_OK="true"
  fi

  PAB_RAW=$(aws s3api get-public-access-block \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --query "PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]" \
    --output text 2>/dev/null || true)
  PAB_NORM=$(printf '%s' "${PAB_RAW}" | tr '\t\r\n' '   ' | tr '[:upper:]' '[:lower:]' | tr -s ' ' | sed 's/^ //;s/ $//')
  if [[ "${PAB_NORM}" == "true true true true" ]]; then
    BUCKET_PAB_OK="true"
  fi

  if [[ "${BUCKET_VERSIONING_OK}" == "true" && "${BUCKET_PAB_OK}" == "true" ]]; then
    PLAN_BUCKET="[EXISTS] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (versioned, public access blocked)"
  else
    PLAN_BUCKET="[UPDATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (enforce versioning/public access block)"
  fi
else
  BUCKET_EXISTS="false"
  PLAN_BUCKET="[CREATE] S3 State Bucket '${AWS_TFSTATE_BUCKET}' (versioned, private)"
fi

# Check GitHub Actions Variables & DB_PASSWORD Secret
declare -A GH_VAR_ACTIONS=()
declare -A DB_PW_ACTIONS=()
declare -a PLAN_GH_SYNC_LINES=()

check_gh_var() {
  local repo="$1"
  local var_name="$2"
  local expected_val="$3"
  local current_val
  if current_val=$(gh variable get "$var_name" --repo "${GH_ORG}/${repo}" 2>/dev/null); then
    if [[ "$current_val" != "$expected_val" ]]; then
      GH_VAR_ACTIONS["${repo}:${var_name}"]="UPDATE"
      PLAN_GH_SYNC_LINES+=("[UPDATE] Variable '${var_name}' in ${repo} (value drift)")
    else
      GH_VAR_ACTIONS["${repo}:${var_name}"]="SKIP"
      PLAN_GH_SYNC_LINES+=("[EXISTS] Variable '${var_name}' in ${repo} (matches)")
    fi
  else
    GH_VAR_ACTIONS["${repo}:${var_name}"]="CREATE"
    PLAN_GH_SYNC_LINES+=("[CREATE] Variable '${var_name}' in ${repo}")
  fi
}

for REPO in "${REPOS[@]}"; do
  check_gh_var "$REPO" "AWS_ROLE_ARN" "$AWS_ROLE_ARN"
  check_gh_var "$REPO" "AWS_REGION" "$AWS_REGION"
done
check_gh_var "$INFRA_REPO" "AWS_TFSTATE_BUCKET" "$AWS_TFSTATE_BUCKET"

NEED_DB_PW="false"
for REPO in "${REPOS[@]}"; do
  REPO_SECRETS=$(gh secret list --repo "${GH_ORG}/${REPO}" --json name --jq '.[].name')
  if grep -qx "DB_PASSWORD" <<< "$REPO_SECRETS"; then
    if [[ "$FORCE_SYNC_DB_PASSWORD" == "true" ]]; then
      DB_PW_ACTIONS["$REPO"]="UPDATE"
      PLAN_GH_SYNC_LINES+=("[UPDATE] Secret 'DB_PASSWORD' in ${REPO} (FORCE_SYNC_DB_PASSWORD=true)")
      NEED_DB_PW="true"
    else
      DB_PW_ACTIONS["$REPO"]="SKIP"
      PLAN_GH_SYNC_LINES+=("[EXISTS] Secret 'DB_PASSWORD' in ${REPO} (kept; FORCE_SYNC_DB_PASSWORD=true to rotate)")
    fi
  else
    DB_PW_ACTIONS["$REPO"]="CREATE"
    PLAN_GH_SYNC_LINES+=("[CREATE] Secret 'DB_PASSWORD' in ${REPO}")
    NEED_DB_PW="true"
  fi
done

if [[ "$NEED_DB_PW" == "true" ]]; then
  LOWER_PW=$(printf '%s' "${DB_PASSWORD:-}" | tr '[:upper:]' '[:lower:]')
  if [[ -z "${DB_PASSWORD:-}" || "${#DB_PASSWORD}" -lt 12 || "$LOWER_PW" == *"changeme"* || "$LOWER_PW" == *"replace"* ]]; then
    echo "ERROR: DB_PASSWORD in ${ENV_FILE} is empty, shorter than 12 chars, or looks like a placeholder." >&2
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# 3. Display Target AWS Account & Execution Plan
# ------------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  GREEN=$'\033[0;32m'
  RESET=$'\033[0m'
else
  GREEN=''
  RESET=''
fi

print_plan_line() {
  local line="$1"
  if [[ "$line" == \[EXISTS\]* ]]; then
    echo "  ${GREEN}✓${RESET} ${line}"
  else
    echo "  • ${line}"
  fi
}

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
print_plan_line "${PLAN_REGION}"
print_plan_line "${PLAN_OIDC}"
print_plan_line "${PLAN_ROLE}"
echo "      - ${SUB_INFRA_MAIN}"
echo "      - ${SUB_INFRA_ENV}"
echo "      - ${SUB_APP_MAIN}"
print_plan_line "${PLAN_POLICY}"
print_plan_line "${PLAN_GH_ENV}"
print_plan_line "${PLAN_BUCKET}"
print_plan_line "${PLAN_PASSPHRASE}"
for LINE in "${PLAN_GH_SYNC_LINES[@]}"; do
  print_plan_line "${LINE}"
done
echo "=================================================================="

ALL_PLAN_LINES=(
  "$PLAN_REGION" "$PLAN_OIDC" "$PLAN_ROLE" "$PLAN_POLICY"
  "$PLAN_GH_ENV" "$PLAN_BUCKET" "$PLAN_PASSPHRASE"
  "${PLAN_GH_SYNC_LINES[@]}"
)
CHANGES_NEEDED="false"
for LINE in "${ALL_PLAN_LINES[@]}"; do
  if [[ "$LINE" =~ ^\[(CREATE|UPDATE|ENABLE|WAIT)\] ]]; then
    CHANGES_NEEDED="true"
  fi
done

if [[ "$CHANGES_NEEDED" == "false" ]]; then
  echo "${GREEN}✓${RESET} Configuration matches the desired state — nothing to apply."
  exit 0
fi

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

if [[ "$ENV_CHECK" != "MATCH" ]]; then
  echo "  → Configuring GitHub Environment '${AWS_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})..."
  gh api --method PUT "repos/${GH_ORG}/${INFRA_REPO}/environments/${AWS_ENV_NAME}" --input - >/dev/null <<EOF
{
  "wait_timer": 0,
  "prevent_self_review": ${PREVENT_SELF_REVIEW},
  "reviewers": ${REVIEWERS_JSON}
}
EOF
fi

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

if [[ "${BUCKET_VERSIONING_OK}" != "true" ]]; then
  echo "  → Enforcing S3 bucket versioning..."
  aws s3api put-bucket-versioning \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --versioning-configuration Status=Enabled
fi

if [[ "${BUCKET_PAB_OK}" != "true" ]]; then
  echo "  → Enforcing S3 bucket public access block..."
  aws s3api put-public-access-block \
    --bucket "${AWS_TFSTATE_BUCKET}" \
    --region "${AWS_REGION}" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
fi

sync_gh_var() {
  local repo="$1"
  local var_name="$2"
  local value="$3"
  local action="${GH_VAR_ACTIONS["${repo}:${var_name}"]:-CREATE}"
  if [[ "$action" != "SKIP" ]]; then
    echo "  → ${action} variable '${var_name}' in ${repo}..."
    gh variable set "$var_name" --body "$value" --repo "${GH_ORG}/${repo}"
  fi
}

echo "  → Checking GitHub repository variables and secrets for changes..."
for REPO in "${REPOS[@]}"; do
  sync_gh_var "$REPO" "AWS_ROLE_ARN" "$AWS_ROLE_ARN"
  sync_gh_var "$REPO" "AWS_REGION" "$AWS_REGION"
  if [[ "${DB_PW_ACTIONS[$REPO]}" != "SKIP" ]]; then
    echo "  → ${DB_PW_ACTIONS[$REPO]} secret 'DB_PASSWORD' in ${REPO}..."
    printf '%s' "${DB_PASSWORD}" | gh secret set DB_PASSWORD --repo "${GH_ORG}/${REPO}"
  fi
done
sync_gh_var "$INFRA_REPO" "AWS_TFSTATE_BUCKET" "$AWS_TFSTATE_BUCKET"

echo "${GREEN}✓${RESET} AWS region, OIDC, approval environment, and S3 state backend are ready."
