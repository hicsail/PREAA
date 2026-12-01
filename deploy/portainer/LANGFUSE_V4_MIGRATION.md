# Langfuse v3 → v4 migration runbook (staging / `deploy/portainer`)

This stack was bumped from `langfuse/langfuse:3` to `:4`. **Langfuse v4 is a major,
one-way upgrade.** The v4 server runs ClickHouse schema migrations on first start;
after that a plain rollback to a v3 image fails (the v3 web container exits on a
schema-version mismatch). Do **not** run a blanket `docker compose up -d` to roll
this out — deploy service-by-service, in the order below, with backups taken first.

The compose file lands v4 in **STAGE 1 (legacy)**: v4 keeps v3 ingestion + read
behavior, so existing producers (LiteLLM's Langfuse callback and any app on an older
Langfuse SDK) keep working while the schema migrates. You then advance through
STAGE 2 (dual) and STAGE 3 (events_only) deliberately.

Official guide: https://langfuse.com/self-hosting/upgrade/upgrade-guides/upgrade-v3-to-v4

---

## What changed in the compose

| Service | Before | After |
|---|---|---|
| `langfuse-web` | `langfuse/langfuse:3` | `langfuse/langfuse:4` |
| `langfuse-worker` | `langfuse/langfuse-worker:3` | `langfuse/langfuse-worker:4` |
| `clickhouse` | `clickhouse/clickhouse-server` (unpinned) | `clickhouse/clickhouse-server:26.3.62.3` |

Plus the `x-langfuse-v4-migration` anchor (applied to both langfuse services), set to
the STAGE 1 values:

```yaml
LANGFUSE_MIGRATION_V4_WRITE_MODE: legacy
LANGFUSE_MIGRATION_V4_NATIVE_OTEL_BEHAVIOUR: dual_write
LANGFUSE_MIGRATION_V4_ALLOW_PREVIEW_OPT_IN: "false"
LANGFUSE_BACKGROUND_MIGRATION_V4_ENABLE_HISTORIC_BACKFILL: "false"
```

Postgres (`pgvector/pgvector:pg16`) and Redis (`redis:7`) already satisfy v4 minimums
(PG ≥ 15, Redis ≥ 7.0) and are unchanged.

---

## Pre-flight (do all of this BEFORE touching the langfuse containers)

### 1. Confirm all v3 background migrations have finished

Run against the **langfuse** Postgres database. This **must return zero rows** — if a
row has `finished_at IS NULL`, the v4 schema migration can permanently delete data
that was never copied to ClickHouse.

```sql
SELECT name, failed_at, failed_reason
FROM background_migrations
WHERE finished_at IS NULL;
```

(Or check **Settings → Background Migrations** in the Langfuse UI while still on v3.)
If anything is unfinished, let it complete on v3 before proceeding.

### 2. Upgrade ClickHouse first (still on Langfuse v3)

v4 requires ClickHouse **≥ 25.12** (lightweight updates, JSON type, full-text search).
The compose now pins `26.3.62.3` (the version Langfuse's own v4 reference compose
uses). Recreate **only** ClickHouse so langfuse stays on its running v3 containers:

```bash
docker compose pull clickhouse
docker compose up -d clickhouse
docker compose exec clickhouse clickhouse-client --query "SELECT version()"
```

### 3. Apply the ClickHouse GRANTs

v4 migrations and background jobs fail with `Not enough privileges` without these.
Replace `'user'` with the account Langfuse connects as (your `CLICKHOUSE_USER` in
`stack.env`, typically `default`):

```sql
GRANT DROP VIEW ON default.* TO 'user';
GRANT ALTER ADD COLUMN, ALTER MODIFY COLUMN, ALTER VIEW MODIFY QUERY ON default.* TO 'user';
GRANT ALTER ADD INDEX, ALTER DROP INDEX, ALTER MATERIALIZE INDEX ON default.* TO 'user';
GRANT SELECT(database, table, name, partition, partition_id, active, rows) ON system.parts TO 'user';
GRANT SELECT(database, table, is_done) ON system.mutations TO 'user';
GRANT SELECT(database, name, engine) ON system.tables TO 'user';
GRANT SELECT ON system.processes TO 'user';
GRANT SELECT ON system.query_log* TO 'user';
GRANT SYSTEM SYNC REPLICA, SYSTEM MERGES, ALTER SETTINGS ON default.observations_pid_tid_sorting TO 'user';
-- clustered deployments only (not us — single-node):
-- GRANT READ ON REMOTE TO 'user';
-- GRANT CLUSTER ON *.* TO 'user';
```

