#!/usr/bin/env bash
set -euo pipefail

die() {
  local message="PostgreSQL metrics collection failed: $1"
  printf '%s\n' "$message" >&2
  logger -p daemon.err -t pay-core-postgres-metrics -- "$message"
  exit 1
}
[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 6 ]] || die "expected PostgreSQL port, PgBouncer port, data directory, stanza, environment, and host"

PG_PORT=$1
PGB_PORT=$2
PG_DATA=$3
STANZA=$4
ENVIRONMENT=$5
HOST_LABEL=$6
[[ "$PG_PORT" =~ ^[0-9]+$ && "$PGB_PORT" =~ ^[0-9]+$ ]] || die "database ports must be numeric"
[[ "$ENVIRONMENT" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}$ ]] || die "environment label is invalid"
[[ "$HOST_LABEL" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ ]] || die "host label is invalid"
[[ "$STANZA" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}$ ]] || die "stanza label is invalid"
METRICS_DIR=/var/lib/node_exporter/textfile_collector
METRICS_FILE="$METRICS_DIR/postgres.prom"
install -d -o root -g root -m 0755 "$METRICS_DIR"
TEMP_FILE=$(mktemp "$METRICS_DIR/.postgres.XXXXXX")
trap 'rm -f -- "$TEMP_FILE"' EXIT

DISK_SIZE=$(df -B1 --output=size "$PG_DATA" | tail -n 1 | tr -d ' ')
DISK_AVAIL=$(df -B1 --output=avail "$PG_DATA" | tail -n 1 | tr -d ' ')
[[ "$DISK_SIZE" =~ ^[0-9]+$ && "$DISK_AVAIL" =~ ^[0-9]+$ && "$DISK_SIZE" -gt 0 ]] || die "cannot read PostgreSQL filesystem capacity"
DISK_USED=$(( DISK_SIZE - DISK_AVAIL ))
DISK_RATIO=$(awk -v used="$DISK_USED" -v size="$DISK_SIZE" 'BEGIN { printf "%.8f", used / size }')

