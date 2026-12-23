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
| **4. Compute Scale-Out**        | AWS (`eu-south-2`)     | Authenticates to `eks-medcloud-secondary`, scales `deployment/medcloud-api` and `deployment/medcloud-web` to `2` replicas, and waits for `kubectl rollout status`.                                   | Restores full API and Web UI serving capacity in Aragón.                                     |
| **5. DNS Cutover & RTO Report** | Global DNS / GitHub    | Updates DNS `A` record (`TTL = 60s`) to the AWS Load Balancer endpoint and writes the measured **RTO in seconds** to `$GITHUB_STEP_SUMMARY`.                           | Routes live user traffic to AWS and records audit telemetry.                                 |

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
2. **Re-enable Writes & Sync Delta Data on Azure:**
   ```bash
   PGSSLMODE=require psql -h "$AZURE_POSTGRES_FQDN" -U pgadmin -d medcloud \
     -c "ALTER DATABASE medcloud SET default_transaction_read_only = off;"
   ```
   Export delta rows written after the failover timestamp from AWS RDS (`pg_dump --data-only --table=doctors --table=patients --table=appointments`) or temporarily reverse logical replication (`aws_pub` $\rightarrow$ `azure_sub`) until `pg_stat_replication` shows `0 bytes` lag.
3. **Restore Original Replication Direction:**
   - Pause writes briefly (`kubectl -n medcloud scale deployment medcloud-api medcloud-web --replicas=0` on EKS).
   - Drop any temporary reverse subscription on Azure, verify `medcloud_pub` is active on Azure, and run `ALTER SUBSCRIPTION medcloud_sub ENABLE;` on AWS RDS.
4. **Cut Traffic Back to Azure:**
   - Scale Azure AKS `medcloud-api` and `medcloud-web` back to `2` replicas and confirm `GET /healthz` returns `HTTP 200`.
   - Update DNS `A` record back to the Azure Load Balancer IP.
   - Scale AWS EKS `medcloud-api` and `medcloud-web` back down to the warm-standby baseline (`1` replica each, the HPA minimum).