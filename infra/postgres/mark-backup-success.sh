#!/usr/bin/env bash
set -euo pipefail

[[ $(id -u) -eq 0 || $(id -un) == postgres ]] || exit 1
install -d -o postgres -g postgres -m 0750 /var/lib/pgbackrest/verification
TEMP_FILE=$(mktemp /var/lib/pgbackrest/verification/.backup-success.XXXXXX)
trap 'rm -f "$TEMP_FILE"' EXIT
date -u +%Y-%m-%dT%H:%M:%SZ > "$TEMP_FILE"
chown postgres:postgres "$TEMP_FILE"
chmod 0640 "$TEMP_FILE"
mv -f "$TEMP_FILE" /var/lib/pgbackrest/verification/last-backup-success
trap - EXIT
