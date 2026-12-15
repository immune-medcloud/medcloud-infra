# ADR-002: Cross-Cloud Active-Passive Warm Standby in Spanish Cloud Regions

- **Status:** Accepted
- **Date:** 2026-12-15
- **Authors:** MedCloud Platform Team

## Context
MedCloud handles clinical appointment scheduling where service unavailability directly affects patient care, and where patient records are subject to strict EU GDPR and Spanish LOPDGDD data-residency requirements. Relying solely on intra-cloud Multi-AZ or Multi-Region high availability leaves the platform exposed to single-vendor control-plane, DNS, identity, or billing outages and creates commercial vendor lock-in.

## Decision
We implemented an **Active-Passive Warm Standby** topology across two independent cloud providers, pinning all compute, database, and state storage resources strictly to datacenters located in Spain:
- **Primary (Active) — Microsoft Azure (`spaincentral`, Madrid):**
  - `aks-medcloud-primary` (Kubernetes control plane on Free Tier `$0/hr`, 1x `Standard_B2s` worker node: 2 vCPU, 4 GB RAM).
  - `psql-medcloud-<suffix>` (Azure Database for PostgreSQL 16 Flexible Server, `B_Standard_B1ms`, 32 GB disk).
- **Secondary (Warm Standby) — Amazon Web Services (`eu-south-2`, Aragón):**
  - `eks-medcloud-secondary` (EKS control plane at `$0.10/hr` / `~$73/mo`, 1x `t4g.small` ARM64 Graviton node: 2 vCPU, 2 GB RAM, 20 GB `gp3`).
  - `rds-medcloud-secondary` (Amazon RDS for PostgreSQL 16, `db.t4g.micro` Single-AZ, 20 GB `gp3`), continuously receiving asynchronous WAL replication and scaling application replicas up only upon failover.

## Alternatives Considered
- **Single-Cloud Multi-AZ / Multi-Region (Azure-only):** Lower operational complexity, but retains single-vendor lock-in and does not mitigate vendor-wide identity/control-plane outages.
- **Multi-Cloud Active-Active:** Requires distributed consensus or conflict-free replicated data types (CRDTs) for appointment slot locking, significantly increasing latency, complexity, and steady-state cost.
- **Pilot Light (Provision EKS Only During Outage):** Saves ~$73/mo on EKS control plane, but EKS cluster creation alone typically takes ~8–12 minutes—violating our $\text{RTO} < 90\text{s}$ target.

## Consequences
- **Positive:** Isolates vendor blast radius, keeps clinical data inside Spanish cloud regions, maintains workload portability via standard Kubernetes manifests, and achieves sub-90-second failover by keeping a minimal compute and database footprint warm.
- **Trade-off:** Higher steady-state cost than single-cloud deployments (driven primarily by AWS EKS's fixed ~$73/mo control-plane fee versus Azure AKS's free control plane), mitigated via automated `destroy` workflows outside active testing/demonstration windows.