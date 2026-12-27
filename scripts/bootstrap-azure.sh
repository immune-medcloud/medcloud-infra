#!/usr/bin/env bash
set -euo pipefail

# Bootstraps Azure OIDC federation (immutable org/repo IDs), constrained
# AcrPull-only RBAC delegation, the azure-primary GitHub Environment gate,
# and the Azure Storage Account backend for OpenTofu.
#
# Usage:
#   ./scripts/bootstrap-azure.sh
#   FORCE_SYNC_DB_PASSWORD=true ./scripts/bootstrap-azure.sh   # rotate DB_PASSWORD

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/bootstrap.env"

# ------------------------------------------------------------------------------
# 1. Pre-Flight CLI & Config Checks
# ------------------------------------------------------------------------------
if ! command -v az &>/dev/null; then
  echo "ERROR: Azure CLI ('az') is not installed."
  echo "Install it using one of the following methods, then run 'az login':"
  printf "  • %-18s %s\n" \
    "Fedora / RHEL:"   "sudo dnf install -y azure-cli" \
    "Debian / Ubuntu:" "curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash" \
    "macOS:"           "brew install azure-cli"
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
: "${AZURE_LOCATION:?Set AZURE_LOCATION in ${ENV_FILE}}"
: "${AZURE_OIDC_APP_NAME:?Set AZURE_OIDC_APP_NAME in ${ENV_FILE}}"
: "${AZURE_TFSTATE_RG:?Set AZURE_TFSTATE_RG in ${ENV_FILE}}"
: "${AZURE_TFSTATE_CONTAINER:?Set AZURE_TFSTATE_CONTAINER in ${ENV_FILE}}"

AZURE_ENV_NAME="${AZURE_ENV_NAME:-azure-primary}"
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

if ! az account show &>/dev/null; then
  echo "ERROR: No active Azure CLI session found. Run 'az login' first."
  exit 1
fi

# Verify dedicated OpenTofu state encryption secret before running Azure checks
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

normalize_condition() {
  printf '%s' "${1:-}" | tr '\t\r\n' '   ' | tr -s ' ' | sed 's/^ //;s/ $//'
}

# ------------------------------------------------------------------------------
# 2. Inspect Current State & Build Execution Plan
# ------------------------------------------------------------------------------
echo "Inspecting Azure subscription and GitHub OIDC / Environment state..."

AZ_SUB_ID=$(az account show --query id -o tsv)
AZ_SUB_NAME=$(az account show --query name -o tsv)
AZ_TENANT_ID=$(az account show --query tenantId -o tsv)
AZ_USER=$(az account show --query user.name -o tsv)

SUB_HASH=$(echo -n "$AZ_SUB_ID" | sha256sum | cut -c1-8)
AZURE_TFSTATE_SA="stmedcloudtf${SUB_HASH}"
GH_ORG_ID=$(gh api "orgs/${GH_ORG}" --jq '.id')
GH_USER_LOGIN=$(gh api user --jq '.login')
GH_USER_ID=$(gh api user --jq '.id')

# Check Entra ID App, Service Principal & Subscription Role
APP_ID=$(az ad app list --display-name "${AZURE_OIDC_APP_NAME}" --query "[0].appId" -o tsv)
if [[ -z "$APP_ID" ]]; then
  PLAN_APP="[CREATE] Entra ID App '${AZURE_OIDC_APP_NAME}'"
  PLAN_SP="[CREATE] Service Principal for '${AZURE_OIDC_APP_NAME}'"
  PLAN_ROLE="[CREATE] RBAC Role 'Contributor' on /subscriptions/${AZ_SUB_ID}"
  SP_OBJ_ID=""
  ROLE_ID=""
else
  PLAN_APP="[EXISTS] Entra ID App '${AZURE_OIDC_APP_NAME}' (${APP_ID})"
  SP_OBJ_ID=$(az ad sp show --id "$APP_ID" --query id -o tsv 2>/dev/null || true)
  if [[ -z "$SP_OBJ_ID" ]]; then
    PLAN_SP="[CREATE] Service Principal for '${AZURE_OIDC_APP_NAME}'"
    PLAN_ROLE="[CREATE] RBAC Role 'Contributor' on /subscriptions/${AZ_SUB_ID}"
    ROLE_ID=""
  else
    PLAN_SP="[EXISTS] Service Principal (${SP_OBJ_ID})"
    ROLE_ID=$(az role assignment list \
      --assignee "$SP_OBJ_ID" \
      --role "Contributor" \
      --scope "/subscriptions/${AZ_SUB_ID}" \
      --query "[0].id" -o tsv 2>/dev/null || true)
    if [[ -z "$ROLE_ID" ]]; then
      PLAN_ROLE="[CREATE] RBAC Role 'Contributor' on /subscriptions/${AZ_SUB_ID}"
    else
      PLAN_ROLE="[EXISTS] RBAC Role 'Contributor' on subscription"
    fi
  fi
