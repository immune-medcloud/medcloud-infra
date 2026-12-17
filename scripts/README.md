# Bootstrap & Administration Scripts

One-time setup helpers for configuring cloud OIDC federation, encrypted OpenTofu remote state, GitHub Actions variables/secrets, and repository access.

1. Copy `bootstrap.env.example` to `bootstrap.env` (gitignored; do not commit real values) and fill in your environment parameters.
2. Run the scripts below in order from the repository root:

| Script                          | Purpose                                                                                                                                            |
|:--------------------------------|:---------------------------------------------------------------------------------------------------------------------------------------------------|
| `bootstrap-azure.sh`            | Configures Entra ID OIDC federated credentials, `azure-primary` environment gate, remote state Storage Account, and Azure GitHub vars/secrets.     |
| `bootstrap-aws.sh`              | Configures AWS IAM OIDC provider/role, versioned S3 state bucket, and AWS GitHub vars/secrets.                                                     |
| `bootstrap-cloudflare.sh`       | Resolves `CF_RECORD_ID` for `app.med-dr.cloud` and saves `CF_ZONE_ID`, `CF_RECORD_ID`, `CF_RECORD_NAME`, and `CF_API_TOKEN` for `dr-failover.yml`. |
| `grant-repo-access.sh`          | Creates the `developers` team and assigns Write access across organization repositories.                                                           |
| `bootstrap-state-passphrase.sh` | Generates (if missing) and stores the dedicated `STATE_PASSPHRASE` secret used for OpenTofu AES-GCM state encryption on Azure and AWS.             |

> **Secrets note:** Keep `CF_API_TOKEN` and database passwords out of committed files (including `.gitignore` and `bootstrap.env.example`). If added to `bootstrap.env` locally to skip prompts, keep that file gitignored and set `chmod 600 scripts/bootstrap.env`.