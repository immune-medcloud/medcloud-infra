# Operational Runbook: Cross-Cloud Disaster Recovery Failover

- **System:** MedCloud Clinical Booking Platform
- **Primary Site:** Microsoft Azure (`spaincentral` — Madrid)
- **Secondary Site:** Amazon Web Services (`eu-south-2` — Aragón)
- **Recovery Objectives:** $\text{RPO} < 1\text{ second}$ | $\text{RTO} < 90\text{ seconds}$
- **Automation Workflow:** `.github/workflows/dr-failover.yml`

---

## 1. Trigger Conditions & Detection

Failover is initiated under either of the following conditions:

1. **Automated Health-Probe Trigger (`repository_dispatch: azure-health-alert`):**
   - External health monitoring probes `GET /healthz` on the Azure primary endpoint every **10 seconds**.
   - After **3 consecutive failures** (~30 seconds of confirmed unresponsiveness), the monitor dispatches the `azure-health-alert` event to `immune-medcloud/medcloud-infra`, launching `dr-failover.yml` automatically.
2. **Manual Operator Trigger (`workflow_dispatch`):**
   - Used for planned maintenance, chaos-engineering drills, or live defense demonstrations via **Actions → DR Failover: Fence Azure & Promote AWS → Run workflow**.

---

## 2. Automated Failover Execution Sequence (`dr-failover.yml`)

When triggered, the workflow records `START_EPOCH` (UTC) and executes five deterministic stages:

| Stage                           | Target Cloud           | Action Executed                                                                                                                                                        | Purpose                                                                                      |
|:--------------------------------|:-----------------------|:-----------------------------------------------------------------------------------------------------------------------------------------------------------------------|:---------------------------------------------------------------------------------------------|
| **1. Split-Brain Fencing**      | Azure (`spaincentral`) | Scales AKS deployments `medcloud-api` and `medcloud-web` (namespace `medcloud`) to `0` replicas and runs `ALTER DATABASE medcloud SET default_transaction_read_only = on;` (best-effort if Azure is unreachable). | Prevents dual-primary writes if Azure recovers mid-cutover.                                  |
| **2. Database Promotion**       | AWS (`eu-south-2`)     | Connects over TLS (`sslmode=require`) to `rds-medcloud-secondary` and executes `ALTER SUBSCRIPTION medcloud_sub DISABLE;`.                                             | Detaches standby RDS from Azure WAL stream and promotes it to standalone Read/Write primary. |
| **3. Sequence Sync**            | AWS (`eu-south-2`)     | Runs `setval(pg_get_serial_sequence(t, 'id'), MAX(id) + 1, false)` for each application table: `doctors`, `patients`, `appointments`.                                       | Prevents primary-key (`id`) collisions on new patient bookings after promotion.              |
| **4. Compute Scale-Out**        | AWS (`eu-south-2`)     | Authenticates to `eks-medcloud-secondary`, scales `deployment/medcloud-api` and `deployment/medcloud-web` to `2` replicas, waits for `kubectl rollout status`, and auto-discovers the live AWS LoadBalancer hostname. | Restores full API and Web UI serving capacity in Aragón.                                     |
| **5. DNS Cutover & RTO Report** | Cloudflare DNS / GitHub | Updates `app.med-dr.cloud` via Cloudflare API (`PUT`, switching `A` $\leftrightarrow$ `CNAME` automatically, `proxied: true` for instant edge cutover & free Universal SSL), verifies `GET /healthz` + `X-Served-By`, and writes measured **RTO in seconds** to `$GITHUB_STEP_SUMMARY`. | Routes live user traffic to AWS without manual DNS edits and records SLA telemetry.          |

> **Workflow modes (`dr-failover.yml`):**
> - `action=failover` (default, also triggered by `repository_dispatch: azure-health-alert`): executes Stages 1–5 end-to-end.
> - `action=sync-primary`: auto-discovers the live Azure AKS LoadBalancer IP and updates Cloudflare DNS (`A`, `proxied: true`) — zero manual DNS edits after fresh deploys.
> - `action=failback`: restores Azure primary writes, syncs Azure sequences (`doctors`, `patients`, `appointments`), scales AKS to `2`, flips Cloudflare DNS back to Azure, and scales EKS back down to `1` (optionally re-enabling `medcloud_sub` with `reenable_replication=true`).
> - `dry_run=true`: inspects live endpoints, DB/K8s state, and Cloudflare DNS without making any mutations.

---

## 3. Manual Emergency CLI Fallback (If GitHub Actions Is Unavailable)

