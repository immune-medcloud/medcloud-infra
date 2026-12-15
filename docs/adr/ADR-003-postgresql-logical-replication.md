# ADR-003: Cross-Cloud Database Continuity via PostgreSQL 16 Logical Replication

- **Status:** Accepted
- **Date:** 2026-12-15
- **Authors:** MedCloud Platform Team

## Context
To survive a primary cloud failure without losing confirmed patient bookings ($\text{RPO} < 1\text{s}$), database state must replicate continuously from Azure (`spaincentral`) to AWS (`eu-south-2`). Block-level physical storage replication is proprietary to each cloud vendor and cannot replicate between Azure Database for PostgreSQL Flexible Server and Amazon RDS.

## Decision
We standardized on **PostgreSQL 16 native Logical Replication** over TLS (`sslmode=require`, TCP port `5432`):
- **Publisher (Azure Primary):** Configured `wal_level = logical` and created `PUBLICATION medcloud_pub FOR TABLE appointments;`.
- **Subscriber (AWS Standby):** Configured `rds.logical_replication = 1` in the RDS parameter group and created `SUBSCRIPTION medcloud_sub` streaming row-level WAL changes continuously in read-only standby mode.
- **Automated Promotion (`dr-failover.yml`):** During failover, the pipeline fences Azure (`default_transaction_read_only = on`), executes `ALTER SUBSCRIPTION medcloud_sub DISABLE;` on AWS RDS, and advances `appointments_id_seq` via `setval()` to `MAX(id) + 1`.

## Alternatives Considered
- **External CDC Middleware (Debezium + Kafka):** Introduces multiple stateful broker/connect pods and higher memory overhead unsuitable for single-node clusters.
- **Scheduled `pg_dump` / S3 Snapshot Restores:** Produces unacceptable data loss windows ($\text{RPO} \ge 15\text{–}60\text{ minutes}$) for clinical appointments.

## Consequences
- **Positive:** Sub-second data loss window ($\text{RPO} < 1\text{s}$), no third-party middleware licensing or compute overhead, and portability to any PostgreSQL 16+ target (cloud or on-premises).
- **Trade-off:** Native PostgreSQL logical replication does not replicate DDL schema changes or sequence counters automatically; schema migrations must be applied to both clusters, and sequences must be explicitly synchronized during failover promotion.