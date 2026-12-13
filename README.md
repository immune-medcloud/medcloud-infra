# MedCloud Infrastructure (`medcloud-infra`)

Multi-cloud Infrastructure as Code (OpenTofu), passwordless OIDC bootstrap automation, cross-cloud PostgreSQL logical replication, and Disaster Recovery (DR) failover workflows for the **MedCloud** clinical booking platform.

---

## Architecture Overview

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
+--------------------------------------+       +--------------------------------------+
|        AZURE (spaincentral)          |       |          AWS (eu-south-2)            |
|                                      |       |                                      |
|  +--------------------------------+  |       |  +--------------------------------+  |
|  |      AKS Cluster (1 Node)      |  |       |  |      EKS Cluster (1 Node)      |  |
|  |   MedCloud FastAPI + Web UI    |  |       |  |   MedCloud FastAPI + Web UI    |  |
|  +---------------+----------------+  |       |  +---------------+----------------+  |
|                  | Read/Write        |       |                  | Read (Write on DR)
|                  v                   |       |                  v
|  +--------------------------------+  |       |  +--------------------------------+  |
|  | Azure PostgreSQL Flexible Srv  |==+=======+=>|   Amazon RDS for PostgreSQL    |  |
|  |    PUBLICATION: medcloud_pub   |  | Async |  |    SUBSCRIPTION: medcloud_sub  |  |
|  +--------------------------------+  |  WAL  |  +--------------------------------+  |
+--------------------------------------+ (TLS) +--------------------------------------+
```

### Design Pillars

- **EU Data Sovereignty (GDPR / LOPDGDD):** All clinical data remains pinned to Spanish cloud regions (`spaincentral` in Azure and `eu-south-2` in AWS).
- **Passwordless CI/CD & Encrypted State:** GitHub Actions authenticates to Azure Entra ID and AWS IAM using short-lived OpenID Connect (OIDC) tokens, and OpenTofu encrypts state and plan files client-side with AES-GCM before storing them remotely.
- **Warm Standby Economics:** AWS runs a single-node EKS cluster (`t4g.small`) and `db.t4g.micro` RDS instance receiving continuous WAL logical replication ($\text{RPO} < 1\text{s}$), scaling up only upon failover ($\text{RTO} < 90\text{s}$).

---

## Repository Structure

| Path | Description |
| :--- | :--- |
| `.github/workflows/azure-infra.yml` | Runs `tofu plan` on PRs, `tofu apply` on merge to `main`, and supports manual `plan` / `apply` / `destroy` via `workflow_dispatch`. |
| `.github/workflows/aws-infra.yml` | Provisions and tears down the AWS VPC, EKS cluster, and RDS PostgreSQL instance via OIDC. |
| `.github/workflows/dr-failover.yml` | Fences Azure primary, promotes AWS RDS to read/write (`ALTER SUBSCRIPTION ... DISABLE`), syncs ID sequences, and scales EKS pods. |
| `scripts/bootstrap.env.example` | Parameter template for local OIDC and remote state initialization. |
| `scripts/bootstrap-azure.sh` | Creates Entra ID App/SP, federated credentials, remote state Storage Account, and injects GitHub variables. |
| `scripts/bootstrap-aws.sh` | Creates AWS IAM OIDC provider, org-scoped role, encrypted S3 state bucket, and injects GitHub variables. |
| `terraform/azure/` | OpenTofu stack for Azure Resource Group, VNet, AKS, and PostgreSQL Flexible Server (`wal_level = logical`). |
| `terraform/aws/` | OpenTofu stack for AWS VPC, EKS, and RDS PostgreSQL (`rds.logical_replication = 1`). |

---

## Quickstart & Workflow Run Instructions

### 1. Bootstrap Cloud OIDC & Remote State (One-Time Setup)

Copy the parameter template, set your shared database password (minimum 16 characters for AES-GCM state encryption), and run the bootstrap scripts locally:

```bash
cp scripts/bootstrap.env.example scripts/bootstrap.env
# Edit scripts/bootstrap.env with your target values

chmod +x scripts/bootstrap-azure.sh scripts/bootstrap-aws.sh
./scripts/bootstrap-azure.sh
./scripts/bootstrap-aws.sh
```

### 2. Provision, Inspect & Destroy Cloud Stacks

#### Automatic Triggers (GitOps Flow)
- **Preview Changes (`plan`):** Open a Pull Request modifying `terraform/azure/**` or `terraform/aws/**`. The workflow runs `tofu fmt -check`, `tofu validate`, and `tofu plan`.
- **Deploy (`apply`):** Merge the Pull Request into `main`. The workflow provisions the infrastructure (~8–10 minutes for AKS + PostgreSQL) and prints connection endpoints in the **Job Summary**.

#### Manual Runs via GitHub Web UI
1. Navigate to the **Actions** tab in `immune-medcloud/medcloud-infra`.
2. Select **Azure Primary Infrastructure (OpenTofu)** (or **AWS Secondary Infrastructure (OpenTofu)**) in the left sidebar.
3. Click **Run workflow** (top right), choose `plan`, `apply`, or `destroy` from the **action** dropdown, and click **Run workflow**.

#### Manual Runs via GitHub CLI (`gh`)
```bash
# Preview changes without modifying resources
gh workflow run "Azure Primary Infrastructure (OpenTofu)" -f action=plan

# Provision or update Azure Primary infrastructure
gh workflow run "Azure Primary Infrastructure (OpenTofu)" -f action=apply

# Tear down Azure Primary workload resources between sessions (preserves tfstate)
gh workflow run "Azure Primary Infrastructure (OpenTofu)" -f action=destroy

# Stream live execution logs in the terminal
gh run watch
```

### 3. Retrieve Connection Outputs for `medcloud-app`

After a successful `apply` run:
1. Open the completed run in **Actions → Summary** to copy `postgres_fqdn` and `aks_cluster_name`.
2. Configure local `kubectl` access to the AKS cluster:

```bash
az aks get-credentials \
  --resource-group rg-medcloud-azure-primary \
  --name aks-medcloud-primary \
  --overwrite-existing

kubectl get nodes
```

### 4. Enable Cross-Cloud PostgreSQL Logical Replication

Once both Azure and AWS databases are provisioned and `medcloud-app` has initialized the `appointments` schema:

```sql
-- On Azure PostgreSQL (Primary Publisher)
CREATE PUBLICATION medcloud_pub FOR TABLE appointments;

-- On AWS RDS PostgreSQL (Secondary Subscriber)
CREATE SUBSCRIPTION medcloud_sub
CONNECTION 'host=<AZURE_POSTGRES_FQDN> port=5432 dbname=medcloud user=pgadmin password=<DB_PASSWORD> sslmode=require'
PUBLICATION medcloud_pub;
```

### 5. Execute Disaster Recovery Failover

Trigger **Actions → DR Failover: Fence Azure & Promote AWS** (`dr-failover.yml`). The workflow sets Azure PostgreSQL to `default_transaction_read_only = on`, scales Azure AKS to `0` replicas to prevent split-brain writes, disables `medcloud_sub` on AWS RDS, advances `appointments_id_seq`, scales EKS pods, and publishes the measured RTO in the job summary.