PG_UP=0
PGB_UP=0
pg_isready -q -p "$PG_PORT" && PG_UP=1
systemctl is-active --quiet pgbouncer.service && PGB_UP=1
PG_STATS_OK=0
if [[ "$PG_UP" -eq 1 ]]; then
  if PG_STATS=$(runuser -u postgres -- psql -p "$PG_PORT" -X -v ON_ERROR_STOP=1 -A -t -F '|' -c "
    SELECT
      (SELECT count(*) FROM pg_stat_activity),
      current_setting('max_connections')::bigint,
      (SELECT count(*) FROM pg_stat_activity WHERE state = 'active'),
      COALESCE((SELECT sum(xact_commit) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      COALESCE((SELECT sum(xact_rollback) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      COALESCE((SELECT sum(deadlocks) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      COALESCE((SELECT sum(blks_hit) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      COALESCE((SELECT sum(blks_read) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      COALESCE((SELECT sum(temp_bytes) FROM pg_stat_database WHERE datname IS NOT NULL), 0),
      (SELECT count(*) FROM pg_locks),
      COALESCE((SELECT extract(epoch FROM clock_timestamp() - min(xact_start))::bigint FROM pg_stat_activity WHERE xact_start IS NOT NULL), 0);
  " 2>/dev/null); then
    IFS='|' read -r PG_CONNECTIONS PG_MAX_CONNECTIONS PG_ACTIVE_CONNECTIONS PG_COMMITS PG_ROLLBACKS PG_DEADLOCKS PG_BLOCKS_HIT PG_BLOCKS_READ PG_TEMP_BYTES PG_LOCKS PG_OLDEST_XACT_SECONDS <<< "$PG_STATS"
    PG_STATS_OK=1
    for metric_value in \
      "$PG_CONNECTIONS" "$PG_MAX_CONNECTIONS" "$PG_ACTIVE_CONNECTIONS" \
      "$PG_COMMITS" "$PG_ROLLBACKS" "$PG_DEADLOCKS" "$PG_BLOCKS_HIT" \
      "$PG_BLOCKS_READ" "$PG_TEMP_BYTES" "$PG_LOCKS" "$PG_OLDEST_XACT_SECONDS"; do
      if [[ ! "$metric_value" =~ ^[0-9]+$ ]]; then
        PG_STATS_OK=0
        break
      fi
    done
  fi
fi

file_epoch() {
  local file=$1
  [[ -f "$file" ]] && stat -c %Y "$file" || printf '0'
}
BACKUP_EPOCH=$(file_epoch /var/lib/pgbackrest/verification/last-backup-success)
RESTORE_EPOCH=$(file_epoch /var/lib/pgbackrest/verification/last-success)
CERT_EPOCH=0
for cert in /etc/postgresql/tls/current/pgbouncer-server.pem /etc/postgresql/tls/current/postgres-server.pem /etc/postgresql/tls/current/pgbouncer-client.pem; do
  [[ -r "$cert" ]] || continue
  cert_end=$(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2-)
  current=$(date -d "$cert_end" +%s 2>/dev/null || printf '0')
  if (( current > 0 && (CERT_EPOCH == 0 || current < CERT_EPOCH) )); then CERT_EPOCH=$current; fi
done

METRIC_LABELS="app=\"postgres\",service=\"postgres\",environment=\"$ENVIRONMENT\",host=\"$HOST_LABEL\",stanza=\"$STANZA\""
COLLECTION_SUCCESS=$PG_STATS_OK
if [[ "$PG_UP" -ne 1 ]]; then COLLECTION_SUCCESS=0; fi
COLLECTION_EPOCH=$(date +%s)

cat > "$TEMP_FILE" <<EOF
# HELP pay-core_postgres_metrics_collection_timestamp_seconds Time the local PostgreSQL metrics collection ran.
# TYPE pay-core_postgres_metrics_collection_timestamp_seconds gauge
pay-core_postgres_metrics_collection_timestamp_seconds{$METRIC_LABELS} $COLLECTION_EPOCH
# HELP pay-core_postgres_data_disk_used_ratio Fraction of the PostgreSQL data filesystem in use.
# TYPE pay-core_postgres_data_disk_used_ratio gauge
pay-core_postgres_data_disk_used_ratio{$METRIC_LABELS} $DISK_RATIO
# HELP pay-core_postgres_data_disk_used_bytes PostgreSQL data filesystem used bytes.
# TYPE pay-core_postgres_data_disk_used_bytes gauge
pay-core_postgres_data_disk_used_bytes{$METRIC_LABELS} $DISK_USED
# HELP pay-core_postgres_up Whether PostgreSQL accepts local connections.
# TYPE pay-core_postgres_up gauge
pay-core_postgres_up{$METRIC_LABELS} $PG_UP
# HELP pay-core_pgbouncer_up Whether PgBouncer systemd service is active.
# TYPE pay-core_pgbouncer_up gauge
pay-core_pgbouncer_up{$METRIC_LABELS} $PGB_UP
# HELP pay-core_postgres_metrics_collection_success Whether the PostgreSQL statistics query completed and parsed successfully.
# TYPE pay-core_postgres_metrics_collection_success gauge
pay-core_postgres_metrics_collection_success{$METRIC_LABELS} $COLLECTION_SUCCESS
# HELP pay-core_postgres_last_backup_success_timestamp_seconds Last successful backup time.
# TYPE pay-core_postgres_last_backup_success_timestamp_seconds gauge
pay-core_postgres_last_backup_success_timestamp_seconds{$METRIC_LABELS} $BACKUP_EPOCH
# HELP pay-core_postgres_last_restore_test_success_timestamp_seconds Last successful restore test time.
# TYPE pay-core_postgres_last_restore_test_success_timestamp_seconds gauge
pay-core_postgres_last_restore_test_success_timestamp_seconds{$METRIC_LABELS} $RESTORE_EPOCH
# HELP pay-core_postgres_tls_earliest_expiry_timestamp_seconds Earliest local PostgreSQL or PgBouncer certificate expiry.
# TYPE pay-core_postgres_tls_earliest_expiry_timestamp_seconds gauge
pay-core_postgres_tls_earliest_expiry_timestamp_seconds{$METRIC_LABELS} $CERT_EPOCH
EOF

if [[ "$PG_STATS_OK" -eq 1 ]]; then
  cat >> "$TEMP_FILE" <<EOF
# HELP pay-core_postgres_connections Current PostgreSQL connections.
# TYPE pay-core_postgres_connections gauge
pay-core_postgres_connections{$METRIC_LABELS} $PG_CONNECTIONS
# HELP pay-core_postgres_max_connections Configured PostgreSQL max_connections.
# TYPE pay-core_postgres_max_connections gauge
pay-core_postgres_max_connections{$METRIC_LABELS} $PG_MAX_CONNECTIONS
# HELP pay-core_postgres_active_connections Current active PostgreSQL sessions.
# TYPE pay-core_postgres_active_connections gauge
pay-core_postgres_active_connections{$METRIC_LABELS} $PG_ACTIVE_CONNECTIONS
# HELP pay-core_postgres_transactions_committed_total Committed PostgreSQL transactions.
# TYPE pay-core_postgres_transactions_committed_total counter
pay-core_postgres_transactions_committed_total{$METRIC_LABELS} $PG_COMMITS
# HELP pay-core_postgres_transactions_rolled_back_total Rolled back PostgreSQL transactions.
# TYPE pay-core_postgres_transactions_rolled_back_total counter
pay-core_postgres_transactions_rolled_back_total{$METRIC_LABELS} $PG_ROLLBACKS
# HELP pay-core_postgres_deadlocks_total PostgreSQL deadlocks.
# TYPE pay-core_postgres_deadlocks_total counter
pay-core_postgres_deadlocks_total{$METRIC_LABELS} $PG_DEADLOCKS
# HELP pay-core_postgres_blocks_hit_total PostgreSQL shared buffer block hits.
# TYPE pay-core_postgres_blocks_hit_total counter
pay-core_postgres_blocks_hit_total{$METRIC_LABELS} $PG_BLOCKS_HIT
# HELP pay-core_postgres_blocks_read_total PostgreSQL shared buffer blocks read from disk.
# TYPE pay-core_postgres_blocks_read_total counter
pay-core_postgres_blocks_read_total{$METRIC_LABELS} $PG_BLOCKS_READ
# HELP pay-core_postgres_temp_bytes_total PostgreSQL temporary bytes written.
# TYPE pay-core_postgres_temp_bytes_total counter
pay-core_postgres_temp_bytes_total{$METRIC_LABELS} $PG_TEMP_BYTES
# HELP pay-core_postgres_locks Current PostgreSQL locks.
# TYPE pay-core_postgres_locks gauge
pay-core_postgres_locks{$METRIC_LABELS} $PG_LOCKS
# HELP pay-core_postgres_oldest_transaction_seconds Age of the oldest open transaction.
# TYPE pay-core_postgres_oldest_transaction_seconds gauge
pay-core_postgres_oldest_transaction_seconds{$METRIC_LABELS} $PG_OLDEST_XACT_SECONDS
EOF
else
  printf 'PostgreSQL statistics query failed or returned invalid values; database statistics omitted.\n' >&2
fi

chown root:root "$TEMP_FILE"
chmod 0644 "$TEMP_FILE"
mv -f "$TEMP_FILE" "$METRICS_FILE"
trap - EXIT
[[ "$COLLECTION_SUCCESS" -eq 1 ]] || die "database statistics are unavailable; collection status was published"