fi

# Check constrained RBAC delegation (AcrPull only) for the OIDC principal.
# Contributor cannot create role assignments, but OpenTofu must grant the AKS
# kubelet identity AcrPull on the ACR (ADR-006). The ABAC condition restricts
# the delegation to assigning/removing AcrPull and nothing else.
ACRPULL_ROLE_GUID="7f951dda-4ed3-4680-a7ca-43fe172d538d"
RBAC_ADMIN_ROLE="Role Based Access Control Administrator"
RBAC_CONDITION="((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${ACRPULL_ROLE_GUID}})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${ACRPULL_ROLE_GUID}}))"
RBAC_ROLE_ID=""
RBAC_ACTION="CREATE"
if [[ -n "$SP_OBJ_ID" ]]; then
  RBAC_ROLE_ID=$(az role assignment list \
    --assignee "$SP_OBJ_ID" \
    --role "$RBAC_ADMIN_ROLE" \
    --scope "/subscriptions/${AZ_SUB_ID}" \
    --query "[0].id" -o tsv 2>/dev/null || true)

  if [[ -n "$RBAC_ROLE_ID" ]]; then
    EXISTING_COND_RAW=$(az role assignment list \
      --assignee "$SP_OBJ_ID" \
      --role "$RBAC_ADMIN_ROLE" \
      --scope "/subscriptions/${AZ_SUB_ID}" \
      --query "[0].condition" -o tsv 2>/dev/null || true)
    EXISTING_COND_VER=$(az role assignment list \
      --assignee "$SP_OBJ_ID" \
      --role "$RBAC_ADMIN_ROLE" \
      --scope "/subscriptions/${AZ_SUB_ID}" \
      --query "[0].conditionVersion" -o tsv 2>/dev/null \
      | tr -d '[:space:]' || true)
    EXISTING_COND=$(normalize_condition "$EXISTING_COND_RAW")
    EXPECTED_COND=$(normalize_condition "$RBAC_CONDITION")

    if [[ "$EXISTING_COND" == "$EXPECTED_COND" && "$EXISTING_COND_VER" == "2.0" ]]; then
      RBAC_ACTION="SKIP"
    else
      RBAC_ACTION="UPDATE"
    fi
  fi
fi

case "$RBAC_ACTION" in
  CREATE) PLAN_RBAC="[CREATE] RBAC Role '${RBAC_ADMIN_ROLE}' on subscription (ABAC-constrained to AcrPull)" ;;
  UPDATE) PLAN_RBAC="[UPDATE] RBAC Role '${RBAC_ADMIN_ROLE}' (ABAC condition/version drift -> AcrPull only)" ;;
  SKIP)   PLAN_RBAC="[EXISTS] RBAC Role '${RBAC_ADMIN_ROLE}' (ABAC condition matches)" ;;
esac

# Helper to inspect a federated credential
declare -A FED_CRED_NAMES=()
declare -A FED_CRED_SUBJS=()
declare -A FED_CRED_ACTIONS=()
declare -a FED_CRED_KEYS=()
declare -a PLAN_FED_LINES=()

