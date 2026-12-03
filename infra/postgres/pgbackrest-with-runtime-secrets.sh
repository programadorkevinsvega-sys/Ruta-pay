#!/usr/bin/env bash
set -euo pipefail

PGBACKREST_BIN=/usr/bin/pgbackrest
CIPHER_FILE=/run/pgbackrest/cipher-pass

[[ -x "$PGBACKREST_BIN" ]] || { printf 'pgBackRest binary is missing\n' >&2; exit 1; }
[[ -r "$CIPHER_FILE" ]] || { printf 'pgBackRest cipher secret is unavailable\n' >&2; exit 1; }
PGBACKREST_REPO1_CIPHER_PASS=$(<"$CIPHER_FILE")
[[ -n "$PGBACKREST_REPO1_CIPHER_PASS" ]] || { printf 'pgBackRest cipher secret is empty\n' >&2; exit 1; }
export PGBACKREST_REPO1_CIPHER_PASS
exec "$PGBACKREST_BIN" "$@"
