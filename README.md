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

* **EU Data Sovereignty (GDPR / LOPDGDD):** All clinical data remains pinned to Spanish cloud regions (`spaincentral` in Azure and `eu-south-2` in AWS).
* **Zero-Secret CI/CD:** GitHub Actions authenticates to Azure Entra ID and AWS IAM using short-lived OpenID Connect (OIDC) tokens—no static cloud credentials are stored in the repository.
* **Warm Standby Economics:** AWS runs a single-node EKS cluster (`t4g.small`) and `db.t4g.micro` RDS instance receiving continuous WAL logical replication ($\text{RPO} < 1\text{s}$), scaling up only upon failover ($\text{RTO} < 90\text{s}$).

---

## Repository Structure

| Path | Description |
| :--- | :--- |
| `.github/workflows/azure-infra.yml` | Runs `tofu plan` on PRs, `tofu apply` on merge to `main`, and supports manual `destroy` via `workflow_dispatch`. |
| `.github/workflows/aws-infra.yml` | Provisions and tears down the AWS VPC, EKS cluster, and RDS PostgreSQL instance via OIDC. |
| `.github/workflows/dr-failover.yml` | Promotes AWS RDS to read/write (`ALTER SUBSCRIPTION ... DISABLE`), syncs ID sequences, and scales EKS pods. |
| `scripts/bootstrap-azure.sh` | Creates Entra ID App/SP, federated credentials, remote state Storage Account, and injects GitHub variables. |
| `scripts/bootstrap-aws.sh` | Creates AWS IAM OIDC provider, org-scoped role, encrypted S3 state bucket, and injects GitHub variables. |
| `terraform/azure/` | OpenTofu stack for Azure Resource Group, VNet, AKS, and PostgreSQL Flexible Server (`wal_level = logical`). |
| `terraform/aws/` | OpenTofu stack for AWS VPC, EKS, and RDS PostgreSQL (`rds.logical_replication = 1`). |

---

## Quickstart Guide

### 1. Bootstrap Cloud OIDC & Remote State (One-Time Setup)

Copy the parameter template, set your shared database password, and run the bootstrap scripts locally:

```bash
cp scripts/bootstrap.env.example scripts/bootstrap.env
# Edit scripts/bootstrap.env with your target values

chmod +x scripts/bootstrap-azure.sh scripts/bootstrap-aws.sh
./scripts/bootstrap-azure.sh
./scripts/bootstrap-aws.sh
```

### 2. Provision & Destroy Cloud Stacks

* **Deploy:** Open a Pull Request modifying `terraform/azure/**` or `terraform/aws/**` to preview `tofu plan`, then merge to `main` to trigger `tofu apply`.
* **Teardown (Save Credits):** Navigate to **Actions -> Select Workflow -> Run workflow -> Choose `destroy`**.

### 3. Enable Cross-Cloud PostgreSQL Logical Replication

Once both databases are provisioned and `medcloud-app` has initialized the `appointments` schema:

```sql
-- On Azure PostgreSQL (Primary Publisher)
CREATE PUBLICATION medcloud_pub FOR TABLE appointments;

-- On AWS RDS PostgreSQL (Secondary Subscriber)
CREATE SUBSCRIPTION medcloud_sub
CONNECTION 'host=<AZURE_POSTGRES_FQDN> port=5432 dbname=medcloud user=pgadmin password=<DB_PASSWORD> sslmode=require'
PUBLICATION medcloud_pub;
```

### 4. Execute Disaster Recovery Failover

Trigger **Actions -> DR Failover: Promote AWS Secondary** (`dr-failover.yml`). The workflow disables the replication subscription so AWS RDS accepts writes, advances `appointments_id_seq` to prevent primary-key collisions, scales EKS replicas, and outputs the measured RTO in the job summary.