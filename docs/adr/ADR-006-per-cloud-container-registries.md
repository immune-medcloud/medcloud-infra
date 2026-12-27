# ADR-006: Per-Cloud Container Registries (ACR + ECR)

- **Status:** Accepted
- **Date:** 2026-12-23
- **Authors:** MedCloud Platform Team

## Context
`medcloud-app` ships two images (`medcloud-api`, `medcloud-web`) that must run on the primary AKS cluster (Azure `spaincentral`, amd64 `Standard_B2s` nodes) and on the warm-standby EKS cluster (AWS `eu-south-2`, arm64 Graviton `t4g.small` nodes). The standby may be recreated during an incident (cost scenario C), so it must be able to pull images even when the primary cloud is unavailable.

## Decision
1. **One registry per cloud:** an Azure Container Registry (`Basic`, admin user disabled) in the primary resource group and two Amazon ECR repositories in the secondary region, all managed by OpenTofu.
2. **Identity-based pulls only:** the AKS kubelet identity gets `AcrPull` on the ACR; the EKS node role already carries `AmazonEC2ContainerRegistryReadOnly`. No registry passwords or image pull secrets.
3. **Constrained RBAC delegation:** `Contributor` cannot create role assignments, so `scripts/bootstrap-azure.sh` grants the GitHub OIDC principal `Role Based Access Control Administrator` with an ABAC condition that only allows assigning or removing `AcrPull` (`7f951dda-4ed3-4680-a7ca-43fe172d538d`).
4. **Immutable, commit-addressed images:** tags are Git commit SHAs (`IMMUTABLE` in ECR); ECR keeps the last 30 image manifests (accounting for multi-arch indexes and attestations) and is force-deleted on `destroy`; `deploy-eks.yml` rebuilds any missing tag (multi-arch amd64 + arm64).

## Alternatives Considered
- **GitHub Container Registry (GHCR) for both clouds:** zero cost and cloud-neutral, but both clusters would depend on GitHub availability to pull images, which weakens recovery when the standby has to be recreated mid-incident.
- **Single registry in the primary cloud:** EKS pulling from ACR would couple the standby to the failed provider.
- **ACR admin user + Kubernetes image pull secrets:** rejected — long-lived credential stored in the cluster.

## Consequences
- **Positive:** each cluster pulls from its own provider over its own control plane, matching the provider blast-radius isolation of ADR-002; no registry credentials anywhere.
- **Trade-off:** ACR Basic adds a small fixed monthly cost; the OIDC principal gains a narrowly scoped role-assignment permission that must stay constrained to `AcrPull`.
