#!/usr/bin/env bash
set -euo pipefail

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

AZURE_ENV_NAME="${AZURE_ENV_NAME:-azure-primary}"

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
  PLAN_PASSPHRASE="[EXISTS] GitHub Secret 'STATE_PASSPHRASE' (${INFRA_REPO}; local length OK:${#STATE_PASSPHRASE} chars)"
else
  PLAN_PASSPHRASE="[EXISTS] GitHub Secret 'STATE_PASSPHRASE' (${INFRA_REPO}; remote presence verified)"
fi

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
if [[ -n "$SP_OBJ_ID" ]]; then
  RBAC_ROLE_ID=$(az role assignment list \
    --assignee "$SP_OBJ_ID" \
    --role "$RBAC_ADMIN_ROLE" \
    --scope "/subscriptions/${AZ_SUB_ID}" \
    --query "[0].id" -o tsv 2>/dev/null || true)
fi
if [[ -z "$RBAC_ROLE_ID" ]]; then
  PLAN_RBAC="[CREATE] RBAC Role '${RBAC_ADMIN_ROLE}' on subscription (ABAC-constrained to AcrPull)"
else
  PLAN_RBAC="[EXISTS] RBAC Role '${RBAC_ADMIN_ROLE}' (constrained delegation)"
fi

# Helper to inspect a federated credential
declare -A FED_CRED_NAMES
declare -A FED_CRED_SUBJS
declare -A FED_CRED_ACTIONS
declare -a FED_CRED_KEYS
declare -a PLAN_FED_LINES

check_fed_cred() {
  local key="$1"
  local cred_name="$2"
  local expected_subj="$3"

  FED_CRED_KEYS+=("$key")
  FED_CRED_NAMES["$key"]="$cred_name"
  FED_CRED_SUBJS["$key"]="$expected_subj"

  if [[ -z "$APP_ID" ]]; then
    FED_CRED_ACTIONS["$key"]="CREATE"
    PLAN_FED_LINES+=("[CREATE] ${cred_name} ->${expected_subj}")
  else
    local existing_subj
    existing_subj=$(az ad app federated-credential show \
      --id "$APP_ID" \
      --federated-credential-id "$cred_name" \
      --query "subject" -o tsv 2>/dev/null || true)
    if [[ -z "$existing_subj" ]]; then
      FED_CRED_ACTIONS["$key"]="CREATE"
      PLAN_FED_LINES+=("[CREATE] ${cred_name} ->${expected_subj}")
    elif [[ "$existing_subj" != "$expected_subj" ]]; then
      FED_CRED_ACTIONS["$key"]="UPDATE"
      PLAN_FED_LINES+=("[UPDATE] ${cred_name} (subject drift ->${expected_subj})")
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

# Check GitHub Environment for Approval Gate
ENV_EXISTS=$(gh api "repos/${GH_ORG}/${INFRA_REPO}/environments/${AZURE_ENV_NAME}" --jq '.name' 2>/dev/null || true)
if [[ -z "$ENV_EXISTS" ]]; then
  PLAN_GH_ENV="[CREATE] GitHub Environment '${AZURE_ENV_NAME}' (reviewer:${GH_USER_LOGIN}, self-approval: enabled)"
else
  PLAN_GH_ENV="[UPDATE] GitHub Environment '${AZURE_ENV_NAME}' (reviewer:${GH_USER_LOGIN}, self-approval: enabled)"
fi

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

# ------------------------------------------------------------------------------
# 3. Display Target Subscription & Execution Plan
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo " Azure OIDC, Approval Environment & State Bootstrap — Plan"
echo "=================================================================="
echo "  Signed-in User:    ${AZ_USER}"
echo "  Subscription Name: ${AZ_SUB_NAME}"
echo "  Subscription ID:   ${AZ_SUB_ID}"
echo "  Tenant ID:         ${AZ_TENANT_ID}"
echo "  Target Region:     ${AZURE_LOCATION}"
echo "  GitHub Org:        ${GH_ORG} (ID:${GH_ORG_ID})"
echo "------------------------------------------------------------------"
echo " Planned Resource Actions:"
echo "  • ${PLAN_APP}"
echo "  • ${PLAN_SP}"
echo "  • ${PLAN_ROLE}"
echo "  • ${PLAN_RBAC}"
for LINE in "${PLAN_FED_LINES[@]}"; do
  echo "  • ${LINE}"
done
echo "  • ${PLAN_GH_ENV}"
echo "  • ${PLAN_RG}"
echo "  • ${PLAN_SA}"
echo "  • ${PLAN_CONTAINER}"
echo "  • ${PLAN_PASSPHRASE}"
echo "  • [SYNC]   GitHub Actions variables & DB_PASSWORD secret (${INFRA_REPO},${APP_REPO})"
echo "=================================================================="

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

if [[ -z "$RBAC_ROLE_ID" ]]; then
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

echo "  → Configuring GitHub Environment '${AZURE_ENV_NAME}' with self-approval..."
gh api --method PUT "repos/${GH_ORG}/${INFRA_REPO}/environments/${AZURE_ENV_NAME}" --input - >/dev/null <<EOF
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

echo "  → Syncing GitHub repository variables and secrets..."
for REPO in "${REPOS[@]}"; do
  gh variable set AZURE_CLIENT_ID --body "${APP_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_TENANT_ID --body "${AZ_TENANT_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_SUBSCRIPTION_ID --body "${AZ_SUB_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_LOCATION --body "${AZURE_LOCATION}" --repo "${GH_ORG}/${REPO}"
  printf '%s' "${DB_PASSWORD}" | gh secret set DB_PASSWORD --repo "${GH_ORG}/${REPO}"
done

gh variable set AZURE_TFSTATE_RG --body "${AZURE_TFSTATE_RG}" --repo "${GH_ORG}/${INFRA_REPO}"
gh variable set AZURE_TFSTATE_SA --body "${AZURE_TFSTATE_SA}" --repo "${GH_ORG}/${INFRA_REPO}"
gh variable set AZURE_TFSTATE_CONTAINER --body "${AZURE_TFSTATE_CONTAINER}" --repo "${GH_ORG}/${INFRA_REPO}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  GREEN=$'\033[0;32m'
  RESET=$'\033[0m'
else
  GREEN=''
  RESET=''
fi

echo "${GREEN}✓${RESET} Azure OIDC, approval environment, and OpenTofu state backend are ready."