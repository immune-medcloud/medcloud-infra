## Architecture Overview

### Conceptual Architecture (High-Level Flow)

```text
                       +---------------------------------------+
                       |      Global DNS / Health Routing      |
                       |   (Route 53 Failover / Cloudflare)    |
                       +-------------------+-------------------+
                                           |
                    Health Probe (/healthz)| 10s Interval
                   +-----------------------+-----------------------+
                   | PRIMARY (ACTIVE)                              | SECONDARY (WARM STANDBY)
                   v                                               v
+--------------------------------------+       +---------------------------------------+
|        AZURE (spaincentral)          |       |          AWS (eu-south-2)             |
|                                      |       |                                       |
|  +--------------------------------+  |       |  +--------------------------------+   |
|  |      AKS Cluster (1 Node)      |  |       |  |      EKS Cluster (1 Node)      |   |
|  |   MedCloud FastAPI + Web UI    |  |       |  |   MedCloud FastAPI + Web UI    |   |
|  +---------------+----------------+  |       |  +---------------+----------------+   |
|                  | Read/Write        |       |                  | Read (Write on DR) |
|                  v                   |       |                  v                    |
|  +--------------------------------+  |       |  +--------------------------------+   |
|  | Azure PostgreSQL Flexible Srv  |==+=======+=>|   Amazon RDS for PostgreSQL    |   |
|  |    PUBLICATION: medcloud_pub   |  | Async |  |    SUBSCRIPTION: medcloud_sub  |   |
|  +--------------------------------+  |  WAL  |  +--------------------------------+   |
+--------------------------------------+ (TLS) +---------------------------------------+
```

### Detailed Deployment & FinOps Architecture (Exact Resources & SKUs)

> **Note for Draw.io & FinOps Modeling:** Only the components shown inside the boxes below are provisioned by OpenTofu or implicitly created by AKS/EKS. Services intentionally excluded to optimize monthly burn are listed under **Excluded by Design** below.

