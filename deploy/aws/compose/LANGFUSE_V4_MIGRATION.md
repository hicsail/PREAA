# Langfuse v3 → v4 migration runbook (AWS staging)

This bundle was bumped from `langfuse/langfuse:3` to `:4`. **Langfuse v4 is a major,
one-way upgrade.** The v4 server runs ClickHouse schema migrations on first start;
after that a plain rollback to a v3 image fails (the v3 web container exits on a
schema-version mismatch). Roll it out deliberately, in the order below, with backups
taken first — **do not** let `systemctl restart preaa.service` be what first brings
Langfuse up on v4 (see the danger-window note).

The compose lands v4 in **STAGE 1 (legacy)**: v4 keeps v3 ingestion + read behavior
(shared `&langfuse-env` anchor), so LiteLLM's Langfuse callback and any app on an
older Langfuse SDK keep working while the schema migrates. You then advance through
STAGE 2 (dual) and STAGE 3 (events_only) deliberately.

Official guide: https://langfuse.com/self-hosting/upgrade/upgrade-guides/upgrade-v3-to-v4

## Environment facts (staging)
- Host: EC2 `i-02b692ebe73d75f30`, **us-east-1**, **SSM only** (no SSH). Run Command
  doc `AWS-RunShellScript`; base64-wrap multi-line commands.
- Stack: systemd `preaa.service` → `docker compose` in `/opt/preaa`. Run compose
  manually as `cd /opt/preaa && sudo docker compose --env-file stack.env <...>`.
- Containers: `preaa-clickhouse`, `preaa-langfuse-web`, `preaa-langfuse-worker`,
  `preaa-postgres`. Postgres superuser `psql`; Langfuse DB `langfuse`.
- ClickHouse: `CLICKHOUSE_USER=clickhouse`, `CLICKHOUSE_DB=default`, single-node
  (`CLICKHOUSE_CLUSTER_ENABLED=false` → skip the clustered grants).

## What changed in the compose
| Service | Before | After |
|---|---|---|
| `langfuse-web` / `langfuse-worker` | `:3` | `:4` |
| `clickhouse` | `clickhouse-server` (unpinned; box runs 26.7.1.1315) | `clickhouse-server:26.7.1.1315` (pin to the running version — no upgrade) |

Plus the STAGE 1 flags in the shared `&langfuse-env` anchor:
```yaml
LANGFUSE_MIGRATION_V4_WRITE_MODE: legacy
LANGFUSE_MIGRATION_V4_NATIVE_OTEL_BEHAVIOUR: dual_write
LANGFUSE_MIGRATION_V4_ALLOW_PREVIEW_OPT_IN: "false"
LANGFUSE_BACKGROUND_MIGRATION_V4_ENABLE_HISTORIC_BACKFILL: "false"
```
Postgres (`pgvector:pg16`) and Redis (`redis:7`) already satisfy v4 minimums and are
unchanged.

> **⚠️ Danger window.** Once the new compose is synced to `/opt/preaa`, any
> `systemctl restart preaa.service` (or a host reboot → `preaa.service` start) will
> `docker compose up -d` the whole stack and boot Langfuse v4 **without** the
> pre-flight below. So: **do the pre-flight and backups FIRST (while the box still
> runs the v3 compose), and during the migration drive Langfuse with targeted
> `docker compose up -d <svc>` — not `systemctl restart`.** The non-langfuse bumps
> (LiteLLM, n8n, Open WebUI) are independent and safe to roll whenever.

---

## Pre-flight (while the box still runs Langfuse v3)

> **Helper script.** `./langfuse-v4-preflight.sh` (this directory) wraps the backup,
> GRANT, and quiesce steps below for this box (`i-02b692ebe73d75f30`, us-east-1) over
> SSM, keeping the ClickHouse/Postgres passwords inside their containers. Subcommands:
> `volumes`, `snapshot`, `snapshot-status`, `grants-show`, `grants`, `quiesce` — run
> them one at a time. The manual commands are kept below so every step stays auditable.

