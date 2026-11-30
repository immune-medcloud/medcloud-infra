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
  echo "Install it via 'sudo dnf install -y gh' (or https://cli.github.com/) and run 'gh auth login'."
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

if ! az account show &>/dev/null; then
  echo "ERROR: No active Azure CLI session found. Run 'az login' first."
  exit 1
fi

# ------------------------------------------------------------------------------
# 2. Display Target Subscription & Confirm
# ------------------------------------------------------------------------------
AZ_SUB_ID=$(az account show --query id -o tsv)
AZ_SUB_NAME=$(az account show --query name -o tsv)
AZ_TENANT_ID=$(az account show --query tenantId -o tsv)
AZ_USER=$(az account show --query user.name -o tsv)

SUB_HASH=$(echo -n "$AZ_SUB_ID" | sha256sum | cut -c1-8)
AZURE_TFSTATE_SA="stmedcloudtf${SUB_HASH}"

echo "=================================================================="
echo " Azure OIDC & OpenTofu State Bootstrap (Self-Contained Subscription)"
echo "=================================================================="
echo "  Signed-in User:    ${AZ_USER}"
echo "  Subscription Name: ${AZ_SUB_NAME}"
echo "  Subscription ID:   ${AZ_SUB_ID}"
echo "  Tenant ID:         ${AZ_TENANT_ID}"
echo "  Target Region:     ${AZURE_LOCATION}"
echo "  State RG / SA:     ${AZURE_TFSTATE_RG} / ${AZURE_TFSTATE_SA}"
echo "  GitHub Org/Repos:  ${GH_ORG} (${INFRA_REPO}, ${APP_REPO})"
echo "=================================================================="

read -r -p "Proceed with bootstrapping in this Azure subscription? [y/N]: " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "Aborted by user. Switch subscriptions with 'az account set --subscription <ID>' if needed."
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. Entra ID App Registration & Service Principal
# ------------------------------------------------------------------------------
APP_ID=$(az ad app list --display-name "${AZURE_OIDC_APP_NAME}" --query "[0].appId" -o tsv)
if [[ -z "$APP_ID" ]]; then
  echo "  → Creating Entra ID App: ${AZURE_OIDC_APP_NAME}..."
  APP_ID=$(az ad app create --display-name "${AZURE_OIDC_APP_NAME}" --query appId -o tsv)
  az ad sp create --id "$APP_ID" >/dev/null
  sleep 5
  az role assignment create \
    --assignee "$APP_ID" \
    --role "Contributor" \
    --scope "/subscriptions/${AZ_SUB_ID}" >/dev/null
else
  echo "  → Entra ID App already exists (${APP_ID})."
fi

# ------------------------------------------------------------------------------
# 4. Federated Credentials (main branch + pull_request plans)
# ------------------------------------------------------------------------------
declare -A SUBJECT_TEMPLATES=(
  ["main"]="ref:refs/heads/main"
  ["pr"]="pull_request"
)

for REPO in "$INFRA_REPO" "$APP_REPO"; do
  for KEY in "${!SUBJECT_TEMPLATES[@]}"; do
    CRED_NAME="gh-${REPO}-${KEY}"
    SUBJ="repo:${GH_ORG}/${REPO}:${SUBJECT_TEMPLATES[$KEY]}"
    if ! az ad app federated-credential show --id "$APP_ID" --federated-credential-id "$CRED_NAME" &>/dev/null; then
      echo "  → Creating federated credential ${CRED_NAME} (${SUBJ})..."
      az ad app federated-credential create --id "$APP_ID" --parameters "{
        \"name\": \"${CRED_NAME}\",
        \"issuer\": \"https://token.actions.githubusercontent.com\",
        \"subject\": \"${SUBJ}\",
        \"audiences\": [\"api://AzureADTokenExchange\"]
      }" >/dev/null
    fi
  done
done

# ------------------------------------------------------------------------------
# 5. Remote State Resource Group & Storage Account
# ------------------------------------------------------------------------------
echo "  → Ensuring OpenTofu state Storage Account exists..."
az group create --name "${AZURE_TFSTATE_RG}" --location "${AZURE_LOCATION}" >/dev/null

if ! az storage account show --name "${AZURE_TFSTATE_SA}" --resource-group "${AZURE_TFSTATE_RG}" &>/dev/null; then
  az storage account create \
    --name "${AZURE_TFSTATE_SA}" \
    --resource-group "${AZURE_TFSTATE_RG}" \
    --location "${AZURE_LOCATION}" \
    --sku "Standard_LRS" \
    --kind "StorageV2" \
    --min-tls-version "TLS1_2" \
    --allow-blob-public-access false >/dev/null
fi

az storage container create \
  --name "${AZURE_TFSTATE_CONTAINER}" \
  --account-name "${AZURE_TFSTATE_SA}" \
  --auth-mode login >/dev/null 2>&1 || \
az storage container create \
  --name "${AZURE_TFSTATE_CONTAINER}" \
  --account-name "${AZURE_TFSTATE_SA}" >/dev/null

# ------------------------------------------------------------------------------
# 6. Inject GitHub Repository Variables & Secrets
# ------------------------------------------------------------------------------
echo "  → Injecting Azure variables and DB secret into GitHub repos..."
for REPO in "$INFRA_REPO" "$APP_REPO"; do
  gh variable set AZURE_CLIENT_ID --body "${APP_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_TENANT_ID --body "${AZ_TENANT_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_SUBSCRIPTION_ID --body "${AZ_SUB_ID}" --repo "${GH_ORG}/${REPO}"
  gh variable set AZURE_LOCATION --body "${AZURE_LOCATION}" --repo "${GH_ORG}/${REPO}"
  gh secret set DB_PASSWORD --body "${DB_PASSWORD}" --repo "${GH_ORG}/${REPO}"
done

gh variable set AZURE_TFSTATE_RG --body "${AZURE_TFSTATE_RG}" --repo "${GH_ORG}/${INFRA_REPO}"
gh variable set AZURE_TFSTATE_SA --body "${AZURE_TFSTATE_SA}" --repo "${GH_ORG}/${INFRA_REPO}"
gh variable set AZURE_TFSTATE_CONTAINER --body "${AZURE_TFSTATE_CONTAINER}" --repo "${GH_ORG}/${INFRA_REPO}"

echo "✓ Azure OIDC and OpenTofu state backend ready."