```text
                                +--------------------------------------------------+
                                |           Global DNS / Health Routing            |
                                |     Route 53 Failover Record / Cloudflare DNS    |
                                |      Active Health Probe: GET /healthz (10s)     |
                                +------------------------+-------------------------+
                                                         |
                         +-------------------------------+--------------------------------+
                         |    Primary (Active: :443)     |  Secondary (Standby: :443)     |
                         v                                                                v
+--------------------------------------------------+            +--------------------------------------------------+
| AZURE PRIMARY (ACTIVE) — Region: spaincentral    |            | AWS SECONDARY (WARM STANDBY) — eu-south-2        |
| Resource Group: rg-medcloud-azure-primary        |            | Account: MedCloud (+medcloud) | RTO < 90s        |
|                                                  |            |                                                  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | VNet: vnet-medcloud-primary (10.10.0.0/16) |  |            |  | VPC: vpc-medcloud-secondary (10.20.0.0/16) |  |
|  | Subnet: snet-aks (10.10.1.0/24)            |  |            |  | 2 Public Subnets (2 AZs) | No NAT Gateway  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |  | Azure Standard Load Balancer         |  |  |            |  |  | AWS Network / App Load Balancer      |  |  |
|  |  | + 1x Static Standard Public IP       |  |  |            |  |  | + Public Endpoint (K8s Ingress/SVC)  |  |  |
|  |  | (Implicit in MC_* managed RG)        |  |  |            |  |  | (Provisioned via K8s Service)        |  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |                     |                      |  |            |  |                      |                     |  |
|  |                     v                      |  |            |  |                      v                     |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  |  | AKS Cluster: aks-medcloud-primary    |  |  |            |  |  | EKS Cluster: eks-medcloud-secondary  |  |  |
|  |  | - Control Plane: Free Tier ($0/hr)   |  |  |            |  |  | - Control Plane: $0.10/hr (~$73/mo)  |  |  |
|  |  | - Node: 1x Standard_B2s (2vCPU/4GB)  |  |  |            |  |  | - Node: 1x t4g.small ARM (2vCPU/2GB) |  |  |
|  |  | - OS Disk: Managed SSD (~128 GB)     |  |  |            |  |  | - Storage: 20 GB gp3 EBS Volume      |  |  |
|  |  | - Network: Azure CNI                 |  |  |            |  |  | - Pods: MedCloud FastAPI + Web UI    |  |  |
|  |  | - Pods: MedCloud FastAPI + Web UI    |  |  |            |  |  |   (0-1 idle -> 2 replicas on DR)     |  |  |
|  |  | - Secrets/Auth: Native K8s Secret    |  |  |            |  |  | - Secrets/Auth: Native K8s Secret    |  |  |
|  |  |   (No Key Vault / No Keycloak)       |  |  |            |  |  |   (No Secrets Mgr / No Keycloak)     |  |  |
|  |  +--------------------------------------+  |  |            |  |  +--------------------------------------+  |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|                        |                         |            |                         |                        |
|                        v                         |            |                         v                        |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | Azure PostgreSQL 16 Flexible Server        |  |            |  | Amazon RDS for PostgreSQL 16               |  |
|  | - Host: psql-medcloud-<suffix>             |  |            |  | - Host: rds-medcloud-secondary             |  |
|  | - SKU: B_Standard_B1ms (1 vCPU, 2 GB)      |  |            |  | - SKU: db.t4g.micro Single-AZ (2vCPU/1GB)  |  |
|  | - Storage: 32 GB Managed Disk              |  |WAL TLS:5432|  | - Storage: 20 GB gp3 SSD                   |  |
|  | - Config: wal_level = logical              +==+============+=>| - Config: rds.logical_replication = 1      |  |
|  | - Role: PUBLICATION medcloud_pub (R/W)     |  |  RPO < 1s  |  | - Role: SUBSCRIPTION medcloud_sub          |  |
|  | - Access: Public + FW Rules (TLS :5432)    |  |            |  |   (Read-Only Standby -> R/W on DR)         |  |
|  |   (No Private Endpoint / No Private DNS)   |  |            |  | - Access: Public + SG Rules (TLS :5432)    |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|                                                  |            |                                                  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
|  | Out-of-Band State & Identity ($0-$0.02/mo) |  |            |  | Out-of-Band State & Identity ($0-$0.02/mo) |  |
|  | - RG: rg-medcloud-tfstate                  |  |            |  | - S3: medcloud-tfstate-* (AES-GCM state)   |  |
|  | - Storage: stmedcloudtf* (AES-GCM state)   |  |            |  | - Identity: IAM OIDC Role (GitHub Actions) |  |
|  | - Identity: Entra ID App + OIDC Federation |  |            |  |   (Passwordless CI/CD — Zero Static Keys)  |  |
|  +--------------------------------------------+  |            |  +--------------------------------------------+  |
+--------------------------------------------------+            +--------------------------------------------------+
```

#### Excluded by Design (Do Not Add to Draw.io or FinOps Cost Sheets)
- **No Azure Key Vault / No AWS Secrets Manager:** Database credentials are stored in native **Kubernetes Secrets** (`medcloud-db-secret`) injected via OIDC CI/CD pipelines.
- **No External Identity Server (Keycloak):** To avoid running an extra stateful pod and database footprint inside a single-node cluster, authentication uses lightweight stateless JWT/session handling inside FastAPI.
- **No Private Endpoints / No Private DNS Zones:** Cross-cloud PostgreSQL replication and pod connections use TLS (`sslmode=require`) over port `5432` restricted by firewall/security group rules.
- **No AWS NAT Gateway:** EKS standby nodes run in public subnets with security groups, avoiding ~$32/month in fixed NAT Gateway charges.

### Design Pillars

- **EU Data Sovereignty (GDPR / LOPDGDD):** All clinical data remains pinned to Spanish cloud regions (`spaincentral` in Azure and `eu-south-2` in AWS).
- **Passwordless CI/CD & Encrypted State:** GitHub Actions authenticates to Azure Entra ID and AWS IAM using short-lived OpenID Connect (OIDC) tokens, and OpenTofu encrypts state and plan files client-side with AES-GCM before storing them remotely.
- **Warm Standby Economics:** AWS runs a single-node EKS cluster (`t4g.small`) and `db.t4g.micro` RDS instance receiving continuous WAL logical replication ($\text{RPO} < 1\text{s}$), scaling up only upon failover ($\text{RTO} < 90\text{s}$).

---

## Repository Structure

