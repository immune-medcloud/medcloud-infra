#!/usr/bin/env bash
set -euo pipefail

# Idempotently grants teammates least-privilege Kubernetes (kubectl) access:
#   - Azure AKS: assigns built-in 'Azure Kubernetes Service Cluster User Role'
#     at subscription scope (survives destroy/apply; keeps teammates read-only
#     on Azure cloud resources and preserves the OIDC SP's AcrPull-only ABAC).
#   - AWS EKS: creates an EKS Access Entry and associates AmazonEKSEditPolicy
#     scoped to namespace 'medcloud' (default) or AmazonEKSClusterAdminPolicy
#     at cluster scope (set AWS_EKS_DEV_SCOPE=cluster).
#
# Configuration (in scripts/bootstrap.env or exported environment variables):
#   AZURE_AKS_DEV_USERS="alice@example.com,bob@example.com"
#   AWS_EKS_DEV_ARNS="arn:aws:iam::123456789012:user/alice"
#   AWS_EKS_DEV_SCOPE="namespace"   # "namespace" (default, least privilege) or "cluster"
#   K8S_NAMESPACE="medcloud"        # default: medcloud
#   EKS_CLUSTER_NAME="eks-medcloud-secondary"
#
# Usage:
#   ./scripts/grant-cluster-access.sh            # runs configured cloud(s)
#   ./scripts/grant-cluster-access.sh --azure    # Azure AKS only
#   ./scripts/grant-cluster-access.sh --aws      # AWS EKS only

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/bootstrap.env"

RUN_AZURE="auto"
RUN_AWS="auto"

for arg in "$@"; do
  case "$arg" in
    --azure) RUN_AZURE="true"; RUN_AWS="false" ;;
    --aws)   RUN_AZURE="false"; RUN_AWS="true" ;;
    -h|--help)
      sed -n '4,23p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option '${arg}'. Use --azure, --aws, or --help." >&2
      exit 1
      ;;
  esac
done

