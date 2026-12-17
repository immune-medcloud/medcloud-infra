# ADR-005: Cloud-Neutral Global DNS & Edge TLS via Cloudflare

- **Status:** Accepted
- **Date:** 2026-12-17
- **Authors:** MedCloud Platform Team

## Context
The MedCloud active-passive DR architecture spans Microsoft Azure (`spaincentral`) and Amazon Web Services (`eu-south-2`). Placing the authoritative DNS zone or automated failover router inside either primary or secondary cloud creates an asymmetric dependency—and if the primary provider suffers a global control-plane or DNS outage, recovery could stall. In addition, the platform needs HTTPS encryption across both clusters without provisioning separate certificate-management operators on single-node clusters.

## Decision
We selected **Cloudflare Free DNS** (with domain registration through Cloudflare Registrar at wholesale cost) as the cloud-neutral entry point for MedCloud:
- **Independent Control Plane:** Authoritative nameservers and edge TLS termination sit outside both Azure and AWS.
- **API-Driven Failover Cutover:** During disaster recovery, `.github/workflows/dr-failover.yml` updates the `app.<domain>` DNS record via the Cloudflare REST API using a zone-scoped `Zone → DNS → Edit` API token (`CF_API_TOKEN`).
- **Edge Proxy & Origin Encryption:** Cloudflare Universal SSL encrypts client-to-edge HTTPS traffic for free; pairing proxied records with a free Cloudflare Origin CA certificate in Kubernetes enables **Full (strict)** end-to-end TLS without running `cert-manager` renewals.

## Alternatives Considered
- **AWS Route 53 (Failover Routing + Health Checks):** Globally distributed, but couples DNS governance to the secondary cloud provider and adds recurring spend ($0.50/month per hosted zone, $0.40/million standard queries, plus $0.50–$0.75/month per basic health check and $1–$2/month per optional feature such as HTTPS or 10-second intervals). Also requires managing TLS certificates separately on AKS and EKS.
- **Azure DNS + Azure Traffic Manager:** Ties global failover directly to the primary cloud vendor (Azure) and adds per-query and per-endpoint monitoring charges ($0.54/million DNS queries, $0.36/month per Azure endpoint or $0.54/month per external endpoint, plus fast-interval and HTTPS add-ons).

## Consequences
- **Positive:** Eliminates cloud-provider coupling at the DNS layer, keeps ongoing DNS and edge TLS costs at $0/month (only the annual domain registration applies), and accelerates live failover cutover when proxied through Cloudflare's edge.
- **Trade-off:** Introduces Cloudflare as an external edge dependency (accepted as lower risk than tying DNS to either compute provider) and requires switching DNS updates to an API call inside `dr-failover.yml` rather than relying on native Route 53 health-checked failover records. Also note that domains registered on Cloudflare Registrar are restricted to Cloudflare nameservers.