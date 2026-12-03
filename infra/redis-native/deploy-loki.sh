#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf 'redis-loki: %s\n' "$1" >&2; exit 1; }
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
CERT_DIR=/etc/pay-core/credentials/redis
LOKI_CERT=$CERT_DIR/loki-client/client.crt
LOKI_KEY=$CERT_DIR/loki-client/client.key
ALLOY_USER=pay-core-redis-alloy
ALLOY_GROUP=pay-core-redis-alloy
ALLOY_CONFIG_DIR=/etc/pay-core/redis/monitoring
ALLOY_CONFIG=$ALLOY_CONFIG_DIR/alloy-redis.alloy
ALLOY_ENV=$ALLOY_CONFIG_DIR/alloy.env
ALLOY_SERVICE=/etc/systemd/system/pay-core-redis-alloy.service
ALLOY_BINARY=/usr/local/bin/pay-core-redis-alloy
ALLOY_VERSION=1.22.0
LOKI_CLIENT_DNS_NAME=redis-loki-client

[[ "$LOKI_TLS_CA_FILE" =~ ^/[A-Za-z0-9._/-]+$ && -r "$LOKI_TLS_CA_FILE" ]] ||
  die 'LOKI_TLS_CA_FILE must be a readable absolute path to the Loki server CA bundle'
