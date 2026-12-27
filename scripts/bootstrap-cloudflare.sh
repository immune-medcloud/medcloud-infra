#!/usr/bin/env bash

# Looks up the Cloudflare DNS record ID for CF_RECORD_NAME (default: app.med-dr.cloud)
# and syncs CF_ZONE_ID, CF_RECORD_ID, CF_RECORD_NAME (variables) plus CF_API_TOKEN
# (secret) to GitHub Actions so dr-failover.yml can switch DNS during DR failover.
#
# Optional: CF_RECORD_TYPE (e.g., A or CNAME) if multiple record types share the name.
# Required: CF_ZONE_ID, CF_API_TOKEN (read from scripts/bootstrap.env or prompted).
# Requires: curl, jq, gh (authenticated to target org/repo).
# Usage:
#   ./scripts/bootstrap-cloudflare.sh
#   FORCE_SYNC_CF_TOKEN=true ./scripts/bootstrap-cloudflare.sh   # rotate CF_API_TOKEN

set -euo pipefail

# Load local config if present (gitignored)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/bootstrap.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/bootstrap.env"
  set +a
fi

if [[ -z "${TARGET_REPO:-}" ]]; then
  if [[ -n "${GH_ORG:-}" && -n "${INFRA_REPO:-}" ]]; then
    TARGET_REPO="${GH_ORG}/${INFRA_REPO}"
  else
    TARGET_REPO="immune-medcloud/medcloud-infra"
  fi
fi

CF_RECORD_NAME="${CF_RECORD_NAME:-app.med-dr.cloud}"
CF_RECORD_TYPE="${CF_RECORD_TYPE:-}"
FORCE_SYNC_CF_TOKEN="${FORCE_SYNC_CF_TOKEN:-false}"

: "${CF_ZONE_ID:?Set CF_ZONE_ID in scripts/bootstrap.env or export it first}"

for cmd in curl jq gh; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: Required CLI '${cmd}' is not installed." >&2
    exit 1
  fi
done

if ! gh auth status &>/dev/null; then
  echo "ERROR: GitHub CLI is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

if [[ -z "${CF_API_TOKEN:-}" ]]; then
  read -rsp "Cloudflare API Token (input hidden): " CF_API_TOKEN
  echo
fi

if [[ -z "${CF_API_TOKEN}" ]]; then
  echo "ERROR: CF_API_TOKEN cannot be empty." >&2
  exit 1
fi

# Query Cloudflare once; pass bearer header via stdin config to keep it out of ps.
# Omit -f so HTTP 4xx/5xx JSON error payloads flow through to jq for diagnostics.
CURL_ARGS=(-sS -G -K - --data-urlencode "name=${CF_RECORD_NAME}")
if [[ -n "${CF_RECORD_TYPE}" ]]; then
  CURL_ARGS+=(--data-urlencode "type=${CF_RECORD_TYPE}")
fi

RESPONSE=$(printf 'header = "Authorization: Bearer %s"\n' "${CF_API_TOKEN}" | \
  curl "${CURL_ARGS[@]}" \
    "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records")

SUCCESS=$(jq -r '.success // false' <<< "${RESPONSE}" 2>/dev/null || echo "false")
if [[ "${SUCCESS}" != "true" ]]; then
  echo "ERROR: Cloudflare API query failed for '${CF_RECORD_NAME}'." >&2
  jq '{success, errors, messages}' <<< "${RESPONSE}" >&2 || printf '%s\n' "${RESPONSE}" >&2
  exit 1
fi

RESULT_COUNT=$(jq '.result | length' <<< "${RESPONSE}")
if [[ "${RESULT_COUNT}" -eq 0 ]]; then
  echo "ERROR: No DNS record found for '${CF_RECORD_NAME}'${CF_RECORD_TYPE:+ (type=${CF_RECORD_TYPE})}." >&2
  exit 1
elif [[ "${RESULT_COUNT}" -gt 1 ]]; then
  echo "ERROR: Multiple DNS records (${RESULT_COUNT}) matched '${CF_RECORD_NAME}'. Set CF_RECORD_TYPE (e.g., A or CNAME) in scripts/bootstrap.env." >&2
  jq '[.result[] | {id, type, name, content}]' <<< "${RESPONSE}" >&2
  exit 1
fi

CF_RECORD_ID=$(jq -r '.result[0].id // empty' <<< "${RESPONSE}")
CF_MATCHED_TYPE=$(jq -r '.result[0].type // empty' <<< "${RESPONSE}")

if [[ -z "${CF_RECORD_ID}" ]]; then
  echo "ERROR: Could not extract DNS record ID for '${CF_RECORD_NAME}'." >&2
  exit 1
fi

echo "Found record: ${CF_RECORD_NAME} (type=${CF_MATCHED_TYPE}, id=${CF_RECORD_ID})"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  GREEN=$'\033[0;32m'
  RESET=$'\033[0m'
else
  GREEN=''
  RESET=''
fi

CHANGES=0

sync_gh_var() {
  local var_name="$1"
  local expected_val="$2"
  local current_val
  if current_val=$(gh variable get "${var_name}" --repo "${TARGET_REPO}" 2>/dev/null) && [[ "${current_val}" == "${expected_val}" ]]; then
    echo "  ${GREEN}✓${RESET} [EXISTS] Variable '${var_name}' in ${TARGET_REPO} (matches)"
  else
    echo "  → Setting variable '${var_name}' in ${TARGET_REPO}..."
    gh variable set "${var_name}" --body "${expected_val}" --repo "${TARGET_REPO}"
    CHANGES=$((CHANGES + 1))
  fi
}

sync_gh_var "CF_ZONE_ID" "${CF_ZONE_ID}"
sync_gh_var "CF_RECORD_ID" "${CF_RECORD_ID}"
sync_gh_var "CF_RECORD_NAME" "${CF_RECORD_NAME}"

REPO_SECRETS=$(gh secret list --repo "${TARGET_REPO}" --json name --jq '.[].name')
if grep -qx "CF_API_TOKEN" <<< "${REPO_SECRETS}" && [[ "${FORCE_SYNC_CF_TOKEN}" != "true" ]]; then
  echo "  ${GREEN}✓${RESET} [EXISTS] Secret 'CF_API_TOKEN' in ${TARGET_REPO} (kept; FORCE_SYNC_CF_TOKEN=true to rotate)"
else
  # Read secret from stdin with printf '%s' (avoids CLI exposure and trailing newline)
  echo "  → Writing secret 'CF_API_TOKEN' to ${TARGET_REPO}..."
  printf '%s' "${CF_API_TOKEN}" | gh secret set CF_API_TOKEN --repo "${TARGET_REPO}"
  CHANGES=$((CHANGES + 1))
fi

if [[ "${CHANGES}" -eq 0 ]]; then
  echo "${GREEN}✓${RESET} Configuration matches the desired state — nothing to apply."
else
  echo "${GREEN}✓${RESET} Cloudflare bootstrap complete for ${TARGET_REPO}."
fi
