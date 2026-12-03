#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf 'redis-native: %s\n' "$1" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE=${REDIS_ENV_FILE:-$ROOT/.env}
[[ $(id -u) -eq 0 ]] || exec sudo env REDIS_ENV_FILE="$ENV_FILE" bash "$0" "$@"
[[ $# -eq 0 ]] || die 'no arguments are accepted'
[[ -f "$ENV_FILE" && $(stat -c '%u:%a' "$ENV_FILE") == 0:600 ]] || die 'root-owned .env mode 0600 is required'
set -a; . "$ENV_FILE"; set +a
REDIS_TAILSCALE_IP=${REDIS_TAILSCALE_IP:-100.83.115.18}
REDIS_PRIVATE_IP=${REDIS_PRIVATE_IP:-10.0.12.19}
REDIS_DNS_NAME=${REDIS_DNS_NAME:-redis.tail4eafc5.ts.net}
REDIS_ACL_SECRET_ID=${REDIS_ACL_SECRET_ID:-pay-core/staging/redis/acl}
REDIS_EXPORTER_BIND_ADDRESS=${REDIS_EXPORTER_BIND_ADDRESS:-$REDIS_TAILSCALE_IP}
REDIS_EXPORTER_PORT=${REDIS_EXPORTER_PORT:-9121}
REDIS_NODE_EXPORTER_PORT=${REDIS_NODE_EXPORTER_PORT:-9100}
REDIS_PROCESS_EXPORTER_PORT=${REDIS_PROCESS_EXPORTER_PORT:-9256}
REDIS_ENVIRONMENT=${REDIS_ENVIRONMENT:-}
REDIS_HOST_LABEL=${REDIS_HOST_LABEL:-}
REDIS_PROMETHEUS_CA_FILE=${REDIS_PROMETHEUS_CA_FILE:-}
REDIS_PROMETHEUS_SERVER_NAME=${REDIS_PROMETHEUS_SERVER_NAME:-$REDIS_DNS_NAME}
REDIS_METRICS_AUTH_DIR=/etc/pay-core/credentials/redis/metrics-auth
REDIS_EXPORTER_AUTH_FILE=$REDIS_METRICS_AUTH_DIR/redis-exporter-auth.env
REDIS_NODE_EXPORTER_AUTH_FILE=$REDIS_METRICS_AUTH_DIR/node-exporter-auth.env
REDIS_PROCESS_EXPORTER_AUTH_FILE=$REDIS_METRICS_AUTH_DIR/process-exporter-auth.env
METRICS_CERT_DIR=/etc/pay-core/credentials/redis/metrics
REDIS_EXPORTER_CERT=$METRICS_CERT_DIR/redis-exporter.crt
REDIS_EXPORTER_KEY=$METRICS_CERT_DIR/redis-exporter.key
REDIS_NODE_EXPORTER_CERT=$METRICS_CERT_DIR/node-exporter.crt
REDIS_NODE_EXPORTER_KEY=$METRICS_CERT_DIR/node-exporter.key
REDIS_PROCESS_EXPORTER_CERT=$METRICS_CERT_DIR/process-exporter.crt
REDIS_PROCESS_EXPORTER_KEY=$METRICS_CERT_DIR/process-exporter.key
NATIVE_ACTIVE=0
[[ -x /usr/local/bin/aws_signing_helper && -r /etc/pay-core/credentials/redis/server.key ]] || die 'Roles Anywhere helper and Redis TLS key must exist'
command -v step >/dev/null 2>&1 || die 'step CLI is required for automatic certificate renewal'
[[ -r /etc/pay-core/credentials/redis/server.crt && -r /etc/pay-core/credentials/redis/ca-bundle.crt ]] || die 'Redis server certificate and CA bundle are required'
[[ -n "$REDIS_ENVIRONMENT" && "$REDIS_ENVIRONMENT" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die 'REDIS_ENVIRONMENT must be a stable low-cardinality label'
[[ -n "$REDIS_HOST_LABEL" && "$REDIS_HOST_LABEL" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die 'REDIS_HOST_LABEL must be a stable host label'
[[ "$REDIS_PROMETHEUS_CA_FILE" =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'REDIS_PROMETHEUS_CA_FILE must be the CA path on the Prometheus server'
[[ "$REDIS_PROMETHEUS_SERVER_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die 'REDIS_PROMETHEUS_SERVER_NAME is invalid'
for password_file in \
  "${REDIS_EXPORTER_PROMETHEUS_PASSWORD_FILE:-}" \
  "${REDIS_NODE_EXPORTER_PROMETHEUS_PASSWORD_FILE:-}" \
  "${REDIS_PROCESS_EXPORTER_PROMETHEUS_PASSWORD_FILE:-}"; do
  [[ "$password_file" =~ ^/[A-Za-z0-9._/-]+$ ]] || die 'each Prometheus password_file must be an absolute path on the Prometheus server'
done
ip -4 -o address show | awk '{sub(/\/.*/,"",$4);print $4}' | grep -Fxq "$REDIS_TAILSCALE_IP" || die 'configured Tailscale address is not assigned here'
ip -4 -o address show | awk '{sub(/\/.*/,"",$4);print $4}' | grep -Fxq "$REDIS_PRIVATE_IP" || die 'configured private address is not assigned here'
ip -4 -o address show | awk '{sub(/\/.*/,"",$4);print $4}' | grep -Fxq "$REDIS_EXPORTER_BIND_ADDRESS" || die 'configured Redis exporter bind address is not assigned here'
[[ "$REDIS_EXPORTER_PORT" =~ ^[0-9]+$ ]] && (( REDIS_EXPORTER_PORT >= 1024 && REDIS_EXPORTER_PORT <= 65535 )) || die 'Redis exporter port is invalid'
for exporter_port in "$REDIS_NODE_EXPORTER_PORT" "$REDIS_PROCESS_EXPORTER_PORT"; do
  [[ "$exporter_port" =~ ^[0-9]+$ ]] && (( exporter_port >= 1024 && exporter_port <= 65535 )) || die 'node/process exporter port is invalid'
done
[[ "$REDIS_EXPORTER_PORT" != "$REDIS_NODE_EXPORTER_PORT" && "$REDIS_EXPORTER_PORT" != "$REDIS_PROCESS_EXPORTER_PORT" && "$REDIS_NODE_EXPORTER_PORT" != "$REDIS_PROCESS_EXPORTER_PORT" ]] || die 'exporter ports must be unique'
read_exporter_auth() {
  local auth_file=$1 user_key=$2 hash_key=$3
  [[ -f "$auth_file" && $(stat -c '%u:%a' "$auth_file") == 0:600 ]] || die 'exporter auth files must be root-owned with mode 0600'
  [[ $(grep -Ec "^${user_key}=" "$auth_file") == 1 && $(grep -Ec "^${hash_key}=" "$auth_file") == 1 ]] || die 'exporter auth file must contain one username and one bcrypt hash'
  AUTH_USER=$(sed -n "s/^${user_key}=//p" "$auth_file")
  AUTH_HASH=$(sed -n "s/^${hash_key}=//p" "$auth_file")
  [[ "$AUTH_USER" =~ ^[A-Za-z0-9._-]{1,64}$ && "$AUTH_HASH" =~ ^\$2[ab]\$(0[4-9]|[12][0-9]|3[01])\$[./A-Za-z0-9]{53}$ ]] || die 'exporter auth file contains an invalid user or bcrypt hash'
}
read_exporter_auth "$REDIS_EXPORTER_AUTH_FILE" REDIS_EXPORTER_HTTP_USER REDIS_EXPORTER_HTTP_BCRYPT_PASSWORD
REDIS_EXPORTER_HTTP_USER=$AUTH_USER
read_exporter_auth "$REDIS_NODE_EXPORTER_AUTH_FILE" REDIS_NODE_EXPORTER_HTTP_USER REDIS_NODE_EXPORTER_HTTP_BCRYPT_PASSWORD
REDIS_NODE_EXPORTER_HTTP_USER=$AUTH_USER
read_exporter_auth "$REDIS_PROCESS_EXPORTER_AUTH_FILE" REDIS_PROCESS_EXPORTER_HTTP_USER REDIS_PROCESS_EXPORTER_HTTP_BCRYPT_PASSWORD
REDIS_PROCESS_EXPORTER_HTTP_USER=$AUTH_USER
for exporter_certificate in \
  "$REDIS_EXPORTER_CERT" "$REDIS_NODE_EXPORTER_CERT" "$REDIS_PROCESS_EXPORTER_CERT"; do
  [[ -r "$exporter_certificate" ]] || die "metrics exporter server certificate is missing: $exporter_certificate"
done
for exporter_key in \
  "$REDIS_EXPORTER_KEY" "$REDIS_NODE_EXPORTER_KEY" "$REDIS_PROCESS_EXPORTER_KEY"; do
  [[ -r "$exporter_key" ]] || die "metrics exporter server key is missing: $exporter_key"
done
openssl verify -CAfile /etc/pay-core/credentials/redis/ca-bundle.crt /etc/pay-core/credentials/redis/server.crt >/dev/null || die 'server certificate chain validation failed'
openssl verify -purpose sslserver -CAfile /etc/pay-core/credentials/redis/ca-bundle.crt /etc/pay-core/credentials/redis/server.crt >/dev/null || die 'server certificate purpose is invalid'
openssl x509 -in /etc/pay-core/credentials/redis/server.crt -noout -checkhost "$REDIS_DNS_NAME" >/dev/null 2>&1 || die 'server certificate DNS SAN mismatch'
openssl x509 -in /etc/pay-core/credentials/redis/server.crt -noout -checkip "$REDIS_TAILSCALE_IP" >/dev/null 2>&1 || die 'server certificate Tailscale IP SAN mismatch'
openssl x509 -in /etc/pay-core/credentials/redis/server.crt -noout -checkip "$REDIS_PRIVATE_IP" >/dev/null 2>&1 || die 'server certificate private IP SAN mismatch'
for exporter_certificate in \
  "$REDIS_EXPORTER_CERT" "$REDIS_NODE_EXPORTER_CERT" "$REDIS_PROCESS_EXPORTER_CERT"; do
  openssl verify -purpose sslserver -CAfile /etc/pay-core/credentials/redis/ca-bundle.crt "$exporter_certificate" >/dev/null ||
    die "metrics exporter certificate chain or purpose is invalid: $exporter_certificate"
  openssl x509 -in "$exporter_certificate" -noout -checkhost "$REDIS_PROMETHEUS_SERVER_NAME" >/dev/null 2>&1 ||
    die "metrics exporter certificate DNS SAN mismatch: $exporter_certificate"
  openssl x509 -in "$exporter_certificate" -noout -checkip "$REDIS_EXPORTER_BIND_ADDRESS" >/dev/null 2>&1 ||
    die "metrics exporter certificate bind-address SAN mismatch: $exporter_certificate"
done
verify_key_pair() {
  local certificate=$1 private_key=$2 certificate_public_key private_public_key
  certificate_public_key=$(openssl x509 -in "$certificate" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  private_public_key=$(openssl pkey -in "$private_key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  [[ -n "$certificate_public_key" && "$certificate_public_key" == "$private_public_key" ]] || die "certificate/private-key mismatch: $certificate"
}
verify_key_pair /etc/pay-core/credentials/redis/server.crt /etc/pay-core/credentials/redis/server.key
verify_key_pair "$REDIS_EXPORTER_CERT" "$REDIS_EXPORTER_KEY"
verify_key_pair "$REDIS_NODE_EXPORTER_CERT" "$REDIS_NODE_EXPORTER_KEY"
verify_key_pair "$REDIS_PROCESS_EXPORTER_CERT" "$REDIS_PROCESS_EXPORTER_KEY"
[[ -r /etc/pay-core/credentials/redis/exporter-client/client.crt && -r /etc/pay-core/credentials/redis/exporter-client/client.key ]] || die 'dedicated Redis exporter client certificate and key are required'
openssl verify -purpose sslclient -CAfile /etc/pay-core/credentials/redis/ca-bundle.crt /etc/pay-core/credentials/redis/exporter-client/client.crt >/dev/null ||
  die 'Redis exporter client certificate chain or purpose is invalid'
verify_key_pair /etc/pay-core/credentials/redis/exporter-client/client.crt /etc/pay-core/credentials/redis/exporter-client/client.key
if systemctl is-active --quiet redis-server.service; then die 'legacy redis-server.service is active; refusing reconfiguration'; fi
if systemctl is-active --quiet redis-native.service; then NATIVE_ACTIVE=1; fi
. /etc/os-release
[[ ${ID:-} == ubuntu || ${ID:-} == debian ]] || die 'Ubuntu or Debian is required'
export DEBIAN_FRONTEND=noninteractive
if ! command -v redis-server >/dev/null; then apt-get update -y >/dev/null; fi
apt-get install -y redis-server prometheus-redis-exporter >/dev/null
command -v curl >/dev/null 2>&1 || die 'curl is required to download exporters and check endpoints'
case "$(uname -m)" in
  x86_64)
    EXPORTER_ARCH=amd64
    NODE_EXPORTER_SHA256=5c00c5234f1ee45900b25539a5a0ab82146a098c15c16a4ec3bc855b597a6477
    PROCESS_EXPORTER_SHA256=6d274cca5e94c6a25e55ec05762a472561859ce0a05b984aaedb67dd857ceee2
    ;;
  aarch64)
    EXPORTER_ARCH=arm64
    NODE_EXPORTER_SHA256=96d82b3b261803f89815b325601cbbc58f49cd8265617bfde1527211934bdd48
    PROCESS_EXPORTER_SHA256=4a2502f290323e57eeeb070fc10e64047ad0cd838ae5a1b347868f75667b5ab0
    ;;
  *) die "unsupported architecture: $(uname -m); supported architectures are x86_64 and aarch64" ;;
esac
WORK_DIR=$(mktemp -d /tmp/pay-core-redis-native.XXXXXX)
CONFIG_CANDIDATE=
cleanup() {
  rm -rf "$WORK_DIR"
  if [[ -n "$CONFIG_CANDIDATE" ]]; then rm -f "$CONFIG_CANDIDATE"; fi
}
trap cleanup EXIT
NODE_EXPORTER_ARCHIVE="node_exporter-1.13.1.linux-${EXPORTER_ARCH}.tar.gz"
PROCESS_EXPORTER_ARCHIVE="process-exporter-0.8.7.linux-${EXPORTER_ARCH}.tar.gz"
curl --fail --silent --show-error --location \
  "https://github.com/prometheus/node_exporter/releases/download/v1.13.1/$NODE_EXPORTER_ARCHIVE" \
  --output "$WORK_DIR/$NODE_EXPORTER_ARCHIVE"
printf '%s  %s\n' "$NODE_EXPORTER_SHA256" "$WORK_DIR/$NODE_EXPORTER_ARCHIVE" | sha256sum --check --status ||
  die 'node_exporter archive checksum verification failed'
curl --fail --silent --show-error --location \
  "https://github.com/ncabatoff/process-exporter/releases/download/v0.8.7/$PROCESS_EXPORTER_ARCHIVE" \
  --output "$WORK_DIR/$PROCESS_EXPORTER_ARCHIVE"
printf '%s  %s\n' "$PROCESS_EXPORTER_SHA256" "$WORK_DIR/$PROCESS_EXPORTER_ARCHIVE" | sha256sum --check --status ||
  die 'process-exporter archive checksum verification failed'
mkdir "$WORK_DIR/node-exporter" "$WORK_DIR/process-exporter"
tar -xzf "$WORK_DIR/$NODE_EXPORTER_ARCHIVE" -C "$WORK_DIR/node-exporter"
tar -xzf "$WORK_DIR/$PROCESS_EXPORTER_ARCHIVE" -C "$WORK_DIR/process-exporter"
NODE_EXPORTER_BINARY=$(find "$WORK_DIR/node-exporter" -type f -name node_exporter -print -quit)
PROCESS_EXPORTER_BINARY=$(find "$WORK_DIR/process-exporter" -type f -name process-exporter -print -quit)
[[ -n "$NODE_EXPORTER_BINARY" && -n "$PROCESS_EXPORTER_BINARY" ]] || die 'an exporter release archive did not contain the expected binary'
REDIS_MAJOR=$(redis-server --version | sed -nE 's/.*v=([0-9]+)\..*/\1/p')
[[ $REDIS_MAJOR =~ ^[0-9]+$ ]] && (( REDIS_MAJOR >= 6 )) || die 'Redis 6+ with ACL and TLS support is required'
EXPORTER_BINARY=$(command -v prometheus-redis-exporter || command -v redis_exporter || command -v redis-exporter || true)
[[ -n "$EXPORTER_BINARY" ]] || die 'Redis exporter binary is missing after package installation'
getent passwd redis >/dev/null && getent group redis >/dev/null || die 'redis package account is missing'
ensure_system_account() {
  local username=$1 groupname=$2
  getent group "$groupname" >/dev/null || groupadd --system "$groupname"
  if ! getent passwd "$username" >/dev/null; then
    useradd --system --gid "$groupname" --home-dir "/var/lib/$username" --shell /usr/sbin/nologin "$username"
  fi
  [[ $(id -gn "$username") == "$groupname" ]] || die "unexpected primary group for $username"
}
ensure_system_account redis-exporter redis-exporter
ensure_system_account redis-node-exporter redis-node-exporter
ensure_system_account redis-process-exporter redis-process-exporter
install -d -o root -g redis -m 0750 /etc/redis
install -d -o root -g root -m 0711 /etc/pay-core/credentials/redis
install -d -o root -g redis-exporter -m 0750 /etc/pay-core/credentials/redis/exporter-client
install -d -o root -g root -m 0711 "$METRICS_CERT_DIR"
install -d -o root -g root -m 0700 "$REDIS_METRICS_AUTH_DIR"
install -d -o root -g redis-exporter -m 0750 /etc/pay-core/redis
install -d -o root -g root -m 0711 /etc/pay-core/redis/monitoring
[[ "$REDIS_ACL_SECRET_ID" =~ ^pay-core/staging/redis/[A-Za-z0-9._/-]+$ ]] || die 'invalid Redis ACL secret id'
printf 'REDIS_ACL_SECRET_ID=%s\nREDIS_DNS_NAME=%s\nREDIS_TAILSCALE_IP=%s\nREDIS_PRIVATE_IP=%s\nREDIS_EXPORTER_BIND_ADDRESS=%s\nREDIS_PROMETHEUS_SERVER_NAME=%s\nLOKI_CLIENT_DNS_NAME=redis-loki-client\n' \
  "$REDIS_ACL_SECRET_ID" "$REDIS_DNS_NAME" "$REDIS_TAILSCALE_IP" "$REDIS_PRIVATE_IP" \
  "$REDIS_EXPORTER_BIND_ADDRESS" "$REDIS_PROMETHEUS_SERVER_NAME" > /etc/pay-core/redis/redis.env
chmod 0600 /etc/pay-core/redis/redis.env
CONFIG_CANDIDATE=$(mktemp /etc/redis/.pay-core.conf.XXXXXX)
install -o root -g redis -m 0640 "$ROOT/redis-pay-core.conf.tmpl" "$CONFIG_CANDIDATE"
sed -i "s/100\.83\.115\.18/$REDIS_TAILSCALE_IP/" "$CONFIG_CANDIDATE"
sed -i "s/10\.0\.12\.19/$REDIS_PRIVATE_IP/" "$CONFIG_CANDIDATE"
if [[ $NATIVE_ACTIVE -eq 1 ]]; then
  if ! cmp -s "$CONFIG_CANDIDATE" /etc/redis/pay-core.conf; then
    die 'active redis-native.service config differs; stop it explicitly before changing Redis configuration'
  fi
  rm -f "$CONFIG_CANDIDATE"
else
  mv -f "$CONFIG_CANDIDATE" /etc/redis/pay-core.conf
fi
chown root:redis /etc/pay-core/credentials/redis/server.key
chmod 0640 /etc/pay-core/credentials/redis/server.key
if [[ -r /etc/pay-core/credentials/redis/identity.key ]]; then
  chown root:root /etc/pay-core/credentials/redis/identity.key
  chmod 0600 /etc/pay-core/credentials/redis/identity.key
fi
if [[ -r /etc/pay-core/credentials/redis/identity.crt ]]; then
  chown root:root /etc/pay-core/credentials/redis/identity.crt
  chmod 0644 /etc/pay-core/credentials/redis/identity.crt
fi
chmod 0644 /etc/pay-core/credentials/redis/server.crt /etc/pay-core/credentials/redis/ca-bundle.crt
chown root:redis-exporter /etc/pay-core/credentials/redis/exporter-client/client.key
chmod 0640 /etc/pay-core/credentials/redis/exporter-client/client.key
chown root:redis-exporter /etc/pay-core/credentials/redis/exporter-client/client.crt
chmod 0644 /etc/pay-core/credentials/redis/exporter-client/client.crt
chown root:redis-exporter "$REDIS_EXPORTER_KEY"
chmod 0640 "$REDIS_EXPORTER_KEY"
chown root:redis-node-exporter "$REDIS_NODE_EXPORTER_KEY"
chmod 0640 "$REDIS_NODE_EXPORTER_KEY"
chown root:redis-process-exporter "$REDIS_PROCESS_EXPORTER_KEY"
chmod 0640 "$REDIS_PROCESS_EXPORTER_KEY"
chown root:redis-exporter "$REDIS_EXPORTER_CERT"
chown root:redis-node-exporter "$REDIS_NODE_EXPORTER_CERT"
chown root:redis-process-exporter "$REDIS_PROCESS_EXPORTER_CERT"
chmod 0640 "$REDIS_EXPORTER_CERT" "$REDIS_NODE_EXPORTER_CERT" "$REDIS_PROCESS_EXPORTER_CERT"
install -o root -g root -m 0644 "$ROOT/redis-native.service" /etc/systemd/system/redis-native.service
install -o root -g root -m 0755 "$ROOT/refresh-acl.sh" /usr/local/sbin/pay-core-redis-acl-refresh
install -o root -g root -m 0644 "$ROOT/acl-refresh.service" /etc/systemd/system/pay-core-redis-acl-refresh.service
install -o root -g root -m 0644 "$ROOT/acl-refresh.timer" /etc/systemd/system/pay-core-redis-acl-refresh.timer
install -o root -g root -m 0755 "$ROOT/renew-certificates.sh" /usr/local/sbin/pay-core-redis-renew-certificates
install -o root -g root -m 0644 "$ROOT/cert-renew.service" /etc/systemd/system/pay-core-redis-cert-renew.service
install -o root -g root -m 0644 "$ROOT/cert-renew.timer" /etc/systemd/system/pay-core-redis-cert-renew.timer
install -o root -g root -m 0755 "$NODE_EXPORTER_BINARY" /usr/local/bin/node_exporter
install -o root -g root -m 0755 "$PROCESS_EXPORTER_BINARY" /usr/local/bin/process-exporter
install -o root -g root -m 0644 "$ROOT/prometheus-redis-scrape.yml.tmpl" /etc/pay-core/redis/monitoring/prometheus-redis-scrape.yml.tmpl
install -o root -g root -m 0644 "$ROOT/prometheus-redis.rules.yml" /etc/pay-core/redis/monitoring/prometheus-redis.rules.yml
install -o root -g root -m 0644 "$ROOT/grafana-redis-dashboard.json" /etc/pay-core/redis/monitoring/grafana-redis-dashboard.json
install -o root -g redis-process-exporter -m 0640 "$ROOT/process-exporter.yml" /etc/pay-core/redis/monitoring/process-exporter.yml
sed "s|REDIS_EXPORTER_BINARY|$EXPORTER_BINARY|g; s|REDIS_DNS_NAME|$REDIS_DNS_NAME|g; s|REDIS_EXPORTER_BIND_ADDRESS|$REDIS_EXPORTER_BIND_ADDRESS|g; s|REDIS_EXPORTER_PORT|$REDIS_EXPORTER_PORT|g" \
  "$ROOT/redis-exporter.service.tmpl" > /etc/systemd/system/pay-core-redis-exporter.service
chown root:root /etc/systemd/system/pay-core-redis-exporter.service
chmod 0644 /etc/systemd/system/pay-core-redis-exporter.service
sed "s|REDIS_EXPORTER_BIND_ADDRESS|$REDIS_EXPORTER_BIND_ADDRESS|g; s|REDIS_NODE_EXPORTER_PORT|$REDIS_NODE_EXPORTER_PORT|g" \
  "$ROOT/node-exporter.service.tmpl" > /etc/systemd/system/pay-core-redis-node-exporter.service
sed "s|REDIS_EXPORTER_BIND_ADDRESS|$REDIS_EXPORTER_BIND_ADDRESS|g; s|REDIS_PROCESS_EXPORTER_PORT|$REDIS_PROCESS_EXPORTER_PORT|g" \
  "$ROOT/process-exporter.service.tmpl" > /etc/systemd/system/pay-core-redis-process-exporter.service
chown root:root /etc/systemd/system/pay-core-redis-node-exporter.service /etc/systemd/system/pay-core-redis-process-exporter.service
chmod 0644 /etc/systemd/system/pay-core-redis-node-exporter.service /etc/systemd/system/pay-core-redis-process-exporter.service
write_exporter_web_config() {
  local auth_file=$1 user_key=$2 hash_key=$3 cert_name=$4 output=$5 group=$6
  python3 - "$ROOT/exporter-web.yml.tmpl" "$auth_file" "$user_key" "$hash_key" "$cert_name" "$output" <<'PY'
from pathlib import Path
import re
import sys

template_path, auth_path, user_key, hash_key, cert_name, output_path = sys.argv[1:]
values = {}
for line in Path(auth_path).read_text(encoding="utf-8").splitlines():
    if not line:
        continue
    key, separator, value = line.partition("=")
    if not separator or key in values:
        raise SystemExit("invalid exporter auth file format")
    values[key] = value
if set(values) != {user_key, hash_key}:
    raise SystemExit("exporter auth file contains unexpected or missing keys")
if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", values[user_key]):
    raise SystemExit("invalid exporter HTTP username")
if not re.fullmatch(r"\$2[ab]\$(0[4-9]|[12][0-9]|3[01])\$[./A-Za-z0-9]{53}", values[hash_key]):
    raise SystemExit("invalid exporter bcrypt hash")
rendered = Path(template_path).read_text(encoding="utf-8")
rendered = rendered.replace("EXPORTER_HTTP_USER", values[user_key])
rendered = rendered.replace("EXPORTER_HTTP_BCRYPT_PASSWORD", values[hash_key])
rendered = rendered.replace("EXPORTER_CERT_NAME", cert_name)
if "EXPORTER_" in rendered:
    raise SystemExit("unexpanded exporter web configuration placeholder")
Path(output_path).write_text(rendered, encoding="utf-8")
PY
  chown "root:$group" "$output"
  chmod 0640 "$output"
}
write_exporter_web_config "$REDIS_EXPORTER_AUTH_FILE" REDIS_EXPORTER_HTTP_USER REDIS_EXPORTER_HTTP_BCRYPT_PASSWORD redis-exporter /etc/pay-core/redis/monitoring/redis-exporter-web.yml redis-exporter
write_exporter_web_config "$REDIS_NODE_EXPORTER_AUTH_FILE" REDIS_NODE_EXPORTER_HTTP_USER REDIS_NODE_EXPORTER_HTTP_BCRYPT_PASSWORD node-exporter /etc/pay-core/redis/monitoring/node-exporter-web.yml redis-node-exporter
write_exporter_web_config "$REDIS_PROCESS_EXPORTER_AUTH_FILE" REDIS_PROCESS_EXPORTER_HTTP_USER REDIS_PROCESS_EXPORTER_HTTP_BCRYPT_PASSWORD process-exporter /etc/pay-core/redis/monitoring/process-exporter-web.yml redis-process-exporter
python3 - "$ROOT/prometheus-redis-scrape.yml.tmpl" /etc/pay-core/redis/monitoring/prometheus-redis-scrape.yml \
  "$REDIS_EXPORTER_BIND_ADDRESS" "$REDIS_EXPORTER_PORT" "$REDIS_NODE_EXPORTER_PORT" "$REDIS_PROCESS_EXPORTER_PORT" \
  "$REDIS_ENVIRONMENT" "$REDIS_HOST_LABEL" "$REDIS_PROMETHEUS_CA_FILE" "$REDIS_PROMETHEUS_SERVER_NAME" \
  "$REDIS_EXPORTER_HTTP_USER" "$REDIS_EXPORTER_PROMETHEUS_PASSWORD_FILE" \
  "$REDIS_NODE_EXPORTER_HTTP_USER" "$REDIS_NODE_EXPORTER_PROMETHEUS_PASSWORD_FILE" \
  "$REDIS_PROCESS_EXPORTER_HTTP_USER" "$REDIS_PROCESS_EXPORTER_PROMETHEUS_PASSWORD_FILE" <<'PY'
from pathlib import Path
import sys

template_path, output_path, *values = sys.argv[1:]
keys = (
    "__REDIS_EXPORTER_BIND_ADDRESS__",
    "__REDIS_EXPORTER_PORT__",
    "__REDIS_NODE_EXPORTER_PORT__",
    "__REDIS_PROCESS_EXPORTER_PORT__",
    "__REDIS_ENVIRONMENT__",
    "__REDIS_HOST_LABEL__",
    "__REDIS_PROMETHEUS_CA_FILE__",
    "__REDIS_PROMETHEUS_SERVER_NAME__",
    "__REDIS_EXPORTER_HTTP_USER__",
    "__REDIS_EXPORTER_PROMETHEUS_PASSWORD_FILE__",
    "__REDIS_NODE_EXPORTER_HTTP_USER__",
    "__REDIS_NODE_EXPORTER_PROMETHEUS_PASSWORD_FILE__",
    "__REDIS_PROCESS_EXPORTER_HTTP_USER__",
    "__REDIS_PROCESS_EXPORTER_PROMETHEUS_PASSWORD_FILE__",
)
if len(values) != len(keys):
    raise SystemExit("invalid Redis Prometheus scrape configuration input")
rendered = Path(template_path).read_text(encoding="utf-8")
for key, value in zip(keys, values):
    rendered = rendered.replace(key, value)
if "__REDIS_" in rendered:
    raise SystemExit("unexpanded Prometheus exporter placeholder")
Path(output_path).write_text(rendered, encoding="utf-8")
PY
chmod 0644 /etc/pay-core/redis/monitoring/prometheus-redis-scrape.yml
systemd-analyze verify /etc/systemd/system/pay-core-redis-exporter.service \
  /etc/systemd/system/pay-core-redis-node-exporter.service \
  /etc/systemd/system/pay-core-redis-process-exporter.service
systemctl disable --now redis-server.service >/dev/null 2>&1 || true
systemctl disable --now prometheus-redis-exporter.service >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl start pay-core-redis-acl-refresh.service
systemctl enable --now redis-native.service
systemctl enable --now pay-core-redis-exporter.service
systemctl enable --now pay-core-redis-node-exporter.service pay-core-redis-process-exporter.service
systemctl enable --now pay-core-redis-acl-refresh.timer pay-core-redis-cert-renew.timer
systemctl is-active --quiet redis-native.service || die 'native Redis service failed'
systemctl is-active --quiet pay-core-redis-exporter.service || die 'Redis exporter service failed'
systemctl is-active --quiet pay-core-redis-node-exporter.service || die 'node_exporter service failed'
systemctl is-active --quiet pay-core-redis-process-exporter.service || die 'process-exporter service failed'
probe_exporter_auth() {
  local port=$1 status
  status=$(curl --silent --show-error --max-time 5 --cacert /etc/pay-core/credentials/redis/ca-bundle.crt \
    --output /dev/null --write-out '%{http_code}' \
    --resolve "$REDIS_PROMETHEUS_SERVER_NAME:$port:$REDIS_EXPORTER_BIND_ADDRESS" \
    "https://$REDIS_PROMETHEUS_SERVER_NAME:$port/metrics") ||
    die "exporter TLS probe failed on port $port"
  [[ "$status" == 401 ]] || die "exporter on port $port did not reject unauthenticated scrape (HTTP $status)"
}
probe_exporter_auth "$REDIS_EXPORTER_PORT"
probe_exporter_auth "$REDIS_NODE_EXPORTER_PORT"
probe_exporter_auth "$REDIS_PROCESS_EXPORTER_PORT"
printf 'Redis native installed; Redis exporter, node_exporter v1.13.1 and process-exporter v0.8.7 active on the configured private address.\n'
