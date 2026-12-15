# ADR-004: FinOps-Driven Security, Identity & Networking Trade-Offs

- **Status:** Accepted
- **Date:** 2026-12-15
- **Authors:** MedCloud Platform Team

## Context
Conventional enterprise cloud landing zones mandate dedicated secrets vaults (Azure Key Vault, AWS Secrets Manager), external identity providers (Keycloak), Private Link endpoints with Private DNS Zones, and multi-AZ NAT Gateways. For a low-traffic clinical MVP and academic benchmark, those ancillary services add roughly **$80–$120/month** in fixed overhead while introducing cross-cloud identity dependencies.

## Decision
1. **Native Kubernetes Secrets over External Vaults:** Runtime secrets (`DATABASE_URL`, `JWT_SECRET`) are injected by OIDC-authenticated CI/CD runners directly into native Kubernetes `Secret` objects (`medcloud-db-secret`), avoiding Key Vault / Secrets Manager API and secret-storage fees.
2. **Stateless JWT Auth over Keycloak / Entra ID:** Application user authentication (`doctor` / `patient` roles) uses stateless HS256 JWT tokens backed by PostgreSQL rather than deploying a stateful Keycloak instance or coupling AWS standby logins to Azure Entra ID availability.
3. **TLS-Encrypted Public Endpoints over Private Link & NAT Gateways:** PostgreSQL replication and pod connections enforce `TLS 1.2+` (`sslmode=require`) over port `5432` protected by firewall and security group rules, and AWS standby worker nodes run in public subnets without a NAT Gateway (saving ~$32/month).
4. **Cloud-Neutral Global DNS Control Plane:** Traffic routing uses an external DNS control plane (Cloudflare Free DNS / Route 53 failover with `TTL = 60s` and active `/healthz` probes) so neither cloud provider acts as a single point of failure for failover cutover.

## Alternatives Considered
- **Full Enterprise Private Networking + Key Vault + Keycloak:** Deferred to production scaling (*Trabajos Futuros*) due to fixed monthly burn and extra stateful pod footprint on single-node clusters.

## Consequences
- **Positive:** Cuts baseline monthly infrastructure spend by ~$85/month, keeps control-plane dependencies decoupled between Azure and AWS, and preserves end-to-end encryption in transit (`TLS`) and at rest (`AES-GCM` state + cloud disk encryption).
- **Trade-off:** Requires strict firewall/security-group hygiene on public database endpoints and lacks automated secret rotation out of the box (documented in the production roadmap for External Secrets Operator + Private Endpoints).