#!/usr/bin/env bash
set -euo pipefail

die() { printf 'redis-observability: %s\n' "$1" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE=${REDIS_ENV_FILE:-$ROOT/.env}
if [[ $(id -u) -ne 0 ]]; then
  exec sudo env REDIS_ENV_FILE="$ENV_FILE" bash "$0" "$@"
fi
[[ $# -eq 0 ]] || die 'no arguments are accepted'
systemctl is-active --quiet redis-native.service || die 'redis-native.service must be active before updating exporters'
[[ -f "$ENV_FILE" && $(stat -c '%u:%a' "$ENV_FILE") == 0:600 ]] || die 'root-owned .env mode 0600 is required'
set -a
. "$ENV_FILE"
set +a
REDIS_TAILSCALE_IP=${REDIS_TAILSCALE_IP:-}
REDIS_PRIVATE_IP=${REDIS_PRIVATE_IP:-}
REDIS_DNS_NAME=${REDIS_DNS_NAME:-}
REDIS_ACL_SECRET_ID=${REDIS_ACL_SECRET_ID:-}
REDIS_EXPORTER_BIND_ADDRESS=${REDIS_EXPORTER_BIND_ADDRESS:-$REDIS_TAILSCALE_IP}
REDIS_EXPORTER_PORT=${REDIS_EXPORTER_PORT:-9121}
CERT_DIR=/etc/pay-core/credentials/redis
CLIENT_CERT=$CERT_DIR/exporter-client/client.crt
CLIENT_KEY=$CERT_DIR/exporter-client/client.key
CA_BUNDLE=$CERT_DIR/ca-bundle.crt
[[ -x /usr/local/bin/aws_signing_helper && -r "$CERT_DIR/identity.crt" && -r "$CERT_DIR/identity.key" ]] ||
  die 'AWS Roles Anywhere helper and workload identity certificate/key are required'
[[ -n "$REDIS_TAILSCALE_IP" && -n "$REDIS_PRIVATE_IP" ]] || die 'Redis Tailscale and private addresses are required'
[[ "$REDIS_DNS_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die 'Redis DNS name is invalid'
[[ "$REDIS_EXPORTER_BIND_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$REDIS_EXPORTER_BIND_ADDRESS" != 0.0.0.0 ]] ||
  die 'exporter bind address must be a specific IPv4 address'
[[ "$REDIS_EXPORTER_PORT" =~ ^[0-9]+$ ]] && (( REDIS_EXPORTER_PORT >= 1024 && REDIS_EXPORTER_PORT <= 65535 )) ||
  die 'Redis exporter port is invalid'
[[ "$REDIS_ACL_SECRET_ID" =~ ^pay-core/staging/redis/[A-Za-z0-9._/-]+$ ]] || die 'Redis ACL secret id is invalid'
ip -4 -o address show | awk '{sub(/\/.*/,"",$4);print $4}' | grep -Fxq "$REDIS_EXPORTER_BIND_ADDRESS" ||
  die 'exporter bind address is not assigned to this host'
[[ -r "$CLIENT_CERT" && -r "$CLIENT_KEY" && -r "$CA_BUNDLE" ]] || die 'dedicated Redis exporter mTLS certificate, key and CA bundle are required'
[[ $(readlink -f "$CLIENT_CERT") != $(readlink -f "$CERT_DIR/identity.crt") && $(readlink -f "$CLIENT_KEY") != $(readlink -f "$CERT_DIR/identity.key") ]] ||
  die 'exporter mTLS identity must be separate from Roles Anywhere identity'
[[ $(readlink -f "$CLIENT_CERT") != $(readlink -f "$CERT_DIR/server.crt") && $(readlink -f "$CLIENT_KEY") != $(readlink -f "$CERT_DIR/server.key") ]] ||
  die 'exporter mTLS identity must be separate from Redis server identity'
openssl verify -purpose sslclient -CAfile "$CA_BUNDLE" "$CLIENT_CERT" >/dev/null ||
  die 'exporter client certificate chain or purpose is invalid'
openssl verify -purpose sslserver -CAfile "$CA_BUNDLE" "$CERT_DIR/server.crt" >/dev/null ||
  die 'Redis server certificate chain or purpose is invalid'
openssl x509 -in "$CERT_DIR/server.crt" -noout -checkhost "$REDIS_DNS_NAME" >/dev/null 2>&1 ||
  die 'Redis server DNS SAN does not match exporter endpoint'
openssl x509 -in "$CERT_DIR/server.crt" -noout -checkip "$REDIS_TAILSCALE_IP" >/dev/null 2>&1 ||
  die 'Redis server Tailscale IP SAN is missing'
openssl x509 -in "$CERT_DIR/server.crt" -noout -checkip "$REDIS_PRIVATE_IP" >/dev/null 2>&1 ||
  die 'Redis server private IP SAN is missing'
CLIENT_CERT_PUB=$(openssl x509 -in "$CLIENT_CERT" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
CLIENT_KEY_PUB=$(openssl pkey -in "$CLIENT_KEY" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
[[ -n "$CLIENT_CERT_PUB" && "$CLIENT_CERT_PUB" == "$CLIENT_KEY_PUB" ]] ||
  die 'exporter client certificate and key do not match'
export REDIS_ENV_FILE="$ENV_FILE"
exec "$ROOT/install-native.sh"
