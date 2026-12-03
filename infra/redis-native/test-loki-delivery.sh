#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf 'redis-loki-test: %s\n' "$1" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE=${REDIS_ENV_FILE:-$ROOT/.env}
if [[ $(id -u) -ne 0 ]]; then
  exec sudo env REDIS_ENV_FILE="$ENV_FILE" bash "$0" "$@"
fi
[[ $# -eq 0 ]] || die 'no arguments are accepted'
[[ -f "$ENV_FILE" && $(stat -c '%u:%a' "$ENV_FILE") == 0:600 ]] || die 'root-owned .env mode 0600 is required'
set -a
. "$ENV_FILE"
set +a

LOKI_PUSH_URL=${LOKI_PUSH_URL:-}
LOKI_TLS_CA_FILE=${LOKI_TLS_CA_FILE:-}
REDIS_ENVIRONMENT=${REDIS_ENVIRONMENT:-}
REDIS_HOST_LABEL=${REDIS_HOST_LABEL:-}
LOKI_CERT=/etc/pay-core/credentials/redis/loki-client/client.crt
LOKI_KEY=/etc/pay-core/credentials/redis/loki-client/client.key
ALLOY_BINARY=/usr/local/bin/pay-core-redis-alloy
ALLOY_CONFIG=/etc/pay-core/redis/monitoring/alloy-redis.alloy
TEST_UNIT=pay-core-redis-loki-redaction-test.service

[[ "$LOKI_PUSH_URL" == https://*"/loki/api/v1/push" ]] || die 'single-tenant Loki push URL is required'
[[ "$LOKI_TLS_CA_FILE" =~ ^/[A-Za-z0-9._/-]+$ && -r "$LOKI_TLS_CA_FILE" ]] || die 'Loki server CA bundle is missing'
[[ "$REDIS_ENVIRONMENT" =~ ^[A-Za-z0-9._-]{1,32}$ && "$REDIS_HOST_LABEL" =~ ^[A-Za-z0-9._-]{1,64}$ ]] ||
  die 'stable Redis environment and host labels are required'
[[ -x "$ALLOY_BINARY" && -r "$ALLOY_CONFIG" ]] || die 'deployed Alloy binary and Redis configuration are required'
[[ -r "$LOKI_CERT" && -r "$LOKI_KEY" ]] || die 'dedicated Loki client mTLS identity is missing'
command -v systemd-run >/dev/null 2>&1 || die 'systemd-run is required to exercise the journal pipeline'
command -v logger >/dev/null 2>&1 || die 'logger is required to write a test event to journald'
command -v flock >/dev/null 2>&1 || die 'flock is required to serialize the redaction test'
systemctl is-active --quiet redis-native.service || die 'redis-native.service must be active'
systemctl is-active --quiet pay-core-redis-alloy.service || die 'pay-core Redis Alloy service must be active'

LOKI_QUERY_URL=${LOKI_PUSH_URL%/loki/api/v1/push}/loki/api/v1/query_range
"$ALLOY_BINARY" validate --stability.level=generally-available "$ALLOY_CONFIG"
exec 9>/run/lock/pay-core-redis-loki-delivery.lock
flock -n 9 || die 'another Redis Loki delivery test is already running'
if systemctl is-active --quiet "$TEST_UNIT"; then
  die 'the transient redaction-test unit is already active'
fi
if systemctl is-failed --quiet "$TEST_UNIT"; then
  systemctl reset-failed "$TEST_UNIT"
fi

TEST_MARKER="redis-loki-test-$(openssl rand -hex 12)"
REDACTION_SENTINEL=$(openssl rand -hex 24)
TEST_MESSAGE="marker=$TEST_MARKER,password=$REDACTION_SENTINEL,token=$REDACTION_SENTINEL,authorization=Bearer $REDACTION_SENTINEL,url=redis://user:$REDACTION_SENTINEL@redis.invalid:6379,signature=https://example.invalid/object?X-Amz-Signature=$REDACTION_SENTINEL"
RESPONSE_FILE=$(mktemp /tmp/pay-core-redis-loki-query.XXXXXX)
cleanup() {
  local status=$?
  trap - EXIT
  if systemctl is-active --quiet "$TEST_UNIT"; then
    if ! systemctl stop "$TEST_UNIT"; then status=1; fi
  fi
  rm -f "$RESPONSE_FILE"
  exit "$status"
}
trap cleanup EXIT

systemd-run --unit="$TEST_UNIT" --wait --collect --quiet \
  /usr/bin/logger --tag pay-core_REDIS_LOKI_TEST -- "$TEST_MESSAGE"
NOW_NS=$(date -u +%s%N)
START_NS=$((NOW_NS - 300000000000))
END_NS=$((NOW_NS + 60000000000))
QUERY="{service=\"redis\",environment=\"$REDIS_ENVIRONMENT\",host=\"$REDIS_HOST_LABEL\",component=\"redaction-test\"} |= \"$TEST_MARKER\""
DELIVERY_CONFIRMED=0
for attempt in $(seq 1 30); do
  curl --fail --silent --show-error --max-time 10 \
    --cacert "$LOKI_TLS_CA_FILE" --cert "$LOKI_CERT" --key "$LOKI_KEY" \
    --get \
    --data-urlencode "query=$QUERY" \
    --data-urlencode "start=$START_NS" \
    --data-urlencode "end=$END_NS" \
    --data-urlencode "limit=10" \
    --output "$RESPONSE_FILE" "$LOKI_QUERY_URL" ||
    die 'Loki query failed; verify endpoint, TLS, and authorized read access'
  if REDIS_TEST_MARKER="$TEST_MARKER" REDACTION_SENTINEL="$REDACTION_SENTINEL" \
    python3 - "$RESPONSE_FILE" <<'PY'
import json
import os
import sys
from pathlib import Path

payload = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
if payload.get("status") != "success":
    raise SystemExit(2)
entries = [
    value[1]
    for stream in payload.get("data", {}).get("result", [])
    for value in stream.get("values", [])
]
matching = [entry for entry in entries if os.environ["REDIS_TEST_MARKER"] in entry]
if not matching:
    raise SystemExit(1)
message = matching[-1]
if os.environ["REDACTION_SENTINEL"] in message:
    raise SystemExit(2)
if not all(token in message for token in ("[REDACTED]", "[REDACTED_URI]", "[REDACTED_QUERY_PARAMETER]")):
    raise SystemExit(2)
PY
  then
    DELIVERY_CONFIRMED=1
    break
  else
    result=$?
    [[ "$result" == 1 ]] || die 'Loki returned the test entry without the required redaction'
  fi
  sleep 1
done
[[ "$DELIVERY_CONFIRMED" == 1 ]] || die 'the redaction test entry was not found in Loki within 30 seconds'
printf 'Loki accepted the Alloy journal pipeline test; secret sentinels were redacted and labels matched.\n'
