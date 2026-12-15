# ADR-001: OpenTofu with Client-Side AES-GCM State Encryption & Passwordless OIDC

- **Status:** Accepted
- **Date:** 2026-12-15
- **Authors:** MedCloud Platform Team

## Context
The MedCloud infrastructure spans two independent cloud providers (Microsoft Azure and Amazon Web Services) and requires declarative, reproducible Infrastructure as Code (IaC). Standard IaC workflows introduce two recurring risks:
1. Storing long-lived cloud credentials (`ARM_CLIENT_SECRET`, `AWS_SECRET_ACCESS_KEY`) in CI/CD secret stores increases credential-leak exposure.
2. Remote state files (`.tfstate`) and saved execution plans (`.tfplan`) contain sensitive infrastructure metadata and initial database configuration values in plaintext by default.

## Decision
1. **OpenTofu (`>= 1.13.0`) as Standard IaC Engine:** Adopted MPL-2.0 licensed OpenTofu across both `terraform/azure/` and `terraform/aws/`, using native S3 lockfiles (`use_lockfile = true`) on AWS without requiring an extra DynamoDB lock table.
2. **Client-Side State & Plan Encryption:** Enabled OpenTofu-native **AES-GCM encryption** derived via `PBKDF2` (`enforced = true` on both `state` and `plan` blocks) so state artifacts are encrypted in runner memory before upload to Azure Blob Storage (`stmedcloudtf*`) and Amazon S3 (`medcloud-tfstate-*`).
3. **Passwordless OIDC with Immutable GitHub IDs:** Configured GitHub Actions to exchange short-lived OpenID Connect (OIDC) JWTs with Azure Entra ID and AWS IAM, pinning federated subject claims to GitHub's immutable numeric organization and repository IDs (`repo:immune-medcloud@<org_id>/<repo>@<repo_id>:...`).
4. **Environment Approval Gates & SHA-Pinned Actions:** Restricted provisioning workflows to manual `workflow_dispatch` with GitHub Environment approval gates (`azure-primary`, `aws-standby`) on `apply`/`destroy`, and pinned third-party GitHub Actions to 40-character commit SHAs.

## Alternatives Considered
- **HashiCorp Terraform (BSL 1.1):** Lacks native client-side state encryption; requires relying solely on cloud-side SSE-KMS encryption and external locking tables on AWS.
- **Static Service Principal Secrets / IAM Access Keys:** Rejected due to secret-rotation overhead and higher blast radius if compromised.

## Consequences
- **Positive:** No static cloud credentials stored in GitHub, defense-in-depth encryption at rest even if storage bucket permissions are misconfigured, and protection against repository rename/recreation attacks.
- **Trade-off:** CI/CD pipelines must supply a consistent `TF_VAR_state_passphrase` ($\ge 16$ characters); losing the passphrase renders existing remote state files unreadable.