| Path                                | Description                                                                                                                                                                                                              |
|:------------------------------------|:-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `.github/workflows/azure-infra.yml` | Manual `workflow_dispatch` pipeline for Azure (`spaincentral`): un-gated `plan`, plus environment-gated (`azure-primary`) `apply` and `destroy`.                                                                         |
| `.github/workflows/aws-infra.yml`   | Manual `workflow_dispatch` pipeline for AWS (`eu-south-2`): un-gated `plan`, environment-gated (`aws-standby`) `apply`/`destroy`, and automated PostgreSQL replication setup.                                            |
| `.github/workflows/dr-failover.yml` | Triggered manually or via `repository_dispatch` (`azure-health-alert`): fences Azure primary, promotes AWS RDS (`ALTER SUBSCRIPTION ... DISABLE`), syncs ID sequences, scales EKS pods, and reports measured RTO.        |
| `scripts/bootstrap.env.example`     | Parameter template for local OIDC, environment approval gates, and remote state initialization.                                                                                                                          |
| `scripts/bootstrap-azure.sh`        | Idempotently provisions Entra ID App/SP, numeric-ID OIDC federated credentials, `azure-primary` approval environment, Storage Account backend, and GitHub variables/secrets.                                             |
| `scripts/bootstrap-aws.sh`          | Idempotently activates opt-in AWS region (`eu-south-2` if disabled), provisions IAM OIDC provider, org/repo-ID-scoped role, `aws-standby` approval environment, versioned S3 state bucket, and GitHub variables/secrets. |
| `scripts/grant-repo-access.sh`      | Creates the `developers` GitHub team and grants Write (`push`) access across all organization repositories.                                                                                                              |
| `terraform/azure/`                  | OpenTofu stack (`>= 1.13.0`, AES-GCM encrypted state) for Azure Resource Group, VNet, AKS, Container Registry (ACR + AKS `AcrPull`), and PostgreSQL 16 Flexible Server (`wal_level = logical`).                                                                    |
| `terraform/aws/`                    | OpenTofu stack (`>= 1.13.0`, AES-GCM encrypted state) for AWS VPC, EKS (`t4g.small`), ECR repositories (`medcloud-api`, `medcloud-web`), and RDS PostgreSQL 16 (`rds.logical_replication = 1`).                                                                             |
| `docs/`                             | Architecture Decision Records (`docs/adr/`), DR operational runbook (`docs/runbooks/`), and Excalidraw architecture source.                                                                                              |

---

## Quickstart & Workflow Run Instructions

### 1. Bootstrap Cloud OIDC & Remote State (One-Time Setup)

#### Prerequisites & CLI Authentication
Before running the bootstrap scripts, authenticate locally with short-lived sessions rather than static access keys:
- **GitHub CLI (`gh`):** `gh auth login`
- **Azure CLI (`az`):** `az login`
- **AWS CLI v2 (`aws`):**
  - Interactive browser login (simplest, no IAM Identity Center/SSO setup required): `aws login` *(requires a recent AWS CLI v2 build; older distro-packaged builds such as Debian/Ubuntu `apt` typically do not include `login`)*
  - IAM Identity Center (if configured): `aws sso login --profile <profile>`
  - Static keys (fallback): `aws configure`
- **Optional (`jq`):** Enables trust-policy drift diffing in `scripts/bootstrap-aws.sh`.

> **AWS opt-in region note:** `eu-south-2` (Spain) is an opt-in AWS region. `scripts/bootstrap-aws.sh` queries the global STS/Account APIs in `us-east-1`, enables `eu-south-2` if it is disabled, and waits until it becomes ready (typically 1–5 minutes) before creating the S3 state bucket.

#### Run Bootstrap Scripts
Copy the parameter template, configure your target values (including `DB_PASSWORD`), ensure the dedicated OpenTofu AES-GCM encryption secret `STATE_PASSPHRASE` (minimum 16 characters) is created first, and run the idempotent bootstrap scripts locally:

```bash
cp scripts/bootstrap.env.example scripts/bootstrap.env
# Edit scripts/bootstrap.env with your target values

chmod +x scripts/bootstrap-state-passphrase.sh scripts/bootstrap-azure.sh scripts/bootstrap-aws.sh
./scripts/bootstrap-state-passphrase.sh   # Required once if STATE_PASSPHRASE secret is not set yet
./scripts/bootstrap-azure.sh
./scripts/bootstrap-aws.sh
```

