# Architecture Decision Records (ADRs)

This directory documents the core architectural, security, data-continuity, and FinOps trade-offs made for the **MedCloud** multi-cloud clinical booking platform.

| ID                                                                  | Title                                                                  | Status   | Primary Drivers                                                           |
|:--------------------------------------------------------------------|:-----------------------------------------------------------------------|:---------|:--------------------------------------------------------------------------|
| [ADR-001](./ADR-001-opentofu-encrypted-state-and-oidc.md)           | OpenTofu with Client-Side AES-GCM State Encryption & Passwordless OIDC | Accepted | Supply-chain security, zero static secrets, vendor-neutral IaC            |
| [ADR-002](./ADR-002-active-passive-warm-standby-spanish-regions.md) | Cross-Cloud Active-Passive Warm Standby in Spanish Cloud Regions       | Accepted | GDPR / LOPDGDD data sovereignty, provider blast-radius isolation          |
| [ADR-003](./ADR-003-postgresql-logical-replication.md)              | Cross-Cloud Database Continuity via PostgreSQL 16 Logical Replication  | Accepted | Sub-second RPO ($\text{RPO} < 1\text{s}$), cross-cloud engine portability |
| [ADR-004](./ADR-004-finops-security-and-networking-tradeoffs.md)    | FinOps-Driven Security, Identity & Networking Trade-Offs               | Accepted | Cost discipline (~$85/mo saved), neutral DNS control plane                |
| [ADR-005](./ADR-005-cloudflare-neutral-dns.md)                      | Cloud-Neutral Global DNS & Edge TLS via Cloudflare                     | Accepted | Provider-independent DNS cutover, $0 edge TLS, instant proxy failover     |
| [ADR-006](./ADR-006-per-cloud-container-registries.md)              | Per-Cloud Container Registries (ACR + ECR)                             | Accepted | Provider isolation for image pulls, no registry credentials               |