if [[ -f "$ENV_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

AZURE_AKS_DEV_USERS="${AZURE_AKS_DEV_USERS:-}"
AWS_EKS_DEV_ARNS="${AWS_EKS_DEV_ARNS:-}"
AWS_EKS_DEV_SCOPE="${AWS_EKS_DEV_SCOPE:-namespace}"
AWS_REGION="${AWS_REGION:-eu-south-2}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-eks-medcloud-secondary}"
K8S_NAMESPACE="${K8S_NAMESPACE:-medcloud}"
AKS_USER_ROLE="Azure Kubernetes Service Cluster User Role"

if [[ "$RUN_AZURE" == "auto" ]]; then
  [[ -n "${AZURE_AKS_DEV_USERS}" ]] && RUN_AZURE="true" || RUN_AZURE="false"
fi
if [[ "$RUN_AWS" == "auto" ]]; then
  [[ -n "${AWS_EKS_DEV_ARNS}" ]] && RUN_AWS="true" || RUN_AWS="false"
fi

if [[ "$RUN_AZURE" == "false" && "$RUN_AWS" == "false" ]]; then
  echo "Nothing configured. Set AZURE_AKS_DEV_USERS and/or AWS_EKS_DEV_ARNS in ${ENV_FILE} (or export them) and re-run."
  exit 0
fi

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  GREEN=$'\033[0;32m'
  RESET=$'\033[0m'
else
  GREEN=''
  RESET=''
fi

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

print_plan_line() {
  local line="$1"
  if [[ "$line" == \[EXISTS\]* ]]; then
    echo "  ${GREEN}✓${RESET} ${line}"
  else
    echo "  • ${line}"
  fi
}

declare -a ALL_PLAN_LINES=()

# ------------------------------------------------------------------------------
# 1. Inspect Azure AKS Teammate Access
# ------------------------------------------------------------------------------
AZ_SUB_ID=""
AZ_SUB_NAME=""
declare -a AZ_CREATE_IDS=()
declare -a AZ_CREATE_LABELS=()

if [[ "$RUN_AZURE" == "true" ]]; then
  if [[ -z "${AZURE_AKS_DEV_USERS}" ]]; then
    echo "ERROR: AZURE_AKS_DEV_USERS is empty. Set comma-separated emails/UPNs or object IDs in ${ENV_FILE}." >&2
    exit 1
  fi
  if ! command -v az &>/dev/null; then
    echo "ERROR: Azure CLI ('az') is not installed." >&2
    exit 1
  fi
  if ! az account show &>/dev/null; then
    echo "ERROR: No active Azure CLI session. Run 'az login' first." >&2
    exit 1
  fi

  echo "Inspecting Azure AKS role assignments..."
  AZ_SUB_ID="$(az account show --query id -o tsv)"
  AZ_SUB_NAME="$(az account show --query name -o tsv)"

  IFS=',' read -r -a RAW_AZ_USERS <<< "${AZURE_AKS_DEV_USERS}"
  for raw_user in "${RAW_AZ_USERS[@]}"; do
    user="$(trim "$raw_user")"
    [[ -z "$user" ]] && continue

    if [[ "$user" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
      obj_id="$user"
    else
      obj_id="$(az ad user show --id "$user" --query id -o tsv 2>/dev/null || true)"
      if [[ -z "$obj_id" ]]; then
        # Guest/external accounts (#EXT# UPNs) match on mail attribute instead of UPN
        escaped_mail="${user//\'/\'\'}"
        obj_id="$(az ad user list --filter "mail eq '${escaped_mail}'" --query "[0].id" -o tsv 2>/dev/null || true)"
      fi
      if [[ -z "$obj_id" ]]; then
        echo "ERROR: Could not resolve Entra ID user '${user}'. Pass their Entra Object ID (UUID) or exact UPN." >&2
        exit 1
      fi
    fi

    existing_id="$(az role assignment list \
      --assignee "$obj_id" \
      --role "$AKS_USER_ROLE" \
      --scope "/subscriptions/${AZ_SUB_ID}" \
      --query "[0].id" -o tsv 2>/dev/null || true)"

    if [[ -n "$existing_id" ]]; then
      ALL_PLAN_LINES+=("[EXISTS] Azure AKS '${AKS_USER_ROLE}' -> ${user} (${obj_id})")
    else
      AZ_CREATE_IDS+=("$obj_id")
      AZ_CREATE_LABELS+=("$user")
      ALL_PLAN_LINES+=("[CREATE] Azure AKS '${AKS_USER_ROLE}' -> ${user} (${obj_id}) on subscription")
    fi
  done
fi

# ------------------------------------------------------------------------------
# 2. Inspect AWS EKS Teammate Access Entries
# ------------------------------------------------------------------------------
AWS_ACCOUNT_ID=""
EKS_ACTIVE="false"
declare -a EKS_CREATE_ENTRY_ARNS=()
declare -a EKS_ASSOC_POLICY_ARNS=()

if [[ "$RUN_AWS" == "true" ]]; then
  if [[ -z "${AWS_EKS_DEV_ARNS}" ]]; then
    echo "ERROR: AWS_EKS_DEV_ARNS is empty. Set comma-separated IAM user/role ARNs in ${ENV_FILE}." >&2
    exit 1
  fi
  if ! command -v aws &>/dev/null; then
    echo "ERROR: AWS CLI ('aws') is not installed." >&2
    exit 1
  fi
  if ! command -v jq &>/dev/null; then
    echo "ERROR: 'jq' is required for inspecting AWS EKS access policies." >&2
    exit 1
  fi
  if ! aws sts get-caller-identity --region us-east-1 &>/dev/null; then
    echo "ERROR: No active AWS CLI session. Run 'aws login' / 'aws sso login' first." >&2
    exit 1
  fi

  case "${AWS_EKS_DEV_SCOPE,,}" in
    namespace)
      EKS_POLICY_ARN="arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
      EKS_SCOPE_LABEL="namespace=${K8S_NAMESPACE} (AmazonEKSEditPolicy)"
      ;;
    cluster)
      EKS_POLICY_ARN="arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
      EKS_SCOPE_LABEL="cluster-wide (AmazonEKSClusterAdminPolicy)"
      ;;
    *)
      echo "ERROR: AWS_EKS_DEV_SCOPE must be 'namespace' or 'cluster' (got '${AWS_EKS_DEV_SCOPE}')." >&2
      exit 1
      ;;
  esac

  echo "Inspecting AWS EKS access entries (${EKS_CLUSTER_NAME} in ${AWS_REGION})..."
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --region us-east-1 --query Account --output text)"

  EKS_STATUS="$(aws eks describe-cluster \
    --region "${AWS_REGION}" \
    --name "${EKS_CLUSTER_NAME}" \
    --query "cluster.status" --output text 2>/dev/null || echo "NOT_FOUND")"

  if [[ "$EKS_STATUS" != "ACTIVE" ]]; then
    ALL_PLAN_LINES+=("[SKIP]   AWS EKS '${EKS_CLUSTER_NAME}' is '${EKS_STATUS}' (re-run after aws-infra.yml apply)")
  else
    EKS_ACTIVE="true"
    IFS=',' read -r -a RAW_AWS_ARNS <<< "${AWS_EKS_DEV_ARNS}"
    for raw_arn in "${RAW_AWS_ARNS[@]}"; do
      arn="$(trim "$raw_arn")"
      [[ -z "$arn" ]] && continue

      if [[ "$arn" == *":root" ]]; then
        echo "ERROR: EKS Access Entries do not support root ARN '${arn}'. Use an IAM user or role ARN." >&2
        exit 1
      fi
      if [[ "$arn" == *":assumed-role/"* ]]; then
        echo "ERROR: Pass the IAM role ARN (arn:aws:iam::<acct>:role/<Name>), not STS session ARN '${arn}'." >&2
        exit 1
      fi
      if [[ ! "$arn" =~ ^arn:aws:iam::[0-9]{12}:(user|role)/.+ ]]; then
        echo "ERROR: Invalid IAM principal ARN '${arn}' in AWS_EKS_DEV_ARNS." >&2
        exit 1
      fi

      if aws eks describe-access-entry \
        --region "${AWS_REGION}" \
        --cluster-name "${EKS_CLUSTER_NAME}" \
        --principal-arn "${arn}" &>/dev/null; then
        ALL_PLAN_LINES+=("[EXISTS] AWS EKS Access Entry -> ${arn}")

        POLICIES_JSON="$(aws eks list-associated-access-policies \
          --region "${AWS_REGION}" \
          --cluster-name "${EKS_CLUSTER_NAME}" \
          --principal-arn "${arn}" \
          --output json 2>/dev/null || echo '{"associatedAccessPolicies":[]}')"

        if [[ "${AWS_EKS_DEV_SCOPE,,}" == "namespace" ]]; then
          POLICY_MATCH="$(jq -r \
            --arg p "$EKS_POLICY_ARN" \
            --arg ns "$K8S_NAMESPACE" \
            '[.associatedAccessPolicies[]? | select(.policyArn == $p and .accessScope.type == "namespace" and ((.accessScope.namespaces // []) | index($ns) != null))] | length' \
            <<< "${POLICIES_JSON}")"
        else
          POLICY_MATCH="$(jq -r \
            --arg p "$EKS_POLICY_ARN" \
            '[.associatedAccessPolicies[]? | select(.policyArn == $p and .accessScope.type == "cluster")] | length' \
            <<< "${POLICIES_JSON}")"
        fi

        if [[ "${POLICY_MATCH}" -gt 0 ]]; then
          ALL_PLAN_LINES+=("[EXISTS] AWS EKS Policy ${EKS_SCOPE_LABEL} -> ${arn}")
        else
          EKS_ASSOC_POLICY_ARNS+=("$arn")
          ALL_PLAN_LINES+=("[CREATE] AWS EKS Policy ${EKS_SCOPE_LABEL} -> ${arn}")
        fi
      else
        EKS_CREATE_ENTRY_ARNS+=("$arn")
        EKS_ASSOC_POLICY_ARNS+=("$arn")
        ALL_PLAN_LINES+=("[CREATE] AWS EKS Access Entry -> ${arn}")
        ALL_PLAN_LINES+=("[CREATE] AWS EKS Policy ${EKS_SCOPE_LABEL} -> ${arn}")
      fi
    done
  fi