### 2. Provision, Inspect & Destroy Cloud Stacks

To prevent unintended cloud spend, infrastructure workflows run **only via manual `workflow_dispatch`** (no automatic execution on `push` or `pull_request`):

- **`plan` (No Approval Required):** Runs `tofu fmt -check`, `tofu validate`, and generates an encrypted execution plan immediately.
- **`apply` / `destroy` (Environment Approval Required):** Pauses at the **`azure-primary`** or **`aws-standby`** GitHub Environment gate until an authorized reviewer approves the deployment in the **Actions** tab.

#### Manual Runs via GitHub Web UI
1. Navigate to the **Actions** tab in `immune-medcloud/medcloud-infra`.
2. Select **Azure Primary Infrastructure (OpenTofu)** or **AWS Secondary Infrastructure (OpenTofu)** in the left sidebar.
3. Click **Run workflow** (top right), choose `plan`, `apply`, or `destroy` from the **action** dropdown, and click **Run workflow**.
4. For `apply` or `destroy`, open the active run and click **Review deployments → Approve and deploy**.

#### Manual Runs via GitHub CLI (`gh`)
```bash
# Preview changes without modifying resources (no approval pause)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=plan

# Provision or update Azure Primary infrastructure (requires environment approval in UI)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=apply

# Tear down Azure Primary workload resources between sessions (preserves encrypted tfstate)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" --ref main -f action=destroy

# Stream live execution logs in the terminal
gh run watch
```

### 3. Retrieve Connection Outputs for `medcloud-app`

After a successful `apply` run:
1. Open the completed run in **Actions → Summary** to copy the cluster name and database endpoint (`postgres_fqdn` / `aks_cluster_name` for Azure; `rds_endpoint` / `eks_cluster_name` for AWS), and confirm `AZURE_POSTGRES_FQDN` is saved to repository variables before wiring replication.
2. Configure local `kubectl` access:

```bash
# Azure AKS (Primary)
az aks get-credentials \
  --resource-group rg-medcloud-azure-primary \
  --name aks-medcloud-primary \
  --overwrite-existing

# AWS EKS (Secondary) — requires an EKS Access Entry for your IAM user/role (see note below)
aws eks update-kubeconfig \
  --region eu-south-2 \
  --name eks-medcloud-secondary

kubectl get nodes
```

> **AWS EKS cluster-admin access note:** `bootstrap_cluster_creator_admin_permissions = false` lets OpenTofu explicitly own the `aws_eks_access_entry` for the GitHub Actions OIDC role (avoiding `ResourceInUseException`), referencing `var.github_actions_role_arn` rather than `aws_caller_identity.current.arn` because OIDC returns an STS `assumed-role` session ARN that EKS rejects. By default, only the GitHub Actions role has `kubectl` cluster-admin access; account owners retain full AWS control-plane access to grant local `kubectl` access to an IAM user or role later via EKS Access Entries.

### 4. Cross-Cloud PostgreSQL Logical Replication

When **AWS Secondary Infrastructure (OpenTofu)** runs `apply` after Azure is provisioned, the workflow automatically connects over TLS (`sslmode=require`) to create the `appointments` schema, `medcloud_pub` publication on Azure, and `medcloud_sub` subscription on AWS RDS.

For manual verification or standalone setup:

```sql
-- On Azure PostgreSQL (Primary Publisher)
CREATE PUBLICATION medcloud_pub FOR TABLE appointments;

-- On AWS RDS PostgreSQL (Secondary Subscriber)
CREATE SUBSCRIPTION medcloud_sub
CONNECTION 'host=<AZURE_POSTGRES_FQDN> port=5432 dbname=medcloud user=pgadmin password=<DB_PASSWORD> sslmode=require'
PUBLICATION medcloud_pub;
```

### 5. Execute Disaster Recovery Failover

Trigger **Actions → DR Failover: Fence Azure & Promote AWS** (`dr-failover.yml`) manually (or via `repository_dispatch` event `azure-health-alert`). The workflow fences Azure primary (scales AKS to `0` replicas and sets Azure PostgreSQL to `default_transaction_read_only = on`), disables `medcloud_sub` on AWS RDS, advances `appointments_id_seq`, scales EKS pods, and outputs the measured RTO in the job summary.