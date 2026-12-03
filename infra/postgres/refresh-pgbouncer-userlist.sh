#!/usr/bin/env bash
set -euo pipefail

die() { printf 'PgBouncer authentication refresh failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 1 && "$1" =~ ^[0-9]+$ ]] || die "expected PostgreSQL port"
PG_PORT=$1

ROLE_FILE=/etc/pgbouncer/runtime-roles.txt
USERLIST=/etc/pgbouncer/userlist.txt
TEMP_FILE=$(mktemp /etc/pgbouncer/.userlist.XXXXXX)
trap 'rm -f "$TEMP_FILE"' EXIT

[[ -r "$ROLE_FILE" ]] || die "runtime role list is missing"
ROLE_SQL="'pgbouncer_admin'"
EXPECTED=1
while IFS= read -r role; do
  [[ -n "$role" ]] || continue
  [[ "$role" =~ ^[a-z_][a-z0-9_]*$ ]] || die "invalid role name in runtime role list"
  ROLE_SQL+=",'$role'"
  EXPECTED=$(( EXPECTED + 1 ))
done < "$ROLE_FILE"

runuser -u postgres -- psql -p "$PG_PORT" -X -v ON_ERROR_STOP=1 -At \
  -c "SELECT format('\"%s\" \"%s\"', rolname, rolpassword) FROM pg_authid WHERE rolname IN ($ROLE_SQL) AND rolpassword LIKE 'SCRAM-SHA-256\$%' ORDER BY 1" \
  > "$TEMP_FILE" || die "cannot read current PostgreSQL SCRAM verifiers"
FOUND=$(wc -l < "$TEMP_FILE")
[[ "$FOUND" -eq "$EXPECTED" ]] || die "one or more configured roles lack SCRAM credentials"

chown postgres:postgres "$TEMP_FILE"
chmod 0640 "$TEMP_FILE"
mv -f "$TEMP_FILE" "$USERLIST"
trap - EXIT
if systemctl is-active --quiet pgbouncer.service; then
  systemctl kill --signal=HUP --kill-who=main pgbouncer.service
fi
