#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

die() { printf 'nats-certificate-renew: %s\n' "$1" >&2; exit 1; }
log() { printf 'nats-certificate-renew: %s\n' "$1"; }

[[ $(id -u) -eq 0 ]] || die 'must run as root'
[[ $# -le 1 && ( $# -eq 0 || $1 == --force ) ]] || die 'usage: nats-certificate-renew.sh [--force]'

ENV_FILE=/etc/pay-core/nats/nats.env
[[ -r "$ENV_FILE" ]] || die 'NATS environment file is missing'
set -a
. "$ENV_FILE"
set +a

STEP=/usr/local/bin/step
CA_URL=${NATS_STEP_CA_URL:-https://secretos.tail4eafc5.ts.net:9000}
CERT_DIR=/etc/pay-core/credentials/nats
ROOT_CA=$CERT_DIR/root_ca.crt
CA_BUNDLE=$CERT_DIR/ca-bundle.crt
IDENTITY_CERT=$CERT_DIR/identity.crt
IDENTITY_KEY=$CERT_DIR/identity.key
RENEW_BEFORE_SECONDS=$((15 * 24 * 60 * 60))
FORCE_RENEW=0
[[ ${1:-} == --force ]] && FORCE_RENEW=1

[[ -x "$STEP" ]] || die 'pinned Smallstep step-cli is not installed'
[[ -r "$ROOT_CA" && -r "$CA_BUNDLE" ]] || die 'step-ca trust files are missing'
[[ "$CA_URL" == 'https://secretos.tail4eafc5.ts.net:9000' ]] || die 'NATS_STEP_CA_URL must point to the approved tailnet CA endpoint'
[[ ${NATS_DNS_NAME:-} =~ ^[A-Za-z0-9.-]+$ ]] || die 'NATS_DNS_NAME is invalid'
[[ ${NATS_VPC_ADDRESS:-} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die 'NATS_VPC_ADDRESS is invalid'
[[ ${NATS_TAILSCALE_ADDRESS:-} =~ ^100\.([6-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || die 'NATS_TAILSCALE_ADDRESS is invalid'
[[ ${NATS_EXPORTER_DNS_NAME:-} =~ ^[A-Za-z0-9.-]+$ ]] || die 'NATS_EXPORTER_DNS_NAME is invalid'
[[ ${NATS_EXPORTER_BIND_ADDRESS:-} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die 'NATS_EXPORTER_BIND_ADDRESS is invalid'

command -v openssl >/dev/null 2>&1 || die 'openssl is required'
command -v curl >/dev/null 2>&1 || die 'curl is required'
command -v flock >/dev/null 2>&1 || die 'flock is required'
command -v systemctl >/dev/null 2>&1 || die 'systemd is required'
command -v python3 >/dev/null 2>&1 || die 'python3 is required for the TLS health check'

exec 9>/run/lock/pay-core-nats-cert-renew.lock
flock -n 9 || die 'another certificate renewal is already running'

declare -a names=(identity server exporter node-exporter process-exporter)
declare -a due_names=()
declare -a installed_names=()
declare -a restart_units=()
rollback_done=0
work_dir=$(mktemp -d "$CERT_DIR/.renewal.XXXXXX")
chmod 0700 "$work_dir"
cleanup() {
  local status=$? path
  if (( status != 0 && ${#installed_names[@]} > 0 && rollback_done == 0 )); then
    rollback
  fi
  while IFS= read -r -d '' path; do
    [[ -f "$path" ]] && chmod 0600 "$path" 2>/dev/null || true
  done < <(find "$work_dir" -type f -print0 2>/dev/null || true)
  find "$work_dir" -depth -type d -exec chmod 0700 {} + 2>/dev/null || true
  find "$work_dir" -mindepth 1 -delete 2>/dev/null || true
  rmdir "$work_dir" 2>/dev/null || true
}
trap cleanup EXIT

cert_path() { printf '%s/%s.crt' "$CERT_DIR" "$1"; }
key_path() { printf '%s/%s.key' "$CERT_DIR" "$1"; }

check_key_match() {
  local cert=$1 key=$2 cert_hash key_hash
  cert_hash=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}')
  key_hash=$(openssl pkey -in "$key" -pubout -outform DER | sha256sum | awk '{print $1}')
  [[ -n "$cert_hash" && "$cert_hash" == "$key_hash" ]]
}

validate_certificate() {
  local name=$1 cert=$2 purpose expected_cn
  case "$name" in
    identity)
      purpose=sslclient
      expected_cn=$NATS_DNS_NAME
      ;;
    server)
      purpose=sslserver
      expected_cn=$NATS_DNS_NAME
      ;;
    exporter|node-exporter|process-exporter)
      purpose=sslserver
      expected_cn=$NATS_EXPORTER_DNS_NAME
      ;;
    *) die "unknown certificate name: $name" ;;
  esac

  openssl verify -CAfile "$CA_BUNDLE" -purpose "$purpose" "$cert" >/dev/null ||
    die "certificate chain or TLS purpose failed validation: $name"
  cert_cn=$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253 | sed -n 's/^subject=.*CN=\([^,]*\).*$/\1/p')
  [[ "$cert_cn" == "$expected_cn" ]] || die "certificate CN changed unexpectedly: $name"
  openssl x509 -in "$cert" -noout -checkhost "$expected_cn" >/dev/null 2>&1 ||
    die "certificate DNS SAN failed validation: $name"

  if [[ "$name" == server ]]; then
    openssl x509 -in "$cert" -noout -checkip "$NATS_VPC_ADDRESS" >/dev/null 2>&1 ||
      die 'server certificate VPC IP SAN failed validation'
    openssl x509 -in "$cert" -noout -checkip "$NATS_TAILSCALE_ADDRESS" >/dev/null 2>&1 ||
      die 'server certificate Tailscale IP SAN failed validation'
  elif [[ "$name" != identity ]]; then
    openssl x509 -in "$cert" -noout -checkip "$NATS_EXPORTER_BIND_ADDRESS" >/dev/null 2>&1 ||
      die "exporter certificate IP SAN failed validation: $name"
  fi
}

unit_for_cert() {
  case "$1" in
    server) printf 'nats-native.service' ;;
    exporter) printf 'nats-prometheus-exporter.service' ;;
    node-exporter) printf 'nats-node-exporter.service' ;;
    process-exporter) printf 'nats-process-exporter.service' ;;
  esac
}

wait_for_nats_health() {
  local attempt
  for attempt in {1..30}; do
    if systemctl is-active --quiet nats-native.service &&
      curl --fail --silent --max-time 3 'http://127.0.0.1:8222/healthz?js-enabled-only=true' 2>/dev/null | grep -Fq '"status":"ok"'; then
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_for_exporter_tls() {
  local port=$1 attempt status=''
  for attempt in {1..30}; do
    status=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 3 \
      --cacert "$CA_BUNDLE" --resolve "$NATS_EXPORTER_DNS_NAME:$port:$NATS_EXPORTER_BIND_ADDRESS" \
      "https://$NATS_EXPORTER_DNS_NAME:$port/metrics" 2>/dev/null || true)
    [[ "$status" == 401 ]] && return 0
    sleep 1
  done
  log "TLS/auth health check did not pass on exporter port $port"
  return 1
}

for name in "${names[@]}"; do
  cert=$(cert_path "$name")
  key=$(key_path "$name")
  [[ -f "$cert" && ! -L "$cert" && -f "$key" && ! -L "$key" ]] || die "certificate or key is missing: $name"
  openssl x509 -in "$cert" -noout >/dev/null || die "existing certificate cannot be parsed: $name"
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null || die "certificate is already expired; manual re-enrollment is required: $name"
  validate_certificate "$name" "$cert"
  check_key_match "$cert" "$key" || die "certificate and private key do not match: $name"

  if (( FORCE_RENEW == 1 )) || ! openssl x509 -in "$cert" -noout -checkend "$RENEW_BEFORE_SECONDS" >/dev/null 2>&1; then
    log "renewing $name certificate into a staged file"
    staged="$work_dir/$name.crt"
    "$STEP" ca renew --force --mtls --ca-url "$CA_URL" --root "$ROOT_CA" --out "$staged" "$cert" "$key" >/dev/null
    [[ -s "$staged" ]] || die "step-ca returned no renewed certificate: $name"
    validate_certificate "$name" "$staged"
    check_key_match "$staged" "$key" || die "renewed certificate and private key do not match: $name"
    cp -p "$cert" "$work_dir/$name.previous.crt"
    due_names+=("$name")
    [[ "$name" == identity ]] || restart_units+=("$(unit_for_cert "$name")")
  fi
done

if (( ${#due_names[@]} == 0 )); then
  log 'all five certificates are valid; none expires within 15 days'
  exit 0
fi

rollback() {
  local name cert
  log 'health check failed; restoring the previous certificates atomically'
  for name in "${installed_names[@]}"; do
    cert=$(cert_path "$name")
    mv -fT "$work_dir/$name.previous.crt" "$cert" || log "could not restore previous certificate: $name"
  done
  for unit in "${restart_units[@]}"; do
    systemctl restart "$unit" || true
  done
  systemctl is-active --quiet nats-native.service || log 'NATS service did not recover after rollback'
  rollback_done=1
}

for name in "${due_names[@]}"; do
  cert=$(cert_path "$name")
  mode=$(stat -c '%a' "$cert")
  owner=$(stat -c '%u:%g' "$cert")
  chown "$owner" "$work_dir/$name.crt"
  chmod "$mode" "$work_dir/$name.crt"
  mv -fT "$work_dir/$name.crt" "$cert"
  installed_names+=("$name")
done

for unit in "${restart_units[@]}"; do
  if ! systemctl restart "$unit"; then
    rollback
    die "service restart failed after certificate rotation: $unit"
  fi
done

health_ok=1
wait_for_nats_health || health_ok=0
for unit in nats-prometheus-exporter.service nats-node-exporter.service nats-process-exporter.service; do
  systemctl is-active --quiet "$unit" || health_ok=0
done
if (( health_ok == 1 )); then
  for endpoint in '7777' '9100' '9256'; do
    wait_for_exporter_tls "$endpoint" || { health_ok=0; break; }
  done
fi

if (( health_ok == 1 )); then
  if ! python3 - "$CA_BUNDLE" "$NATS_DNS_NAME" "$NATS_VPC_ADDRESS" "$IDENTITY_CERT" "$IDENTITY_KEY" <<'PY'
import socket
import ssl
import sys
import json

ca_bundle, server_name, address, client_cert, client_key = sys.argv[1:]
context = ssl.create_default_context(cafile=ca_bundle)
context.check_hostname = True
context.verify_mode = ssl.CERT_REQUIRED
context.load_cert_chain(client_cert, client_key)
raw = socket.create_connection((address, 4222), timeout=5)
raw.settimeout(5)
info_line = bytearray()
while not info_line.endswith(b"\r\n"):
    chunk = raw.recv(1)
    if not chunk or len(info_line) > 8192:
        raise RuntimeError("NATS did not send a valid INFO line")
    info_line.extend(chunk)
if not info_line.startswith(b"INFO "):
    raise RuntimeError("NATS sent an invalid initial protocol message")
server_info = json.loads(info_line[5:].decode("utf-8"))
if not server_info.get("tls_required") or not server_info.get("tls_verify"):
    raise RuntimeError("NATS no longer advertises required TLS and client certificate validation")
with context.wrap_socket(raw, server_hostname=server_name):
    pass
PY
  then
    health_ok=0
  fi
fi

if (( health_ok == 0 )); then
  rollback
  die 'post-renewal NATS/exporter health checks failed'
fi

for name in "${due_names[@]}"; do
  expiry=$(openssl x509 -in "$(cert_path "$name")" -noout -enddate | cut -d= -f2)
  log "$name certificate renewed; new expiry: $expiry"
done
log 'NATS and exporters are healthy after certificate rotation'
