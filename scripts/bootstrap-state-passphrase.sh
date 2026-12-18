#!/usr/bin/env bash
set -euo pipefail

# Ensures the dedicated STATE_PASSPHRASE GitHub Actions secret exists for
# OpenTofu client-side AES-GCM state/plan encryption across Azure and AWS.
# Safe to re-run: skips generation if the secret already exists in GitHub.
#
# Usage: ./scripts/bootstrap-state-passphrase.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/bootstrap.env"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

TARGET_REPO="${TARGET_REPO:-immune-medcloud/medcloud-infra}"
SECRET_NAME="STATE_PASSPHRASE"

command -v gh >/dev/null
command -v openssl >/dev/null

# Capture list first so set -e aborts cleanly on gh auth/network errors
EXISTING_SECRETS="$(gh secret list --repo "${TARGET_REPO}" --json name --jq '.[].name')"

if grep -qx "${SECRET_NAME}" <<< "${EXISTING_SECRETS}"; then
  echo "OK: Secret '${SECRET_NAME}' already exists in ${TARGET_REPO}."
  if [[ -n "${STATE_PASSPHRASE:-}" && "${#STATE_PASSPHRASE}" -lt 16 ]]; then
    echo "ERROR: Local STATE_PASSPHRASE in bootstrap.env is shorter than 16 characters." >&2
    exit 1
  fi
  echo "Skipping generation to avoid overwriting an active encryption key."
  exit 0
fi

GENERATED=false
if [[ -z "${STATE_PASSPHRASE:-}" ]]; then
  STATE_PASSPHRASE="$(openssl rand -base64 32 | tr -d '\n')"
  GENERATED=true
fi

if [[ "${#STATE_PASSPHRASE}" -lt 16 ]]; then
  echo "ERROR: STATE_PASSPHRASE must be at least 16 characters for OpenTofu pbkdf2." >&2
  exit 1
fi

# Pass raw bytes via stdin (keeps it out of argv and avoids trailing newline)
printf '%s' "${STATE_PASSPHRASE}" | gh secret set "${SECRET_NAME}" --repo "${TARGET_REPO}"
echo "Secret '${SECRET_NAME}' created in ${TARGET_REPO}."

if [[ "${GENERATED}" == "true" ]]; then
  if [[ -f "${ENV_FILE}" ]] && git -C "${SCRIPT_DIR}/.." check-ignore -q "scripts/bootstrap.env"; then
    TMP_ENV="$(mktemp "${ENV_FILE}.XXXXXX")"
    trap 'rm -f "${TMP_ENV}"' EXIT
    # Use ENVIRON so base64 characters (+, /, =) pass through without escaping issues
    STATE_PASSPHRASE="${STATE_PASSPHRASE}" awk '
      /^(export[[:space:]]+)?STATE_PASSPHRASE=[[:space:]]*(""|'\'''\'')?[[:space:]]*$/ {
        print "STATE_PASSPHRASE=\"" ENVIRON["STATE_PASSPHRASE"] "\""
        replaced=1
        next
      }
      { print }
      END {
        if (!replaced) {
          print ""
          print "STATE_PASSPHRASE=\"" ENVIRON["STATE_PASSPHRASE"] "\""
        }
      }
    ' "${ENV_FILE}" > "${TMP_ENV}"
    chmod 600 "${TMP_ENV}"
    mv "${TMP_ENV}" "${ENV_FILE}"
    echo "Saved generated value to gitignored scripts/bootstrap.env (chmod 600)."
    echo "Back it up to your password manager now (losing it locks out encrypted state)."
  else
    echo "WARNING: scripts/bootstrap.env is missing or not gitignored; not written to disk." >&2
    echo "Save this value in your password manager immediately before closing this terminal:" >&2
    printf '%s\n' "${STATE_PASSPHRASE}"
  fi
fi