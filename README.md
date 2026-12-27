# MedCloud — Multi-Cloud Active-Passive Infrastructure

Infrastructure as Code (OpenTofu), passwordless OIDC CI/CD pipelines, cross-cloud PostgreSQL 16 logical replication, automated Disaster Recovery failover, and FinOps guardrails for the **MedCloud** clinical booking platform.

- **Primary (Active):** Microsoft Azure — `spaincentral` (Madrid)
- **Secondary (Warm Standby):** Amazon Web Services — `eu-south-2` (Aragón)
- **Global DNS & Edge TLS:** Cloudflare Free DNS (`app.med-dr.cloud`, `ADR-005`)
- **Application Repo:** [`immune-medcloud/medcloud-app`](https://github.com/immune-medcloud/medcloud-app)

---

## Architecture Overview

### Conceptual Architecture (High-Level Flow)

```text
                       +----------------------------------------+
                       |   Cloudflare Global DNS & Edge TLS     |
                       |   app.med-dr.cloud (proxied, A/CNAME)  |
                       |   Universal SSL + API Failover Cutover |
                       +-------------------+--------------------+
                                           |
                   Health Probe (/healthz) | X-Served-By header
                   +-----------------------+-----------------------+
                   | PRIMARY (ACTIVE)                              | SECONDARY (WARM STANDBY)
                   v                                               v
+--------------------------------------+       +---------------------------------------+
|        AZURE (spaincentral)          |       |          AWS (eu-south-2)             |
|                                      |       |                                       |
|  +--------------------------------+  |       |  +--------------------------------+   |
|  |   AKS Cluster (1 Node, 1.37)   |  |       |  |   EKS Cluster (1 Node, 1.37)   |   |
|  |   medcloud-api + medcloud-web  |  |       |  |   medcloud-api + medcloud-web  |   |
|  |   ACR (Basic, AcrPull RBAC)    |  |       |  |   ECR (IMMUTABLE SHA, multi)   |   |
|  +---------------+----------------+  |       |  +---------------+----------------+   |
|                  | Read/Write        |       |                  | Standby -> R/W     |
|                  v                   |       |                  v                    |
|  +--------------------------------+  |       |  +--------------------------------+   |
|  | Azure PostgreSQL 16 Flexible   |==+=======+=>|   Amazon RDS PostgreSQL 16     |   |
|  |   PUBLICATION: medcloud_pub    |  | Async |  |   SUBSCRIPTION: medcloud_sub   |   |
|  |  doctors,patients,appointments |  |  WAL  |  |   RPO < 1s | RTO < 90s         |   |
|  +--------------------------------+  | (TLS) +---------------------------------------+
+--------------------------------------+       +---------------------------------------+
```

### Detailed Deployment & FinOps Architecture (Exact Resources & SKUs)

> **Note for Architecture Diagrams & FinOps Modeling:** Only the components shown inside the boxes below are provisioned by OpenTofu or implicitly created by AKS/EKS and `medcloud-app`. Services intentionally excluded to optimize monthly burn are listed under **Excluded by Design**.

```text
                                +--------------------------------------------------+
                                |     Cloudflare Global DNS & Edge TLS (ADR-005)   |
                                |     app.med-dr.cloud (proxied: true, A <-> CNAME)|
                                |     Universal SSL (Free) | API Cutover (~1-5s)   |
                                +------------------------+-------------------------+
                                                         |
                         +-------------------------------+--------------------------------+
                         |  Primary (A -> Azure LB :80)  |  Standby (CNAME -> AWS NLB :80)|
                         v                                                                v
+--------------------------------------------------+            +--------------------------------------------------+
| AZURE PRIMARY (ACTIVE) — Region: spaincentral    |            | AWS SECONDARY (WARM STANDBY) — eu-south-2        |
| Resource Group: rg-medcloud-azure-primary        |            | Account: MedCloud | Target RTO < 90s             |
|                                                  |            |                                                  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | VNet: vnet-medcloud-primary (10.10.0.0/16) |  |            |  | VPC: vpc-medcloud-secondary (10.20.0.0/16) |  |
|  | Subnet: snet-aks (10.10.1.0/24)            |  |            |  | 2 Public Subnets (2 AZs) | 0 NAT Gateways  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |  | Azure Standard Load Balancer         |  |  |            |  |  | AWS Internet-Facing NLB              |  |  |
|  |  | Service/medcloud-web (LoadBalancer)  |  |  |            |  |  | Service/medcloud-web (LoadBalancer)  |  |  |
|  |  | Health probe: /livez (Static IPv4)   |  |  |            |  |  | Health probe: /livez (*.elb DNS)     |  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |                     |                      |  |            |  |                      |                     |  |
|  |                     v                      |  |            |  |                      v                     |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |  | AKS Cluster: aks-medcloud-primary    |  |  |            |  |  | EKS Cluster: eks-medcloud-secondary  |  |  |
|  |  | - Control Plane: Free Tier ($0/hr)   |  |  |            |  |  | - Control Plane: Standard ($0.10/hr) |  |  |
|  |  | - K8s: 1.37 | 1x Standard_B2s amd64  |  |  |            |  |  | - K8s: 1.37 | 1x t4g.small ARM64     |  |  |
|  |  | - OS Disk: Managed SSD (~128 GB)     |  |  |            |  |  | - Storage: 20 GB gp3 EBS Volume      |  |  |
|  |  | - Pods: medcloud-api & medcloud-web  |  |  |            |  |  | - Pods: medcloud-api & medcloud-web  |  |  |
|  |  |   (2 replicas, SEED_DATA=true)       |  |  |            |  |  |   (1 standby -> 2 on DR, SEED=false) |  |  |
|  |  | - Pulls: ACR Basic via AcrPull RBAC  |  |  |            |  |  | - Pulls: ECR (IMMUTABLE, multi-arch) |  |  |
|  |  | - Secrets: Native K8s Secret only    |  |  |            |  |  | - Secrets: Native K8s Secret only    |  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|                        |                         |            |                         |                        |
|                        v                         |            |                         v                        |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | Azure PostgreSQL 16 Flexible Server        |  |            |  | Amazon RDS for PostgreSQL 16               |  |
|  | - Host: psql-medcloud-<suffix>             |  |            |  | - Host: rds-medcloud-secondary             |  |
|  | - SKU: GP_Standard_D2ds_v5 (var.pg_sku_name|  |            |  | - SKU: db.t4g.micro Single-AZ (2vCPU/1GB)  |  |
|  | - Storage: 32 GB Managed Disk              |  |WAL TLS:5432|  | - Storage: 20 GB gp3 SSD                   |  |
|  | - Config: wal_level = logical              +==+============+=>| - Config: rds.logical_replication = 1      |  |
|  | - Role: PUBLICATION medcloud_pub (R/W)     |  |  RPO < 1s  |  | - Role: SUBSCRIPTION medcloud_sub          |  |
|  |   Tables: doctors, patients, appointments  |  |            |  |   (Standby -> R/W + seq sync on DR)        |  |
|  | - Access: Public + FW Rules (TLS :5432)    |  |            |  | - Access: Public + SG Rules (TLS :5432)    |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|                                                  |            |                                                  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | Container Registry & Out-of-Band State     |  |            |  | Container Registry & Out-of-Band State     |  |
|  | - ACR: acrmedcloud<suffix> (Basic, ADR-006)|  |            |  | - ECR: medcloud-api & medcloud-web (30 img)|  |
|  | - RG/SA: rg-medcloud-tfstate/stmedcloudtf* |  |            |  | - S3: medcloud-tfstate-* (AES-GCM state)   |  |
|  | - Identity: Entra ID OIDC (immutable IDs)  |  |            |  | - Identity: IAM OIDC Role (immutable IDs)  |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
+--------------------------------------------------+            +--------------------------------------------------+
```

> **Azure PostgreSQL SKU note:** `spaincentral` experienced capacity exhaustion (`RegionalAllocationFailed`) on burstable SKUs (`B_Standard_B1ms` / `B_Standard_B2s`), so `terraform/azure/variables.tf` defaults `var.pg_sku_name` to `GP_Standard_D2ds_v5` (overrideable via variable).

#### Excluded by Design (FinOps Discipline — `ADR-004`)
- **No Azure Key Vault / No AWS Secrets Manager:** Database credentials are stored in native **Kubernetes Secrets** (`medcloud-db-secret`) injected via OIDC CI/CD pipelines.
- **No External Identity Server (Keycloak):** Avoids running an extra stateful pod and database footprint inside a single-node cluster.
- **No Private Endpoints / No Private DNS Zones:** Cross-cloud PostgreSQL replication and pod connections use TLS (`sslmode=require`) over port `5432` restricted by firewall/security group rules.
- **No AWS NAT Gateway:** EKS standby nodes run in public subnets with security groups (`0` NAT Gateways verified continuously by `infra-status.yml`), avoiding ~$32/month in fixed idle charges.
- **No Route 53 / Azure Traffic Manager:** Cloudflare Free DNS (`ADR-005`) eliminates cloud-provider DNS coupling and provides $0/month edge TLS + instant proxied cutover.

### Design Pillars

- **EU Data Sovereignty (GDPR / LOPDGDD):** All clinical data remains pinned to Spanish cloud regions (`spaincentral` in Azure and `eu-south-2` in AWS — `ADR-002`).
- **Passwordless CI/CD & Encrypted State:** GitHub Actions authenticates to Azure Entra ID and AWS IAM using short-lived OIDC tokens scoped to immutable numeric org/repo IDs, and OpenTofu (`>= 1.13.0`) encrypts state and plan files client-side with AES-GCM before storing them remotely (`ADR-001`).
- **Blast-Radius Isolation:** Per-cloud container registries (`ADR-006`: ACR for AKS, ECR for EKS) and cloud-neutral Cloudflare DNS (`ADR-005`) ensure AWS standby recovery has zero runtime dependency on Azure.
- **Warm Standby Economics:** AWS runs a single-node ARM64 EKS cluster (`t4g.small`) and `db.t4g.micro` RDS instance receiving continuous WAL logical replication ($\text{RPO} < 1\text{s}$), scaling workloads from `1` → `2` replicas on failover ($\text{RTO} < 90\text{s}$). Between lab sessions (Cost Scenario C), stacks can be torn down with `destroy` and recreated reproducibly.

---

## Repository Structure

| Path                                    | Description                                                                                                                                                                                                                                   |
|:----------------------------------------|:----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `.github/workflows/azure-infra.yml`     | Manual `workflow_dispatch` pipeline for Azure (`spaincentral`): un-gated `plan` (with `plan -destroy` preview, GFM badge summary, 48h encrypted `tfplan` artifact), plus environment-gated (`azure-primary`) `apply` and `destroy`.           |
| `.github/workflows/aws-infra.yml`       | Manual `workflow_dispatch` pipeline for AWS (`eu-south-2`): un-gated `plan` (same summary/artifact hardening) and environment-gated (`aws-standby`) `apply` and `destroy`.                                                                    |
| `.github/workflows/db-replication.yml`  | Decoupled PostgreSQL 16 logical replication pipeline (`configure`, `verify`, `reset-legacy`): auto-discovers live Azure PG & AWS RDS endpoints, grants `REPLICATION` on Azure, wires `medcloud_pub` → `medcloud_sub` for the 3 app tables.   |
| `.github/workflows/dr-failover.yml`     | Automated DR cutover (`workflow_dispatch`: `failover`, `sync-primary`, `failback`, `dry_run`; plus `repository_dispatch: azure-health-alert`): fences Azure, promotes AWS RDS + syncs 3 sequences, scales EKS, flips Cloudflare `A`↔`CNAME`, reports RTO. |
| `.github/workflows/infra-status.yml`    | Read-only multi-cloud status & FinOps dashboard (`workflow_dispatch`): reports Cloudflare DNS + `/healthz`, AKS/EKS nodes/deployments/LBs, ACR/ECR, PG/RDS replication lag & 3-table row counts, and asserts `0` active AWS NAT Gateways.    |
| `scripts/bootstrap.env.example`         | Parameter template for local OIDC, environment approval gates (`GH_ENV_REVIEWERS`, `GH_ENV_ALLOW_SELF_APPROVAL`), Cloudflare DNS, and remote state initialization.                                                                            |
| `scripts/bootstrap-state-passphrase.sh` | Generates (if missing) and stores `STATE_PASSPHRASE` for OpenTofu AES-GCM state encryption (run first; never rotate while remote state exists).                                                                                               |
| `scripts/bootstrap-azure.sh`            | Drift-aware, idempotent Entra ID OIDC federation, constrained `AcrPull`-only ABAC RBAC, `azure-primary` approval gate, Storage Account backend, and GitHub vars/secrets sync (with `DB_PASSWORD` overwrite guard).                            |
| `scripts/bootstrap-aws.sh`              | Drift-aware, idempotent opt-in `eu-south-2` activation, IAM OIDC provider/role, `aws-standby` approval gate, versioned/private S3 state bucket, and GitHub vars/secrets sync.                                                                 |
| `scripts/bootstrap-cloudflare.sh`       | Resolves `CF_RECORD_ID` for `app.med-dr.cloud` (optional `CF_RECORD_TYPE`) and idempotently syncs `CF_ZONE_ID`, `CF_RECORD_ID`, `CF_RECORD_NAME`, and `CF_API_TOKEN` (overwrite-guarded).                                                     |
| `scripts/grant-repo-access.sh`          | Creates the `developers` GitHub team and grants Write (`push`) access across organization repositories.                                                                                                                                       |
| `terraform/azure/`                      | OpenTofu stack (`>= 1.13.0`, AES-GCM encrypted state) for Azure RG, VNet, AKS (`1.37`), ACR (`Basic`, `AcrPull`), and PostgreSQL 16 Flexible Server (`wal_level = logical`).                                                                  |
| `terraform/aws/`                        | OpenTofu stack (`>= 1.13.0`, AES-GCM encrypted state) for AWS VPC (0 NAT Gateways), EKS (`1.37`, `t4g.small` ARM64), ECR (`medcloud-api`/`medcloud-web`, lifecycle `30`), and RDS PostgreSQL 16 (`rds.logical_replication = 1`).                |
| `docs/`                                 | Architecture Decision Records ([`docs/adr/`](./docs/adr/README.md): `ADR-001`–`ADR-006`) and DR Operational Runbook ([`docs/runbooks/dr-failover-runbook.md`](./docs/runbooks/dr-failover-runbook.md)).                                      |

---

## Quickstart & End-to-End Operations

### 1. Bootstrap Cloud OIDC, Cloudflare DNS & Encrypted Remote State (One-Time Setup)

Authenticate locally with short-lived CLI sessions:
- **GitHub CLI (`gh`):** `gh auth login`
- **Azure CLI (`az`):** `az login`
- **AWS CLI v2 (`aws`):** `aws login`, `aws sso login --profile <profile>`, or `aws configure`

Copy `scripts/bootstrap.env.example` to `scripts/bootstrap.env` (gitignored, `chmod 600`), populate your parameters (including optional `GH_ENV_REVIEWERS`, `GH_ENV_ALLOW_SELF_APPROVAL`, and Cloudflare `CF_ZONE_ID` / `CF_API_TOKEN`), and run in order:

```bash
cp scripts/bootstrap.env.example scripts/bootstrap.env
chmod 600 scripts/bootstrap.env

./scripts/bootstrap-state-passphrase.sh   # 1. Dedicated AES-GCM state encryption passphrase (run first)
./scripts/bootstrap-azure.sh              # 2. Azure OIDC, AcrPull ABAC RBAC, azure-primary gate, tfstate SA
./scripts/bootstrap-aws.sh                # 3. AWS eu-south-2 opt-in, IAM OIDC, aws-standby gate, S3 tfstate
./scripts/bootstrap-cloudflare.sh         # 4. Cloudflare DNS record ID lookup + GitHub vars/secret
```

All bootstrap scripts are drift-aware and idempotent (exiting `0` with no prompt when configuration already matches). Existing `DB_PASSWORD` and `CF_API_TOKEN` secrets are preserved by default; rotate explicitly with `FORCE_SYNC_DB_PASSWORD=true` or `FORCE_SYNC_CF_TOKEN=true`.

### 2. Provision, Inspect & Destroy Cloud Stacks

To prevent unintended cloud spend, infrastructure workflows run **only via manual `workflow_dispatch`**:

- **`plan` (No Approval Required):** Runs `tofu fmt -check`, `tofu validate`, generates an encrypted plan (or `-destroy` plan), prints a color-coded GFM Job Summary, and uploads the encrypted `tfplan` artifact (48h retention).
- **`apply` / `destroy` (Environment Approval Required):** Pauses at `azure-primary` or `aws-standby` until an authorized reviewer approves in the **Actions** tab.

```bash
# Preview changes without modifying resources (no approval pause)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=plan
gh workflow run "AWS Secondary Infrastructure (OpenTofu)" --ref main -f action=plan

# Provision Azure Primary & AWS Secondary (requires environment approval in UI)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=apply
gh workflow run "AWS Secondary Infrastructure (OpenTofu)" --ref main -f action=apply

# Tear down between lab sessions (Cost Scenario C — preserves encrypted tfstate)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=destroy
gh workflow run "AWS Secondary Infrastructure (OpenTofu)" --ref main -f action=destroy
```

> **AWS EKS local `kubectl` access note:** `bootstrap_cluster_creator_admin_permissions = false` lets OpenTofu explicitly own the `aws_eks_access_entry` for the GitHub Actions OIDC role. By default, GitHub Actions workflows have cluster-admin access; account owners can grant local `kubectl` access to an IAM user/role anytime via `aws eks create-access-entry` + `associate-access-policy`.

### 3. Deploy `medcloud-app` & Wire Cross-Cloud PostgreSQL Logical Replication

Because PostgreSQL logical replication does **not** replicate DDL and `medcloud-app` owns the clinical schema (`doctors`, `patients`, `appointments`), follow this exact sequence on a fresh environment:

1. **Provision both clouds** (`azure-infra.yml` + `aws-infra.yml` with `action=apply`).
2. **Deploy `medcloud-app`** from `immune-medcloud/medcloud-app`:
   - Run `Deploy AKS (primario)` (`deploy-aks.yml`) — auto-discovers ACR & Azure PG, deploys `medcloud-api` + `medcloud-web` (`SEED_DATA=true`), creates the 3 tables, and provisions the Azure Standard Load Balancer.
   - Run `Deploy EKS (DRP)` (`deploy-eks.yml`) — auto-discovers EKS, ECR & AWS RDS, deploys multi-arch images (`SEED_DATA=false`), creates the 3 empty tables, and provisions the AWS NLB.
3. **Wire & verify replication** via **Actions → PostgreSQL Logical Replication (Azure -> AWS)** (`db-replication.yml`):
   - Run `action=configure`: auto-discovers both DB endpoints, opens a temporary Azure firewall rule (cleaned up via `if: always()`), idempotently grants `REPLICATION` on Azure `pgadmin`, creates `medcloud_pub` (Azure) and `medcloud_sub` (AWS RDS) for `doctors`, `patients`, and `appointments`.
   - Run `action=verify`: confirms `wal_level = logical` on both sides, `rolreplication = t`, active apply worker PID/LSN, and matching row counts across all 3 tables.
4. **Point Cloudflare DNS to Azure Primary** (zero manual DNS edits):
   - Run **Actions → DR Failover: Fence Azure & Promote AWS** (`dr-failover.yml`) with `action=sync-primary` — auto-discovers the live AKS LoadBalancer IP and updates `app.med-dr.cloud` (`A`, `proxied: true`) in Cloudflare.
   - *(Ensure Cloudflare SSL/TLS encryption mode is set to **Flexible** while `Service/medcloud-web` serves HTTP `:80`, or **Full (strict)** if an Origin CA TLS listener is enabled.)*

### 4. Execute Disaster Recovery Failover & Check Multi-Cloud Status

- **Live Health & FinOps Dashboard:** Run **Actions → Multi-Cloud Infrastructure Status (Read-Only)** (`infra-status.yml`) at any time to inspect Cloudflare DNS, `/healthz`, AKS/EKS nodes & pods, ACR/ECR, PostgreSQL replication lag & 3-table row counts, and verify `0` active AWS NAT Gateways.
- **Disaster Recovery Failover (`RTO < 90s`):** Run **Actions → DR Failover: Fence Azure & Promote AWS** (`dr-failover.yml`) with `action=failover` (or trigger via `repository_dispatch` event `azure-health-alert`). Use `dry_run=true` to test connectivity without mutations, and `action=failback` to restore Azure primary (see [`docs/runbooks/dr-failover-runbook.md`](./docs/runbooks/dr-failover-runbook.md)).