### 1. Check background migrations (while on v3)
```bash
sudo docker exec preaa-postgres psql -U psql -d langfuse -c \
  "SELECT name, failed_at, failed_reason FROM background_migrations WHERE finished_at IS NULL;"
```
On this box (checked 2026-12-02) the only unfinished rows are the **dormant v4 steps**
seeded by the latest v3 image — `20260701_v4_step_1..5` (create root spans, rewrite
observations, the two event backfills, drop sorting tables), all with `failed_at =
NULL`. That is the expected v3 pre-upgrade state: they stay dormant while
`LANGFUSE_MIGRATION_V4_WRITE_MODE=legacy` and the backfill/drop flags are off
(STAGE 1), and run later under STAGE 2/3 control. **A blocker is any _non_-`v4_step`
row with `finished_at IS NULL`, or any row with a `failed_at`/`failed_reason`** —
those are stuck v3 migrations and must finish on v3 first, or the v4 migration can
delete rows that were never copied. The guide's literal "zero rows" check predates
these dormant entries; for belt-and-suspenders on a one-way migration, confirm in the
[Langfuse v4 discussion](https://github.com/orgs/langfuse/discussions/12518) before
STEP B. Do **not** hand-edit `finished_at` on these rows.

### 2. ClickHouse version — already satisfied
```bash
sudo docker exec preaa-clickhouse clickhouse-server --version
```
The box runs **26.7.1.1315** (checked 2026-12-02) — already well past v4's 25.12 floor.
The compose pins this exact running version (`26.7.1.1315`) purely for reproducibility,
so there is **no ClickHouse upgrade** here; STEP A just recreates the container on the
same version to apply the pin. (Do not pin a lower version — ClickHouse downgrades are
unsupported.)

### 3. Apply the ClickHouse GRANTs (user `clickhouse`, single-node)
Apply with `./langfuse-v4-preflight.sh grants` (it prints the grants before and
after), or paste this SQL into a `clickhouse-client` session on the box:
```sql
GRANT DROP VIEW ON default.* TO clickhouse;
GRANT ALTER ADD COLUMN, ALTER MODIFY COLUMN, ALTER VIEW MODIFY QUERY ON default.* TO clickhouse;
GRANT ALTER ADD INDEX, ALTER DROP INDEX, ALTER MATERIALIZE INDEX ON default.* TO clickhouse;
GRANT SELECT(database, table, name, partition, partition_id, active, rows) ON system.parts TO clickhouse;
GRANT SELECT(database, table, is_done) ON system.mutations TO clickhouse;
GRANT SELECT(database, name, engine) ON system.tables TO clickhouse;
GRANT SELECT ON system.processes TO clickhouse;
GRANT SELECT ON system.query_log* TO clickhouse;
GRANT SYSTEM SYNC REPLICA, SYSTEM MERGES, ALTER SETTINGS ON default.observations_pid_tid_sorting TO clickhouse;
-- single-node: the clustered grants (READ ON REMOTE, CLUSTER ON *.*) are NOT needed.
```
All nine grants go in this one pre-flight batch — the `observations_pid_tid_sorting`
grant included, even though that table doesn't exist until the v4 migration creates
it. ClickHouse records grants by name, so granting on a not-yet-existing table
succeeds; this matches the official guide, which applies every grant to
`CLICKHOUSE_USER` before the upgrade. The `system.query_log*` wildcard is likewise
valid grant syntax on this box's ClickHouse (26.7 supports wildcard grants).
Re-running the batch is harmless — the grants are idempotent.

### 4. Back up — immediately before the v4 boot
Run `./langfuse-v4-preflight.sh snapshot`, then `… snapshot-status` until every row
shows `State=completed`. It snapshots **every** attached volume, so PG + ClickHouse
both land in one call. By hand, snapshot **both** (EBS snapshot of the data volume is
simplest, or dump each):
- Postgres `langfuse` DB (`preaa-postgres`, volume `preaa-postgres-data`).
- ClickHouse (`preaa-clickhouse`, volume `preaa-clickhouse-data`).

If you will run the historic backfill in STAGE 2, also confirm **~3× current
ClickHouse data size** free on `/data`.

---

## Deploy the bundle

### Sync the new compose to the host (does NOT restart anything)
```bash
# from repo: deploy/aws/compose (after this PR merges to feat/aws-terraform)
BUCKET=$(cd ../terraform/envs/staging && terraform output -raw backups_bucket)
aws s3 sync . "s3://$BUCKET/compose" --delete --exclude '.git/*' --exclude 'stack.env'
# on the host (SSM) — NEVER --delete this direction:
sudo aws s3 sync "s3://$BUCKET/compose" /opt/preaa
```

### STEP A — apply the ClickHouse pin (Langfuse still on v3)
Same-version recreate (26.7.1.1315 → 26.7.1.1315); just brief ClickHouse downtime to
pick up the pinned tag. Not a version change.
```bash
cd /opt/preaa
sudo docker compose --env-file stack.env up -d clickhouse
sudo docker compose --env-file stack.env exec clickhouse clickhouse-server --version
```
Confirm healthy, then apply the GRANTs (pre-flight step 3) if not already done.

### STEP B — Langfuse v4 in legacy mode  ⚠️ point of no return (after backups)
```bash
cd /opt/preaa
sudo docker compose --env-file stack.env pull langfuse-web langfuse-worker
sudo docker compose --env-file stack.env up -d langfuse-worker langfuse-web
sudo docker compose --env-file stack.env logs -f langfuse-worker   # watch schema migrations
```
Verify: web UI loads with existing traces; new traces from LiteLLM / apps still
arrive (legacy ingestion intact); worker health `GET :3030/api/health`.

### STEP C — the other three (independent; back up n8n + open-webui volumes first)
```bash
cd /opt/preaa
sudo docker compose --env-file stack.env pull litellm n8n open-webui
sudo docker compose --env-file stack.env up -d litellm n8n open-webui
```
- n8n `2.47.5 → 2.49.9` and Open WebUI `main → v0.13.5` each run DB migrations on
  start — back up `preaa-n8n-data` and `preaa-open-webui-data` first.
- LiteLLM `v1.68.0-stable → v1.83.14-stable` — config-compatible, low risk.

---

## STAGE 2 — dual write (later, deliberate)
Only after STAGE 1 is healthy **and** producers speak v4: LiteLLM's Langfuse callback
needs Langfuse Python SDK **≥ 4.7.0** (or header `x-langfuse-ingestion-version: 4`);
app SDKs Python ≥ 4.7.0 / JS-TS ≥ 5.4.0. Then edit the `&langfuse-env` anchor:
```yaml
LANGFUSE_MIGRATION_V4_WRITE_MODE: dual
# after a few days of healthy dual write:
#   LANGFUSE_MIGRATION_V4_ALLOW_PREVIEW_OPT_IN: "true"
#   LANGFUSE_BACKGROUND_MIGRATION_V4_ENABLE_HISTORIC_BACKFILL: "true"
```
Re-sync to S3 → `/opt/preaa`, then `sudo docker compose --env-file stack.env up -d langfuse-worker langfuse-web`. Either run the backfill (needs ~3× disk) or keep
dual-writing for one full retention window and skip it.

## STAGE 3 — cut over to v4 defaults (events_only)  ⚠️ point of commitment
Once all producers are compatible (and backfill done, if chosen): remove the four
`LANGFUSE_MIGRATION_V4_*` / `LANGFUSE_BACKGROUND_MIGRATION_V4_*` lines from the anchor
so the services use v4 defaults (`events_only` / `direct`), re-sync, and
`up -d langfuse-worker langfuse-web`. After cutover, legacy ingestion endpoints
return `404` and incompatible SDKs are rejected. Optional cleanup:
`LANGFUSE_BACKGROUND_MIGRATION_V4_DROP_PID_TID_SORTING_TABLES: "true"` to free disk.

## Rollback
- **Before STEP B boot:** revert the compose change — nothing has migrated.
- **After STEP B, before STAGE 3:** restore the pre-upgrade PG + ClickHouse backups,
  or rewind the ClickHouse schema to version 37 with the `migrate` binary.
- **After STAGE 3 cutover:** restore from backup; data written since cutover is lost.

## References
- v3 → v4 self-hosted guide: https://langfuse.com/self-hosting/upgrade/upgrade-guides/upgrade-v3-to-v4
- Versions & compatibility (self-hosted v3 EOL 2027-01-31): https://langfuse.com/docs/compatibility