If GitHub Actions cannot be reached during an incident, execute the promotion directly from an operator workstation with `az`, `aws`, `kubectl`, and `psql` configured:

```bash
# 1. Fence Azure Primary (best-effort)
az aks get-credentials -g rg-medcloud-azure-primary -n aks-medcloud-primary --overwrite-existing
# Scaling to 0 also suspends the HPA until replicas are raised again
kubectl -n medcloud scale deployment medcloud-api medcloud-web --replicas=0 || true
PGSSLMODE=require psql -h "$AZURE_POSTGRES_FQDN" -U pgadmin -d medcloud \
  -c "ALTER DATABASE medcloud SET default_transaction_read_only = on;" || true

# 2. Promote AWS RDS & Advance Sequences (one per application table)
PGSSLMODE=require psql -h "$AWS_RDS_HOST" -U pgadmin -d medcloud <<'SQL'
ALTER SUBSCRIPTION medcloud_sub DISABLE;
SELECT setval(pg_get_serial_sequence('doctors', 'id'),      COALESCE((SELECT MAX(id) FROM doctors), 0) + 1,      false);
SELECT setval(pg_get_serial_sequence('patients', 'id'),     COALESCE((SELECT MAX(id) FROM patients), 0) + 1,     false);
SELECT setval(pg_get_serial_sequence('appointments', 'id'), COALESCE((SELECT MAX(id) FROM appointments), 0) + 1, false);
SQL

# 3. Scale AWS EKS Workloads
aws eks update-kubeconfig --region eu-south-2 --name eks-medcloud-secondary
kubectl -n medcloud scale deployment medcloud-api medcloud-web --replicas=2
kubectl -n medcloud rollout status deployment/medcloud-api --timeout=120s
kubectl -n medcloud rollout status deployment/medcloud-web --timeout=120s
```

---

## 4. Post-Failover Verification Checklist

- [ ] **Health Endpoint:** `curl -fsSI https://<endpoint>/healthz` returns `HTTP 200` with header `X-Served-By: aws/eu-south-2` (and `GET /api/info` reports `"cloud": "aws"`).
- [ ] **Data Integrity:** Row counts in `doctors`, `patients` and `appointments` on AWS RDS match the last committed state prior to Azure outage.
- [ ] **Write Continuity:** Creating a test patient and appointment via `POST /api/patients` and `POST /api/appointments` succeeds without `duplicate key value violates unique constraint` errors.
- [ ] **SLA Compliance:** Measured RTO printed in the GitHub Actions Job Summary is `< 90 seconds`.

---

## 5. Controlled Failback Procedure (Restoring Azure Primary)

Once Microsoft Azure (`spaincentral`) service health is confirmed:

1. **Keep AWS Active While Resyncing:** Do not shift user traffic back until Azure PostgreSQL has caught up with all bookings created on AWS during the outage.
2. **Re-enable Writes, Sync Delta Data & Advance Azure Sequences:**
   ```bash
   PGSSLMODE=require psql -h "$AZURE_POSTGRES_FQDN" -U pgadmin -d medcloud \
     -c "ALTER DATABASE medcloud SET default_transaction_read_only = off;"
   ```
   Export delta rows written after the failover timestamp from AWS RDS (`pg_dump --data-only --table=doctors --table=patients --table=appointments`) or temporarily reverse logical replication (`aws_pub` $\rightarrow$ `azure_sub`) until `pg_stat_replication` shows `0 bytes` lag, then advance Azure sequences (`doctors`, `patients`, `appointments`) to `MAX(id) + 1` so new Azure inserts cannot collide on primary keys.
3. **Cut Traffic Back to Azure (Automated via `dr-failover.yml`):**
   - Run **Actions → DR Failover: Fence Azure & Promote AWS** with `action=failback` (set `reenable_replication=true` only after confirming zero un-synced delta rows on AWS).
   - The workflow restores `default_transaction_read_only = off`, syncs all three Azure table sequences, scales AKS `medcloud-api` and `medcloud-web` to `2`, auto-discovers the live AKS LoadBalancer endpoint, updates Cloudflare DNS (`PUT`, switching `CNAME` $\rightarrow$ `A`, `proxied: true`), verifies `GET /healthz`, and scales AWS EKS back down to warm-standby (`1` replica each).
4. **Re-verify Ongoing Replication:**
   - Run `db-replication.yml` (`action=configure` $\rightarrow$ `action=verify`) to confirm `medcloud_pub` $\rightarrow$ `medcloud_sub` is active with a running apply worker and matching row counts.