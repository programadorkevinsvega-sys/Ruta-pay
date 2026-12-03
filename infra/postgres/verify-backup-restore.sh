#!/usr/bin/env bash
set -euo pipefail

die() { printf 'backup restore verification failed: %s\n' "$1" >&2; exit 1; }
log() { printf '%s\n' "$1"; }

[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 3 ]] || die "expected PostgreSQL version, stanza, and production data directory"

PG_VERSION=$1
STANZA=$2
SOURCE_DATA=$3
PGBR=/usr/local/sbin/pgbackrest-with-runtime-secrets
RESTORE_ROOT=/var/lib/postgresql/restore-verification
LOCK_FILE=/run/lock/pgbackrest-restore-verification.lock
OVERHEAD_PERCENT=${RESTORE_TEST_OVERHEAD_PERCENT:-25}
PG_CREATE=$(command -v pg_createcluster) || die "pg_createcluster is missing"
PG_DROP=$(command -v pg_dropcluster) || die "pg_dropcluster is missing"
PG_CTL=$(command -v pg_ctlcluster) || die "pg_ctlcluster is missing"
PG_LS=$(command -v pg_lsclusters) || die "pg_lsclusters is missing"
PG_AMCHECK="/usr/lib/postgresql/$PG_VERSION/bin/pg_amcheck"
if [[ ! -x "$PG_AMCHECK" ]]; then
  PG_AMCHECK=$(command -v pg_amcheck) || die "pg_amcheck is missing"
fi

[[ -x "$PGBR" ]] || die "pgBackRest runtime wrapper is missing"
[[ -d "$SOURCE_DATA" ]] || die "production PostgreSQL data directory is missing"
[[ "$PG_VERSION" =~ ^[0-9]+$ ]] || die "PostgreSQL version is invalid"
[[ "$STANZA" =~ ^[a-zA-Z0-9_-]+$ ]] || die "stanza name is invalid"
[[ "$OVERHEAD_PERCENT" =~ ^[0-9]+$ ]] || die "restore-test overhead percentage is invalid"

exec 9>"$LOCK_FILE"
flock -n 9 || die "another restore verification is already running"

SOURCE_BYTES=$(du -s --block-size=1 "$SOURCE_DATA" | awk '{print $1}')
FREE_BYTES=$(df --output=avail -B1 "$SOURCE_DATA" | tail -n 1 | tr -d ' ')
REQUIRED_BYTES=$(( SOURCE_BYTES + SOURCE_BYTES * OVERHEAD_PERCENT / 100 ))
(( FREE_BYTES >= REQUIRED_BYTES )) || die "insufficient free space for an isolated restore"

mkdir -p "$RESTORE_ROOT"
chown root:postgres "$RESTORE_ROOT"
chmod 0750 "$RESTORE_ROOT"
CLUSTER="restorecheck$(date -u +%y%m%d%H%M%S)"
DATA_DIR="$RESTORE_ROOT/$CLUSTER"
PORT=55432
while ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)$PORT$"; do
  PORT=$(( PORT + 1 ))
  (( PORT <= 55532 )) || die "no free restore-test port is available"
done

CREATED=0
cleanup() {
  if [[ "$CREATED" -eq 1 ]]; then
    "$PG_CTL" "$PG_VERSION" "$CLUSTER" stop -- -m immediate >/dev/null 2>&1 || true
    "$PG_DROP" --stop "$PG_VERSION" "$CLUSTER" >/dev/null 2>&1 || true
    rm -rf -- "$DATA_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if "$PG_LS" -h | awk -v name="$CLUSTER" '$2 == name { found=1 } END { exit !found }'; then
  die "restore-test cluster name already exists"
fi
CREATED=1
"$PG_CREATE" "$PG_VERSION" "$CLUSTER" \
  --port "$PORT" \
  --datadir "$DATA_DIR" \
  --start-conf=manual >/dev/null
if "$PG_CTL" "$PG_VERSION" "$CLUSTER" status >/dev/null 2>&1; then
  "$PG_CTL" "$PG_VERSION" "$CLUSTER" stop >/dev/null || die "temporary cluster could not be stopped before restore"
fi

runuser -u postgres -- "$PGBR" \
  --config=/etc/pgbackrest/pgbackrest.conf \
  --stanza="$STANZA" \
  --pg1-path="$DATA_DIR" \
  --type=immediate \
  --target-action=promote \
  restore

AUTO_CONF="$DATA_DIR/postgresql.auto.conf"
[[ -f "$AUTO_CONF" ]] || die "restore did not create postgresql.auto.conf"
AUTO_CONF_TMP=$(mktemp "$DATA_DIR/.postgresql.auto.conf.XXXXXX")
awk '$1 != "restore_command" { print }' "$AUTO_CONF" > "$AUTO_CONF_TMP"
cat >> "$AUTO_CONF_TMP" <<EOF
restore_command = '$PGBR --config=/etc/pgbackrest/pgbackrest.conf --stanza=$STANZA --pg1-path="$DATA_DIR" archive-get %f "%p"'
EOF
chown postgres:postgres "$AUTO_CONF_TMP"
chmod 0600 "$AUTO_CONF_TMP"
mv -f -- "$AUTO_CONF_TMP" "$AUTO_CONF"

"$PG_CTL" "$PG_VERSION" "$CLUSTER" start >/dev/null
READY=0
for attempt in $(seq 1 300); do
  if pg_isready -q -h /var/run/postgresql -p "$PORT"; then
    READY=1
    break
  fi
  sleep 1
done
[[ "$READY" -eq 1 ]] || die "restored cluster did not become ready"

RECOVERY_STATE=t
for attempt in $(seq 1 300); do
  if RECOVERY_STATE=$(runuser -u postgres -- psql -h /var/run/postgresql -p "$PORT" \
    -d postgres -X -v ON_ERROR_STOP=1 -Atc 'SELECT pg_is_in_recovery()'); then
    [[ "$RECOVERY_STATE" == f ]] && break
  fi
  sleep 1
done
[[ "$RECOVERY_STATE" == f ]] || die "restored cluster did not complete recovery"

DATABASE_COUNT=$(runuser -u postgres -- psql -h /var/run/postgresql -p "$PORT" \
  -d postgres -X -v ON_ERROR_STOP=1 -Atc 'SELECT count(*) FROM pg_database')
(( DATABASE_COUNT >= 3 )) || die "restored cluster has an incomplete database catalog"

runuser -u postgres -- "$PG_AMCHECK" \
  --install-missing \
  --all \
  --host=/var/run/postgresql \
  --port="$PORT"

install -d -o root -g postgres -m 0750 /var/lib/pgbackrest/verification
date -u +%Y-%m-%dT%H:%M:%SZ > /var/lib/pgbackrest/verification/last-success
chown root:postgres /var/lib/pgbackrest/verification/last-success
chmod 0640 /var/lib/pgbackrest/verification/last-success
log "backup restore verification succeeded"