fi

# ------------------------------------------------------------------------------
# 3. Display Execution Plan
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo " Teammate Kubernetes Access (AKS & EKS) — Plan"
echo "=================================================================="
if [[ "$RUN_AZURE" == "true" ]]; then
  echo "  Azure Subscription: ${AZ_SUB_NAME} (${AZ_SUB_ID})"
fi
if [[ "$RUN_AWS" == "true" ]]; then
  echo "  AWS Account/Region: ${AWS_ACCOUNT_ID} / ${AWS_REGION} (${EKS_CLUSTER_NAME})"
fi
echo "------------------------------------------------------------------"
echo " Planned Actions:"
CHANGES_NEEDED="false"
for LINE in "${ALL_PLAN_LINES[@]}"; do
  print_plan_line "${LINE}"
  if [[ "$LINE" =~ ^\[(CREATE|UPDATE)\] ]]; then
    CHANGES_NEEDED="true"
  fi
done
echo "=================================================================="

if [[ "$CHANGES_NEEDED" == "false" ]]; then
  echo "${GREEN}✓${RESET} Configuration matches the desired state — nothing to apply."
  exit 0
fi

read -r -p "Apply this plan? [y/N]: " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "Aborted by user."
  exit 0
fi

# ------------------------------------------------------------------------------
# 4. Execute Idempotent Grants
# ------------------------------------------------------------------------------
for i in "${!AZ_CREATE_IDS[@]}"; do
  obj_id="${AZ_CREATE_IDS[$i]}"
  label="${AZ_CREATE_LABELS[$i]}"
  echo "  → Assigning '${AKS_USER_ROLE}' to ${label} (${obj_id})..."
  az role assignment create \
    --assignee-object-id "$obj_id" \
    --assignee-principal-type "User" \
    --role "$AKS_USER_ROLE" \
    --scope "/subscriptions/${AZ_SUB_ID}" >/dev/null