### 4. Back up — immediately before the v4 server upgrade

This is the rollback path. Snapshot **both**:

- **Postgres** (`portainer-postgres-data`) — `pg_dump` of the langfuse DB, or EBS snapshot.
- **ClickHouse** (`portainer-langfuse-clickhouse-data`) — `BACKUP`/`clickhouse-backup`, or EBS snapshot.

If you plan to run the historic backfill later (STAGE 2), also confirm **~3× the
current ClickHouse data volume** in free disk.

---

## STAGE 1 — deploy v4 in legacy mode  ⚠️ point of no return

The compose is already set for this stage. Recreate only the langfuse services:

```bash
docker compose pull langfuse-web langfuse-worker
docker compose up -d langfuse-web langfuse-worker
docker compose logs -f langfuse-worker   # watch schema migrations run
```

Verify:
- Web UI loads and existing traces are visible.
- New traces from LiteLLM / the apps still arrive (legacy ingestion is intact).
- Worker health: `GET http://<host>:3030/api/health`.

> After this boot, rollback to v3 requires rewinding the ClickHouse schema to version
> 37 with the `migrate` binary, or restoring the pre-upgrade backup. Don't skip step 4.

---

## STAGE 2 — switch to dual write

Only after STAGE 1 is healthy. First upgrade the **consumers** so they speak v4:

- **LiteLLM Langfuse callback** — the main trace producer. Its bundled Langfuse SDK
  must be Python **≥ 4.7.0**, or send header `x-langfuse-ingestion-version: 4`.
  (LiteLLM here is `v1.83.14-stable` — confirm its langfuse SDK version, or keep
  STAGE 1/legacy accepting older SDKs until it's upgraded.)
- Any app code using the Langfuse SDK directly: Python ≥ 4.7.0 / JS-TS ≥ 5.4.0.
- API consumers, trace-level evaluators, and export sources → v4 equivalents.

Then edit the `x-langfuse-v4-migration` anchor in `docker-compose.yml`:

```yaml
LANGFUSE_MIGRATION_V4_WRITE_MODE: dual
# after a few days of healthy dual write:
#   LANGFUSE_MIGRATION_V4_ALLOW_PREVIEW_OPT_IN: "true"
#   LANGFUSE_BACKGROUND_MIGRATION_V4_ENABLE_HISTORIC_BACKFILL: "true"
```

```bash
docker compose up -d langfuse-web langfuse-worker
```

Confirm data from compatible SDKs appears under the v4 read paths. For historic data,
either run the backfill (needs the ~3× disk headroom) or keep dual-writing for one full
data-retention window and skip the backfill.

---

## STAGE 3 — cut over to v4 defaults (events_only)  ⚠️ point of commitment

Only once all producers are on compatible SDKs and (if backfilling) the backfill is
done. Remove the migration overrides — delete the `x-langfuse-v4-migration` anchor and
its `<<: *langfuse-v4-migration` references so the services use v4 defaults
(`events_only` / `direct`). Redeploy:

```bash
docker compose up -d langfuse-web langfuse-worker
```

After cutover, legacy ingestion endpoints return `404` and incompatible SDKs are
rejected. Rolling back after this misses data written since the switch.

Optional cleanup once settled: set
`LANGFUSE_BACKGROUND_MIGRATION_V4_DROP_PID_TID_SORTING_TABLES: "true"` to free disk,
and truncate the old `traces` / `observations` ClickHouse tables if no longer needed.

---

## Rollback summary

- **Before STAGE 1 boot:** just revert the compose change — nothing has migrated.
- **After STAGE 1 boot, before STAGE 3:** restore the pre-upgrade PG + ClickHouse
  backups (step 4), or rewind the ClickHouse schema to v37 with the `migrate` binary.
- **After STAGE 3 cutover:** restore from backup; data written since cutover is lost.

## References
- v3 → v4 self-hosted guide: https://langfuse.com/self-hosting/upgrade/upgrade-guides/upgrade-v3-to-v4
- Versions & compatibility (v3 EOL 2027-01-31): https://langfuse.com/docs/compatibility
