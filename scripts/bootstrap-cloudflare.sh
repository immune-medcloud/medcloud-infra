#!/usr/bin/env bash

# Looks up the Cloudflare DNS record ID for CF_RECORD_NAME (default: app.med-dr.cloud)
# and writes CF_ZONE_ID, CF_RECORD_ID, CF_RECORD_NAME (variables) plus CF_API_TOKEN
# (secret) to GitHub Actions so dr-failover.yml can switch DNS during DR failover.
#
# Required: CF_ZONE_ID, CF_API_TOKEN (read from scripts/bootstrap.env or prompted).
# Requires: curl, jq, gh (authenticated to target org/repo).
# Usage:    ./scripts/bootstrap-cloudflare.sh

set -euo pipefail

# Load local config if present (gitignored)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/bootstrap.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/bootstrap.env"
  set +a
fi

TARGET_REPO="${TARGET_REPO:-immune-medcloud/medcloud-infra}"
CF_RECORD_NAME="${CF_RECORD_NAME:-app.med-dr.cloud}"

: "${CF_ZONE_ID:?Set CF_ZONE_ID in scripts/bootstrap.env or export it first}"

if [[ -z "${CF_API_TOKEN:-}" ]]; then
  read -rsp "Cloudflare API Token (input hidden): " CF_API_TOKEN
  echo
fi

if [[ -z "${CF_API_TOKEN}" ]]; then
  echo "ERROR: CF_API_TOKEN cannot be empty." >&2
  exit 1
fi

command -v curl >/dev/null
command -v jq >/dev/null
command -v gh >/dev/null

# Query Cloudflare once; pass bearer header via stdin config to keep it out of ps
RESPONSE=$(printf 'header = "Authorization: Bearer %s"\n' "${CF_API_TOKEN}" | \
  curl -fsS -K - \
    "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records?name=${CF_RECORD_NAME}")

SUCCESS=$(jq -r '.success' <<< "${RESPONSE}")
CF_RECORD_ID=$(jq -r '.result[0].id // empty' <<< "${RESPONSE}")

if [[ "${SUCCESS}" != "true" || -z "${CF_RECORD_ID}" ]]; then
  echo "ERROR: Could not resolve DNS record ID for '${CF_RECORD_NAME}'." >&2
  jq '{success, errors, result_count: (.result | length)}' <<< "${RESPONSE}" >&2
  exit 1
fi

echo "Found record: ${CF_RECORD_NAME} (id=${CF_RECORD_ID})"

gh variable set CF_ZONE_ID --body "${CF_ZONE_ID}" --repo "${TARGET_REPO}"
gh variable set CF_RECORD_ID --body "${CF_RECORD_ID}" --repo "${TARGET_REPO}"
gh variable set CF_RECORD_NAME --body "${CF_RECORD_NAME}" --repo "${TARGET_REPO}"

# Read secret from stdin with printf '%s' (avoids CLI exposure and trailing newline)
printf '%s' "${CF_API_TOKEN}" | gh secret set CF_API_TOKEN --repo "${TARGET_REPO}"

echo "Cloudflare variables and CF_API_TOKEN updated in ${TARGET_REPO}."