check_fed_cred() {
  local key="$1"
  local cred_name="$2"
  local expected_subj="$3"

  FED_CRED_KEYS+=("$key")
  FED_CRED_NAMES["$key"]="$cred_name"
  FED_CRED_SUBJS["$key"]="$expected_subj"

  if [[ -z "$APP_ID" ]]; then
    FED_CRED_ACTIONS["$key"]="CREATE"
    PLAN_FED_LINES+=("[CREATE] ${cred_name} -> ${expected_subj}")
  else
    local existing_subj
    existing_subj=$(az ad app federated-credential show \
      --id "$APP_ID" \
      --federated-credential-id "$cred_name" \
      --query "subject" -o tsv 2>/dev/null || true)
    if [[ -z "$existing_subj" ]]; then
      FED_CRED_ACTIONS["$key"]="CREATE"
      PLAN_FED_LINES+=("[CREATE] ${cred_name} -> ${expected_subj}")
    elif [[ "$existing_subj" != "$expected_subj" ]]; then
      FED_CRED_ACTIONS["$key"]="UPDATE"
      PLAN_FED_LINES+=("[UPDATE] ${cred_name} (subject drift -> ${expected_subj})")
    else
      FED_CRED_ACTIONS["$key"]="SKIP"
      PLAN_FED_LINES+=("[EXISTS] ${cred_name} (subject matches)")
    fi
  fi
}

REPOS=("$INFRA_REPO" "$APP_REPO")
for REPO in "${REPOS[@]}"; do
  REPO_ID=$(gh api "repos/${GH_ORG}/${REPO}" --jq '.id')
  check_fed_cred "${REPO}-main" "gh-${REPO}-main" "repo:${GH_ORG}@${GH_ORG_ID}/${REPO}@${REPO_ID}:ref:refs/heads/main"
  if [[ "$REPO" == "$INFRA_REPO" ]]; then
    check_fed_cred "${REPO}-env" "gh-${REPO}-env-${AZURE_ENV_NAME}" "repo:${GH_ORG}@${GH_ORG_ID}/${REPO}@${REPO_ID}:environment:${AZURE_ENV_NAME}"
  fi
done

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
if ENV_CHECK=$(gh api "repos/${GH_ORG}/${INFRA_REPO}/environments/${AZURE_ENV_NAME}" \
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
  MISSING) PLAN_GH_ENV="[CREATE] GitHub Environment '${AZURE_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  DRIFT)   PLAN_GH_ENV="[UPDATE] GitHub Environment '${AZURE_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  MATCH)   PLAN_GH_ENV="[EXISTS] GitHub Environment '${AZURE_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
  *)       ENV_CHECK="DRIFT"
           PLAN_GH_ENV="[UPDATE] GitHub Environment '${AZURE_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})" ;;
esac

# Check Remote State Resource Group, Storage Account & Container
RG_EXISTS=$(az group exists --name "${AZURE_TFSTATE_RG}")
if [[ "$RG_EXISTS" == "true" ]]; then
  PLAN_RG="[EXISTS] Resource Group '${AZURE_TFSTATE_RG}'"
else
  PLAN_RG="[CREATE] Resource Group '${AZURE_TFSTATE_RG}' (${AZURE_LOCATION})"
fi

SA_EXISTS=$(az storage account show \
  --name "${AZURE_TFSTATE_SA}" \
  --resource-group "${AZURE_TFSTATE_RG}" \
  --query "name" -o tsv 2>/dev/null || true)

if [[ -z "$SA_EXISTS" ]]; then
  PLAN_SA="[CREATE] Storage Account '${AZURE_TFSTATE_SA}' (Standard_LRS, TLS 1.2)"
  PLAN_CONTAINER="[CREATE] Blob Container '${AZURE_TFSTATE_CONTAINER}'"
  CONTAINER_EXISTS="false"
else
  PLAN_SA="[EXISTS] Storage Account '${AZURE_TFSTATE_SA}'"
  SA_KEY=$(az storage account keys list \
    --resource-group "${AZURE_TFSTATE_RG}" \
    --account-name "${AZURE_TFSTATE_SA}" \
    --query "[0].value" -o tsv 2>/dev/null || true)
  CONTAINER_EXISTS=$(az storage container exists \
    --name "${AZURE_TFSTATE_CONTAINER}" \
    --account-name "${AZURE_TFSTATE_SA}" \
    --account-key "${SA_KEY}" \
    --query "exists" -o tsv 2>/dev/null || echo "false")
  if [[ "$CONTAINER_EXISTS" == "true" ]]; then
    PLAN_CONTAINER="[EXISTS] Blob Container '${AZURE_TFSTATE_CONTAINER}'"
  else
    PLAN_CONTAINER="[CREATE] Blob Container '${AZURE_TFSTATE_CONTAINER}'"
  fi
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
  if [[ -n "$APP_ID" ]]; then
    check_gh_var "$REPO" "AZURE_CLIENT_ID" "$APP_ID"
  else
    GH_VAR_ACTIONS["${REPO}:AZURE_CLIENT_ID"]="CREATE"
    PLAN_GH_SYNC_LINES+=("[CREATE] Variable 'AZURE_CLIENT_ID' in ${REPO} (after app creation)")
  fi
  check_gh_var "$REPO" "AZURE_TENANT_ID" "$AZ_TENANT_ID"
  check_gh_var "$REPO" "AZURE_SUBSCRIPTION_ID" "$AZ_SUB_ID"
  check_gh_var "$REPO" "AZURE_LOCATION" "$AZURE_LOCATION"
