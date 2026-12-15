# ADR-001: OpenTofu with Client-Side AES-GCM State Encryption & Passwordless OIDC

- **Status:** Accepted
- **Date:** 2026-12-15
- **Authors:** MedCloud Platform Team

## Context
The MedCloud infrastructure spans two independent cloud providers (Microsoft Azure and Amazon Web Services) and requires declarative, reproducible Infrastructure as Code (IaC). Standard IaC workflows introduce three recurring risks:
1. Storing long-lived cloud credentials (`ARM_CLIENT_SECRET`, `AWS_SECRET_ACCESS_KEY`) in CI/CD secret stores increases credential-leak exposure.
2. Remote state files (`.tfstate`) and saved execution plans (`.tfplan`) contain sensitive infrastructure metadata and initial database configuration values in plaintext by default unless encrypted client-side.
3. Relying on commercially licensed tooling or vendor-hosted SaaS state backends (such as HCP Terraform) introduces licensing constraints and external control-plane outage dependencies.

## Decision
1. **OpenTofu (`>= 1.13.0`) as Standard IaC Engine:** Adopted open-source, MPL-2.0 licensed OpenTofu across both `terraform/azure/` and `terraform/aws/`, using native S3 lockfiles (`use_lockfile = true`) on AWS so state locking requires zero auxiliary database resources.
2. **Client-Side State & Plan Encryption:** Enabled OpenTofu-native **AES-GCM encryption** derived via `PBKDF2` (`enforced = true` on both `state` and `plan` blocks) so state artifacts are encrypted in runner memory before upload to Azure Blob Storage (`stmedcloudtf*`) and Amazon S3 (`medcloud-tfstate-*`).
3. **Passwordless OIDC with Immutable GitHub IDs:** Configured GitHub Actions to exchange short-lived OpenID Connect (OIDC) JWTs with Azure Entra ID and AWS IAM, pinning federated subject claims to GitHub's immutable numeric organization and repository IDs (`repo:immune-medcloud@<org_id>/<repo>@<repo_id>:...`).
4. **Environment Approval Gates & SHA-Pinned Actions:** Restricted provisioning workflows to manual `workflow_dispatch` with GitHub Environment approval gates (`azure-primary`, `aws-standby`) on `apply`/`destroy`, and pinned third-party GitHub Actions to 40-character commit SHAs.

## Alternatives Considered
- **HashiCorp Terraform (BSL 1.1) / HCP Terraform:** While recent Terraform releases support native S3 lockfiles (`use_lockfile = true`), Terraform still lacks native client-side state and plan encryption (relying on server-side storage encryption such as SSE-KMS) and operates under the BSL 1.1 license under IBM/HashiCorp stewardship.
- **Static Service Principal Secrets / IAM Access Keys:** Rejected due to secret-rotation overhead and higher blast radius if compromised.

## Consequences
- **Positive:** No static cloud credentials stored in GitHub, client-side encryption at rest even if cloud storage bucket policies are misconfigured, zero dependency on external SaaS state platforms, and protection against repository rename/recreation attacks.
- **Trade-off:** CI/CD pipelines must supply a consistent `TF_VAR_state_passphrase` ($\ge 16$ characters); losing the passphrase renders existing remote state files unreadable.

## Additional Details

- **Native S3 State Locking (`use_lockfile = true`):** AWS S3 added native conditional writes (`If-None-Match` HTTP header support on `PutObject`) in August 2024, allowing both OpenTofu (`>= 1.10`) and Terraform (`>= 1.10`) to acquire atomic `.tflock` object leases directly in S3 without provisioning an auxiliary DynamoDB table. Consequently, state locking is no longer a differentiator between the two tools; our selection of OpenTofu rests on client-side AES-GCM encryption, open-source licensing, and avoiding external SaaS control-plane dependencies.

- **Why BSL 1.1 Is Unsuitable for Many Organizations:**
  - **Source-Available vs. Open Source:** BSL 1.1 is not an OSI-approved open-source license, triggering compliance blockers in organizations that mandate OSI-certified tooling.
  - **Four-Year Open-Source Delay:** Each release only converts to the open-source MPL 2.0 license **four years** after publication, keeping newer features restricted on a rolling basis.
  - **Competitive Use Ambiguity:** Its Additional Use Grant prohibits hosted or embedded offerings that compete with vendor-paid services, introducing legal review overhead for platform engineering teams and service providers.