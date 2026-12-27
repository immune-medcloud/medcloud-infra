# Bootstrap & Administration Scripts

One-time setup helpers for configuring cloud OIDC federation, encrypted OpenTofu remote state, GitHub Actions variables/secrets, and repository access.

1. Copy `bootstrap.env.example` to `bootstrap.env` (gitignored; do not commit real values) and fill in your environment parameters.
2. Run the scripts below in order from the repository root:

| Script                          | Purpose                                                                                                                                            |
|:--------------------------------|:---------------------------------------------------------------------------------------------------------------------------------------------------|
| `bootstrap-state-passphrase.sh` | Generates (if missing) and stores the dedicated `STATE_PASSPHRASE` secret used for OpenTofu AES-GCM state encryption on Azure and AWS.             |
| `bootstrap-azure.sh`            | Configures Entra ID OIDC federated credentials, constrained `AcrPull` RBAC, `azure-primary` environment gate, remote state Storage Account, and Azure GitHub vars/secrets. |
| `bootstrap-aws.sh`              | Configures AWS IAM OIDC provider/role, `aws-standby` environment gate, optional opt-in region activation, versioned S3 state bucket, and AWS GitHub vars/secrets. |
| `bootstrap-cloudflare.sh`       | Resolves `CF_RECORD_ID` for `app.med-dr.cloud` (optional `CF_RECORD_TYPE`) and syncs `CF_ZONE_ID`, `CF_RECORD_ID`, `CF_RECORD_NAME`, and `CF_API_TOKEN` for `dr-failover.yml`. |
| `grant-repo-access.sh`          | Creates the `developers` team and assigns Write access across organization repositories.                                                           |
| `grant-cluster-access.sh`       | Idempotently grants teammates local `kubectl` access: Azure `AKS Cluster User Role` (subscription scope, survives rebuilds) and AWS EKS Access Entries (`AmazonEKSEditPolicy` on `medcloud` by default; re-run after EKS rebuilds). |

> **Idempotency & Secret Rotation:** All bootstrap scripts check remote state before writing and exit cleanly when configuration already matches the desired state. Existing `DB_PASSWORD` and `CF_API_TOKEN` secrets are preserved by default; opt in to rotation explicitly with `FORCE_SYNC_DB_PASSWORD=true` (Azure/AWS) or `FORCE_SYNC_CF_TOKEN=true` (Cloudflare).

> **Approval Gates:** Both `azure-primary` and `aws-standby` include the signed-in GitHub user plus any comma-separated usernames listed in `GH_ENV_REVIEWERS` (up to 6 total). Set `GH_ENV_ALLOW_SELF_APPROVAL="false"` in `bootstrap.env` to disallow self-approval (defaults to `"true"`).

> **Secrets note:** Keep `CF_API_TOKEN` and database passwords out of committed files (including `.gitignore` and `bootstrap.env.example`). If added to `bootstrap.env` locally to skip prompts, keep that file gitignored and set `chmod 600 scripts/bootstrap.env`.