done
check_gh_var "$INFRA_REPO" "AZURE_TFSTATE_RG" "$AZURE_TFSTATE_RG"
check_gh_var "$INFRA_REPO" "AZURE_TFSTATE_SA" "$AZURE_TFSTATE_SA"
check_gh_var "$INFRA_REPO" "AZURE_TFSTATE_CONTAINER" "$AZURE_TFSTATE_CONTAINER"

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
# 3. Display Target Subscription & Execution Plan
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
echo " Azure OIDC, Approval Environment & State Bootstrap — Plan"
echo "=================================================================="
echo "  Signed-in User:    ${AZ_USER}"
echo "  Subscription Name: ${AZ_SUB_NAME}"
echo "  Subscription ID:   ${AZ_SUB_ID}"
echo "  Tenant ID:         ${AZ_TENANT_ID}"
echo "  Target Region:     ${AZURE_LOCATION}"
echo "  Environment Gate:  ${AZURE_ENV_NAME}"
echo "  GitHub Org:        ${GH_ORG} (ID: ${GH_ORG_ID})"
echo "------------------------------------------------------------------"
echo " Planned Resource Actions:"
ALL_PLAN_LINES=(
  "$PLAN_APP" "$PLAN_SP" "$PLAN_ROLE" "$PLAN_RBAC"
  "${PLAN_FED_LINES[@]}"
  "$PLAN_GH_ENV" "$PLAN_RG" "$PLAN_SA" "$PLAN_CONTAINER" "$PLAN_PASSPHRASE"
  "${PLAN_GH_SYNC_LINES[@]}"
)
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
  echo "Aborted by user. Switch subscriptions with 'az account set --subscription <ID>' if needed."
  exit 0
fi

# ------------------------------------------------------------------------------
# 4. Execute Idempotent Provisioning
# ------------------------------------------------------------------------------
if [[ -z "$APP_ID" ]]; then
  echo "  → Creating Entra ID App: ${AZURE_OIDC_APP_NAME}..."
  APP_ID=$(az ad app create --display-name "${AZURE_OIDC_APP_NAME}" --query appId -o tsv)
fi

if [[ -z "$SP_OBJ_ID" ]]; then
  echo "  → Creating Service Principal..."
  SP_OBJ_ID=$(az ad sp create --id "$APP_ID" --query id -o tsv)
fi

if [[ -z "$ROLE_ID" ]]; then
  echo "  → Assigning 'Contributor' role on subscription..."
  az role assignment create \
    --assignee-object-id "$SP_OBJ_ID" \
    --assignee-principal-type "ServicePrincipal" \
    --role "Contributor" \
    --scope "/subscriptions/${AZ_SUB_ID}" >/dev/null
fi

if [[ "$RBAC_ACTION" == "UPDATE" ]]; then
  echo "  → Removing drifted '${RBAC_ADMIN_ROLE}' assignment before recreating with AcrPull-only condition..."
  az role assignment delete --ids "$RBAC_ROLE_ID" >/dev/null
  RBAC_ACTION="CREATE"
fi

if [[ "$RBAC_ACTION" == "CREATE" ]]; then
  echo "  → Assigning constrained '${RBAC_ADMIN_ROLE}' (AcrPull only) on subscription..."
  az role assignment create \
    --assignee-object-id "$SP_OBJ_ID" \
    --assignee-principal-type "ServicePrincipal" \
    --role "$RBAC_ADMIN_ROLE" \
    --scope "/subscriptions/${AZ_SUB_ID}" \
    --condition "$RBAC_CONDITION" \
    --condition-version "2.0" \
    --description "MedCloud CI: may only assign AcrPull (AKS kubelet -> ACR)" >/dev/null
fi