done

if [[ "$EKS_ACTIVE" == "true" ]]; then
  for arn in "${EKS_CREATE_ENTRY_ARNS[@]}"; do
    echo "  → Creating EKS Access Entry for ${arn}..."
    aws eks create-access-entry \
      --region "${AWS_REGION}" \
      --cluster-name "${EKS_CLUSTER_NAME}" \
      --principal-arn "${arn}" \
      --type STANDARD >/dev/null
  done

  for arn in "${EKS_ASSOC_POLICY_ARNS[@]}"; do
    echo "  → Associating ${EKS_SCOPE_LABEL} for ${arn}..."
    if [[ "${AWS_EKS_DEV_SCOPE,,}" == "namespace" ]]; then
      aws eks associate-access-policy \
        --region "${AWS_REGION}" \
        --cluster-name "${EKS_CLUSTER_NAME}" \
        --principal-arn "${arn}" \
        --policy-arn "${EKS_POLICY_ARN}" \
        --access-scope "type=namespace,namespaces=${K8S_NAMESPACE}" >/dev/null
    else
      aws eks associate-access-policy \
        --region "${AWS_REGION}" \
        --cluster-name "${EKS_CLUSTER_NAME}" \
        --principal-arn "${arn}" \
        --policy-arn "${EKS_POLICY_ARN}" \
        --access-scope "type=cluster" >/dev/null
    fi
  done
fi

echo "${GREEN}✓${RESET} Teammate Kubernetes access is ready."