[[ "$REDIS_ENVIRONMENT" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die 'REDIS_ENVIRONMENT must be a stable low-cardinality label'
[[ "$REDIS_HOST_LABEL" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die 'REDIS_HOST_LABEL must be a stable host label'
LOKI_PUSH_URL="$LOKI_PUSH_URL" python3 - <<'PY'
import os
import re
from urllib.parse import urlsplit

url = os.environ["LOKI_PUSH_URL"]
try:
    parsed = urlsplit(url)
    port = parsed.port
except ValueError as error:
    raise SystemExit(f"invalid LOKI_PUSH_URL: {error}")
if (
    parsed.scheme != "https"
    or not parsed.hostname
    or not re.fullmatch(r"[A-Za-z0-9.-]+", parsed.hostname)
    or parsed.username is not None
    or parsed.password is not None
    or parsed.query
    or parsed.fragment
    or not re.fullmatch(r"/[A-Za-z0-9._~/-]*?/loki/api/v1/push", parsed.path)
    or (port is not None and not 1 <= port <= 65535)
):
    raise SystemExit("LOKI_PUSH_URL must be an HTTPS Loki push URL without credentials, query, or fragment")
PY

[[ -f "$LOKI_CERT" && ! -L "$LOKI_CERT" && -r "$LOKI_CERT" ]] || die "dedicated Loki client certificate is missing: $LOKI_CERT"
[[ -f "$LOKI_KEY" && ! -L "$LOKI_KEY" && -r "$LOKI_KEY" ]] || die "dedicated Loki client key is missing: $LOKI_KEY"
[[ $(stat -c '%u' "$LOKI_KEY") == 0 && $(stat -c '%a' "$LOKI_KEY") == 600 ]] ||
  die 'Loki client private key must be root-owned with mode 0600 before deployment'
openssl verify -purpose sslclient -CAfile "$CERT_DIR/ca-bundle.crt" "$LOKI_CERT" >/dev/null ||
  die 'Loki client certificate chain or TLS client purpose is invalid'
openssl x509 -in "$LOKI_CERT" -noout -checkhost "$LOKI_CLIENT_DNS_NAME" >/dev/null 2>&1 ||
  die "Loki client certificate DNS SAN must include $LOKI_CLIENT_DNS_NAME"
openssl x509 -in "$LOKI_CERT" -noout -ext subjectAltName |
  grep -Eq "DNS:${LOKI_CLIENT_DNS_NAME}([,[:space:]]|$)" ||
  die "Loki client certificate must contain the DNS SAN $LOKI_CLIENT_DNS_NAME"
openssl x509 -in "$LOKI_CERT" -noout -checkend 0 >/dev/null ||
  die 'Loki client certificate is expired'
LOKI_CERT_PUBLIC_KEY=$(openssl x509 -in "$LOKI_CERT" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
LOKI_PRIVATE_KEY_PUBLIC_KEY=$(openssl pkey -in "$LOKI_KEY" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
[[ -n "$LOKI_CERT_PUBLIC_KEY" && "$LOKI_CERT_PUBLIC_KEY" == "$LOKI_PRIVATE_KEY_PUBLIC_KEY" ]] ||
  die 'Loki client certificate and private key do not match'
for identity in \
  "$CERT_DIR/identity.crt" \
  "$CERT_DIR/identity.key" \
  "$CERT_DIR/server.crt" \
  "$CERT_DIR/server.key" \
  "$CERT_DIR/exporter-client/client.crt" \
  "$CERT_DIR/exporter-client/client.key" \
  "$CERT_DIR/metrics/redis-exporter.crt" \
  "$CERT_DIR/metrics/redis-exporter.key" \
  "$CERT_DIR/metrics/node-exporter.crt" \
  "$CERT_DIR/metrics/node-exporter.key" \
  "$CERT_DIR/metrics/process-exporter.crt" \
  "$CERT_DIR/metrics/process-exporter.key"; do
  [[ ! -e "$identity" || $(readlink -f "$LOKI_CERT") != "$(readlink -f "$identity")" ]] ||
    die 'Loki certificate must be distinct from every Redis, exporter, and AWS identity'
  [[ ! -e "$identity" || $(readlink -f "$LOKI_KEY") != "$(readlink -f "$identity")" ]] ||
    die 'Loki private key must be distinct from every Redis, exporter, and AWS identity'
done
systemctl is-active --quiet redis-native.service || die 'redis-native.service must be active on this host'
command -v curl >/dev/null 2>&1 || die 'curl is required to download and validate Alloy'
command -v dpkg-deb >/dev/null 2>&1 || die 'dpkg-deb is required to extract the pinned Alloy release'
command -v systemd-analyze >/dev/null 2>&1 || die 'systemd-analyze is required to validate the Alloy service'
command -v step >/dev/null 2>&1 || die 'step CLI is required by the existing Redis certificate renewal timer'
. /etc/os-release
[[ ${ID:-} == ubuntu || ${ID:-} == debian ]] || die 'Ubuntu or Debian is required'

case "$(uname -m)" in
  x86_64)
    ALLOY_ARCH=amd64
    ALLOY_SHA256=29ca37327c02e30ff7cc3a1e0ff3779217f26092a1adc29ff4738f6a9e4370e3
    ;;
  aarch64)
    ALLOY_ARCH=arm64
    ALLOY_SHA256=860933dcdf9535b7b4503e92ae15722668e45c252be8f095a7ad1ae61fff5b8a
    ;;
  *) die "unsupported architecture: $(uname -m); supported architectures are x86_64 and aarch64" ;;
esac

WORK_DIR=$(mktemp -d /tmp/pay-core-redis-loki.XXXXXX)
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT
ALLOY_PACKAGE="alloy-${ALLOY_VERSION}-1.${ALLOY_ARCH}.deb"
curl --fail --silent --show-error --location \
  "https://github.com/grafana/alloy/releases/download/v${ALLOY_VERSION}/${ALLOY_PACKAGE}" \
  --output "$WORK_DIR/$ALLOY_PACKAGE"
printf '%s  %s\n' "$ALLOY_SHA256" "$WORK_DIR/$ALLOY_PACKAGE" | sha256sum --check --status ||
  die 'Grafana Alloy release package checksum verification failed'
dpkg-deb -x "$WORK_DIR/$ALLOY_PACKAGE" "$WORK_DIR/package"
ALLOY_SOURCE=$WORK_DIR/package/usr/bin/alloy
[[ -x "$ALLOY_SOURCE" ]] || die 'the verified Alloy package does not contain /usr/bin/alloy'
env \
  LOKI_PUSH_URL="$LOKI_PUSH_URL" \
  LOKI_TLS_CA_FILE="$LOKI_TLS_CA_FILE" \
  REDIS_ENVIRONMENT="$REDIS_ENVIRONMENT" \
  REDIS_HOST_LABEL="$REDIS_HOST_LABEL" \
  "$ALLOY_SOURCE" validate --stability.level=generally-available "$ROOT/alloy-redis.alloy.tmpl"

getent group "$ALLOY_GROUP" >/dev/null || groupadd --system "$ALLOY_GROUP"
if ! getent passwd "$ALLOY_USER" >/dev/null; then
  useradd --system --gid "$ALLOY_GROUP" --home-dir /var/lib/pay-core-redis-alloy --shell /usr/sbin/nologin "$ALLOY_USER"
fi
[[ $(id -gn "$ALLOY_USER") == "$ALLOY_GROUP" ]] || die "unexpected primary group for $ALLOY_USER"

install -d -o root -g "$ALLOY_GROUP" -m 0750 "$CERT_DIR/loki-client"
if [[ ! -d "$ALLOY_CONFIG_DIR" ]]; then
  install -d -o root -g root -m 0711 "$ALLOY_CONFIG_DIR"
fi
chown root:"$ALLOY_GROUP" "$LOKI_CERT" "$LOKI_KEY"
chmod 0640 "$LOKI_CERT" "$LOKI_KEY"
install -o root -g "$ALLOY_GROUP" -m 0640 "$ROOT/alloy-redis.alloy.tmpl" "$ALLOY_CONFIG"
install -o root -g "$ALLOY_GROUP" -m 0640 "$ROOT/pay-core-redis-alloy.service" "$ALLOY_SERVICE"
printf 'LOKI_PUSH_URL=%s\nLOKI_TLS_CA_FILE=%s\nREDIS_ENVIRONMENT=%s\nREDIS_HOST_LABEL=%s\n' \
  "$LOKI_PUSH_URL" "$LOKI_TLS_CA_FILE" "$REDIS_ENVIRONMENT" "$REDIS_HOST_LABEL" > "$WORK_DIR/alloy.env"
install -o root -g "$ALLOY_GROUP" -m 0640 "$WORK_DIR/alloy.env" "$ALLOY_ENV"
install -o root -g root -m 0755 "$ALLOY_SOURCE" "$WORK_DIR/pay-core-redis-alloy"
install -o root -g root -m 0755 "$WORK_DIR/pay-core-redis-alloy" "$ALLOY_BINARY"
systemd-analyze verify "$ALLOY_SERVICE"
"$ALLOY_BINARY" validate --stability.level=generally-available "$ALLOY_CONFIG"
systemctl daemon-reload
systemctl enable --now pay-core-redis-alloy.service
systemctl is-active --quiet pay-core-redis-alloy.service || die 'pay-core Redis Alloy service failed to start'
printf 'pay-core Redis Alloy %s is active; Loki delivery is limited to the configured Redis journal units.\n' "$ALLOY_VERSION"