for KEY in "${FED_CRED_KEYS[@]}"; do
  CRED_NAME="${FED_CRED_NAMES[$KEY]}"
  SUBJ="${FED_CRED_SUBJS[$KEY]}"
  ACTION="${FED_CRED_ACTIONS[$KEY]}"
  PAYLOAD="{
    \"name\": \"${CRED_NAME}\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"${SUBJ}\",
    \"audiences\": [\"api://AzureADTokenExchange\"]
  }"

  if [[ "$ACTION" == "CREATE" ]]; then
    echo "  → Creating federated credential ${CRED_NAME}..."
    az ad app federated-credential create --id "$APP_ID" --parameters "$PAYLOAD" >/dev/null
  elif [[ "$ACTION" == "UPDATE" ]]; then
    echo "  → Updating federated credential ${CRED_NAME}..."
    az ad app federated-credential update \
      --id "$APP_ID" \
      --federated-credential-id "$CRED_NAME" \
      --parameters "$PAYLOAD" >/dev/null
  fi
done

if [[ "$ENV_CHECK" != "MATCH" ]]; then
  echo "  → Configuring GitHub Environment '${AZURE_ENV_NAME}' (reviewers: ${REVIEWERS_DISPLAY}; self-approval: ${SELF_APPROVAL_LABEL})..."
  gh api --method PUT "repos/${GH_ORG}/${INFRA_REPO}/environments/${AZURE_ENV_NAME}" --input - >/dev/null <<EOF
{
  "wait_timer": 0,
  "prevent_self_review": ${PREVENT_SELF_REVIEW},
  "reviewers": ${REVIEWERS_JSON}
}
EOF
fi

if [[ "$RG_EXISTS" != "true" ]]; then
  echo "  → Creating Resource Group ${AZURE_TFSTATE_RG}..."
  az group create --name "${AZURE_TFSTATE_RG}" --location "${AZURE_LOCATION}" >/dev/null
fi

if [[ -z "$SA_EXISTS" ]]; then
  echo "  → Creating Storage Account ${AZURE_TFSTATE_SA}..."
  az storage account create \
    --name "${AZURE_TFSTATE_SA}" \
    --resource-group "${AZURE_TFSTATE_RG}" \
    --location "${AZURE_LOCATION}" \
    --sku "Standard_LRS" \
    --kind "StorageV2" \
    --min-tls-version "TLS1_2" \
    --allow-blob-public-access false >/dev/null
fi

if [[ "$CONTAINER_EXISTS" != "true" ]]; then
  echo "  → Creating Blob Container ${AZURE_TFSTATE_CONTAINER}..."
  SA_KEY=$(az storage account keys list \
    --resource-group "${AZURE_TFSTATE_RG}" \
    --account-name "${AZURE_TFSTATE_SA}" \
    --query "[0].value" -o tsv)
  az storage container create \
    --name "${AZURE_TFSTATE_CONTAINER}" \
    --account-name "${AZURE_TFSTATE_SA}" \
    --account-key "${SA_KEY}" >/dev/null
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
  sync_gh_var "$REPO" "AZURE_CLIENT_ID" "$APP_ID"
  sync_gh_var "$REPO" "AZURE_TENANT_ID" "$AZ_TENANT_ID"
  sync_gh_var "$REPO" "AZURE_SUBSCRIPTION_ID" "$AZ_SUB_ID"
  sync_gh_var "$REPO" "AZURE_LOCATION" "$AZURE_LOCATION"
  if [[ "${DB_PW_ACTIONS[$REPO]}" != "SKIP" ]]; then
    echo "  → ${DB_PW_ACTIONS[$REPO]} secret 'DB_PASSWORD' in ${REPO}..."
    printf '%s' "${DB_PASSWORD}" | gh secret set DB_PASSWORD --repo "${GH_ORG}/${REPO}"
  fi
done

sync_gh_var "$INFRA_REPO" "AZURE_TFSTATE_RG" "$AZURE_TFSTATE_RG"
sync_gh_var "$INFRA_REPO" "AZURE_TFSTATE_SA" "$AZURE_TFSTATE_SA"
sync_gh_var "$INFRA_REPO" "AZURE_TFSTATE_CONTAINER" "$AZURE_TFSTATE_CONTAINER"

echo "${GREEN}✓${RESET} Azure OIDC, approval environment, and OpenTofu state backend are ready."
