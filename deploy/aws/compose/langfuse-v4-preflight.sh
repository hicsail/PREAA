#!/usr/bin/env bash
#
# langfuse-v4-preflight.sh — pre-flight ops for the Langfuse v3 -> v4 migration
# on the PREAA AWS staging box. Companion to LANGFUSE_V4_MIGRATION.md.
#
# Run from your laptop (AWS creds that can reach the box over SSM + EC2 snapshots).
# Every ClickHouse/Postgres password stays INSIDE its container — it is read from
# the container's own env at run time and never appears in a command, argument,
# SSM document, or output. The on-box work goes through SSM Run Command
# (AWS-RunShellScript), base64-wrapped so the SQL survives transport intact.
#
# Target (override via env): staging EC2 i-02b692ebe73d75f30, us-east-1.
#   PREAA_INSTANCE_ID=i-...    AWS_REGION=us-east-1
#
# Subcommands (run them ONE AT A TIME, deliberately — this is a one-way migration):
#   volumes          list the EBS volumes attached to the box            (read-only)
#   snapshot         EBS-snapshot every attached volume (PG + ClickHouse)
#   snapshot-status  show the state/progress of those snapshots          (read-only)
#   grants-show      SHOW GRANTS FOR clickhouse                          (read-only)
#   grants           apply the nine v4-migration ClickHouse GRANTs (idempotent)
#   quiesce          stop langfuse-web + langfuse-worker (optional, for a clean snap)
#
# Typical order: grants  ->  (optional) quiesce  ->  snapshot  ->  snapshot-status
# ->  wait for State=completed  ->  then the compose sync + STEP A/STEP B in the
# runbook. During the migration drive Langfuse with targeted `docker compose up -d`,
# NOT `systemctl restart` (that boots v4 unprepared — see the runbook danger window).
#
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
INSTANCE_ID="${PREAA_INSTANCE_ID:-i-02b692ebe73d75f30}"
SNAP_TAG="preaa-staging-pre-v4"

usage() {
  # Print the leading comment block (after the shebang, up to the first code line).
  awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
}

# Ship a local script to the box over SSM, wait for it to finish, print its output.
_ssm_run_file() {
  local script="$1" params cmd_id status
  params="$(mktemp)"
  printf '{"commands":["echo %s | base64 -d | bash"]}' \
    "$(base64 < "$script" | tr -d '\n')" > "$params"
  cmd_id="$(aws ssm send-command --region "$REGION" \
    --instance-ids "$INSTANCE_ID" \
    --document-name AWS-RunShellScript \
    --parameters "file://$params" \
    --query 'Command.CommandId' --output text)"
  rm -f "$params"
  echo "SSM command: $cmd_id" >&2
  while :; do
    status="$(aws ssm get-command-invocation --region "$REGION" \
      --command-id "$cmd_id" --instance-id "$INSTANCE_ID" \
      --query 'Status' --output text 2>/dev/null || echo Pending)"
    case "$status" in Success|Failed|Cancelled|TimedOut) break ;; esac
    sleep 3
  done
  aws ssm get-command-invocation --region "$REGION" \
    --command-id "$cmd_id" --instance-id "$INSTANCE_ID" \
    --query '{Status:Status,Out:StandardOutputContent,Err:StandardErrorContent}' \
    --output text
}

cmd_volumes() {
  aws ec2 describe-volumes --region "$REGION" \
    --filters "Name=attachment.instance-id,Values=$INSTANCE_ID" \
    --query 'Volumes[].{VolumeId:VolumeId,SizeGiB:Size,Device:Attachments[0].Device}' \
    --output table
}

cmd_snapshot() {
  # No ExcludeBootVolume: snapshot EVERY attached volume so the data disk
  # (Postgres + ClickHouse, both under /data) is captured whatever the layout.
  aws ec2 create-snapshots --region "$REGION" \
    --instance-specification "InstanceId=$INSTANCE_ID" \
    --description "PREAA staging pre-Langfuse-v4 $(date +%Y%m%d-%H%M)" \
    --tag-specifications \
      "ResourceType=snapshot,Tags=[{Key=Name,Value=$SNAP_TAG},{Key=purpose,Value=langfuse-v4-migration}]" \
    --query 'Snapshots[].{Vol:VolumeId,Snap:SnapshotId}' --output table
}

cmd_snapshot_status() {
  aws ec2 describe-snapshots --region "$REGION" \
    --filters "Name=tag:Name,Values=$SNAP_TAG" \
    --query 'Snapshots[].{Snap:SnapshotId,State:State,Progress:Progress,Started:StartTime}' \
    --output table
}

cmd_grants_show() {
  local tmp; tmp="$(mktemp)"
  cat > "$tmp" <<'REMOTE_EOF'
#!/usr/bin/env bash
set -euo pipefail
sudo docker exec preaa-clickhouse sh -c \
  'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --query "SHOW GRANTS FOR clickhouse"'
REMOTE_EOF
  _ssm_run_file "$tmp"; rm -f "$tmp"
}

cmd_grants() {
  local tmp; tmp="$(mktemp)"
  cat > "$tmp" <<'REMOTE_EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "=== grants for clickhouse (before) ==="
sudo docker exec preaa-clickhouse sh -c \
  'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --query "SHOW GRANTS FOR clickhouse"' || true
echo "=== applying v4 grants ==="
sudo docker exec -i preaa-clickhouse sh -c \
  'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --multiquery' <<'SQL'
GRANT DROP VIEW ON default.* TO clickhouse;
GRANT ALTER ADD COLUMN, ALTER MODIFY COLUMN, ALTER VIEW MODIFY QUERY ON default.* TO clickhouse;
GRANT ALTER ADD INDEX, ALTER DROP INDEX, ALTER MATERIALIZE INDEX ON default.* TO clickhouse;
GRANT SELECT(database, table, name, partition, partition_id, active, rows) ON system.parts TO clickhouse;
GRANT SELECT(database, table, is_done) ON system.mutations TO clickhouse;
GRANT SELECT(database, name, engine) ON system.tables TO clickhouse;
GRANT SELECT ON system.processes TO clickhouse;
GRANT SELECT ON system.query_log* TO clickhouse;
GRANT SYSTEM SYNC REPLICA, SYSTEM MERGES, ALTER SETTINGS ON default.observations_pid_tid_sorting TO clickhouse;
SQL
echo "=== grants for clickhouse (after) ==="
sudo docker exec preaa-clickhouse sh -c \
  'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --query "SHOW GRANTS FOR clickhouse"'
echo "=== done ==="
REMOTE_EOF
  _ssm_run_file "$tmp"; rm -f "$tmp"
}

cmd_quiesce() {
  local tmp; tmp="$(mktemp)"
  cat > "$tmp" <<'REMOTE_EOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/preaa
sudo docker compose --env-file stack.env stop langfuse-web langfuse-worker
echo "stopped langfuse-web + langfuse-worker (they return on v4 at STEP B)"
REMOTE_EOF
  _ssm_run_file "$tmp"; rm -f "$tmp"
}

case "${1:-}" in
  volumes)          cmd_volumes ;;
  snapshot)         cmd_snapshot ;;
  snapshot-status)  cmd_snapshot_status ;;
  grants-show)      cmd_grants_show ;;
  grants)           cmd_grants ;;
  quiesce)          cmd_quiesce ;;
  -h|--help|help|"") usage ;;
  *) echo "unknown subcommand: $1" >&2; echo >&2; usage; exit 1 ;;
esac
