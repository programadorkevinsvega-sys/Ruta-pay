#!/usr/bin/env bash
set -euo pipefail
umask 077
CERT_DIR=/etc/pay-core/credentials/redis
CA_URL=https://secretos.tail4eafc5.ts.net:9000
REDIS_DNS_NAME=${REDIS_DNS_NAME:-}
REDIS_TAILSCALE_IP=${REDIS_TAILSCALE_IP:-}
REDIS_PRIVATE_IP=${REDIS_PRIVATE_IP:-}
REDIS_EXPORTER_BIND_ADDRESS=${REDIS_EXPORTER_BIND_ADDRESS:-}
REDIS_PROMETHEUS_SERVER_NAME=${REDIS_PROMETHEUS_SERVER_NAME:-$REDIS_DNS_NAME}
LOKI_CLIENT_DNS_NAME=${LOKI_CLIENT_DNS_NAME:-redis-loki-client}
METRICS_CERT_DIR=$CERT_DIR/metrics
[[ "$REDIS_DNS_NAME" =~ ^[A-Za-z0-9.-]+$ && "$REDIS_PROMETHEUS_SERVER_NAME" =~ ^[A-Za-z0-9.-]+$ ]] ||
  { echo 'Redis and exporter DNS names are required for certificate renewal' >&2; exit 1; }
[[ "$LOKI_CLIENT_DNS_NAME" =~ ^[A-Za-z0-9.-]+$ ]] ||
  { echo 'Loki client DNS identity is invalid' >&2; exit 1; }
[[ "$REDIS_TAILSCALE_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$REDIS_PRIVATE_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$REDIS_EXPORTER_BIND_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
  { echo 'Redis and exporter IP addresses are required for certificate renewal' >&2; exit 1; }
[[ -x $(command -v step || true) ]] || { echo 'step CLI is required for renewal' >&2; exit 1; }
REDIS_CERTIFICATES_CHANGED=0
EXPORTER_CERTIFICATES_CHANGED=0
LOKI_CERTIFICATES_CHANGED=0
LOKI_CERTIFICATE_PRESENT=0
renew_one() {
  local cert=$1 key=$2 purpose=$3 expected_dns=$4 scope=$5 tmpdir ip
  shift 5
  openssl x509 -checkend 1296000 -noout -in "$cert" >/dev/null && return 0
  tmpdir=$(mktemp -d "$CERT_DIR/.renew.XXXXXX")
  trap 'rm -rf "$tmpdir"' RETURN
  cp "$cert" "$tmpdir/cert.pem"
  cp "$key" "$tmpdir/key.pem"
  step ca renew --force --ca-url "$CA_URL" --root "$CERT_DIR/ca-bundle.crt" "$tmpdir/cert.pem" "$tmpdir/key.pem" >/dev/null
  openssl verify -purpose "$purpose" -CAfile "$CERT_DIR/ca-bundle.crt" "$tmpdir/cert.pem" >/dev/null
  openssl x509 -in "$tmpdir/cert.pem" -noout -checkhost "$expected_dns" >/dev/null
  for ip in "$@"; do
    openssl x509 -in "$tmpdir/cert.pem" -noout -checkip "$ip" >/dev/null
  done
  install -o root -g root -m 0644 "$tmpdir/cert.pem" "$cert.next"
  mv -f "$cert.next" "$cert"
  if [[ "$scope" == redis ]]; then
    REDIS_CERTIFICATES_CHANGED=1
  elif [[ "$scope" == loki ]]; then
    LOKI_CERTIFICATES_CHANGED=1
  else
    EXPORTER_CERTIFICATES_CHANGED=1
  fi
  rm -rf "$tmpdir"
  trap - RETURN
}
TMP_BACKUP=$(mktemp -d "$CERT_DIR/.rollback.XXXXXX")
ROLLBACK_DONE=0
ROLLBACK_FAILED=0
rollback() {
  local rollback_failed=0
  ROLLBACK_DONE=1
  for certificate in identity.crt server.crt metrics/redis-exporter.crt metrics/node-exporter.crt metrics/process-exporter.crt; do
    if ! install -o root -g root -m 0644 "$TMP_BACKUP/${certificate//\//-}" "$CERT_DIR/$certificate"; then
      rollback_failed=1
    fi
  done
  if [[ "$LOKI_CERTIFICATE_PRESENT" == 1 ]] &&
    ! install -o root -g root -m 0644 "$TMP_BACKUP/loki-client-client.crt" "$CERT_DIR/loki-client/client.crt"; then
    rollback_failed=1
  fi
  if [[ "$REDIS_CERTIFICATES_CHANGED" == 1 ]] && ! systemctl restart redis-native.service; then
    rollback_failed=1
  fi
  if [[ "$EXPORTER_CERTIFICATES_CHANGED" == 1 ]] &&
    ! systemctl restart pay-core-redis-exporter.service pay-core-redis-node-exporter.service pay-core-redis-process-exporter.service; then
    rollback_failed=1
  fi
  if [[ "$LOKI_CERTIFICATES_CHANGED" == 1 ]] && systemctl is-active --quiet pay-core-redis-alloy.service &&
    ! systemctl restart pay-core-redis-alloy.service; then
    rollback_failed=1
  fi
  ROLLBACK_FAILED=$rollback_failed
  return "$rollback_failed"
}
cleanup() {
  local status=$?
  trap - EXIT
  if (( status != 0 && ROLLBACK_DONE == 0 )) &&
    [[ "$REDIS_CERTIFICATES_CHANGED" == 1 || "$EXPORTER_CERTIFICATES_CHANGED" == 1 || "$LOKI_CERTIFICATES_CHANGED" == 1 ]]; then
    if ! rollback; then ROLLBACK_FAILED=1; fi
  fi
  if (( ROLLBACK_FAILED == 0 )); then
    rm -rf "$TMP_BACKUP"
  else
    printf 'Certificate rollback backup retained at %s\n' "$TMP_BACKUP" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
for certificate in identity.crt server.crt metrics/redis-exporter.crt metrics/node-exporter.crt metrics/process-exporter.crt; do
  cp -p "$CERT_DIR/$certificate" "$TMP_BACKUP/${certificate//\//-}"
done
if [[ -e "$CERT_DIR/loki-client/client.crt" || -e "$CERT_DIR/loki-client/client.key" ]]; then
  [[ -f "$CERT_DIR/loki-client/client.crt" && ! -L "$CERT_DIR/loki-client/client.crt" &&
    -f "$CERT_DIR/loki-client/client.key" && ! -L "$CERT_DIR/loki-client/client.key" ]] ||
    { echo 'Loki client certificate and key must both be regular files' >&2; exit 1; }
  cp -p "$CERT_DIR/loki-client/client.crt" "$TMP_BACKUP/loki-client-client.crt"
  LOKI_CERTIFICATE_PRESENT=1
fi
renew_one "$CERT_DIR/identity.crt" "$CERT_DIR/identity.key" sslclient "$REDIS_DNS_NAME" redis
renew_one "$CERT_DIR/server.crt" "$CERT_DIR/server.key" sslserver "$REDIS_DNS_NAME" redis "$REDIS_TAILSCALE_IP" "$REDIS_PRIVATE_IP"
renew_one "$METRICS_CERT_DIR/redis-exporter.crt" "$METRICS_CERT_DIR/redis-exporter.key" sslserver "$REDIS_PROMETHEUS_SERVER_NAME" exporter "$REDIS_EXPORTER_BIND_ADDRESS"
renew_one "$METRICS_CERT_DIR/node-exporter.crt" "$METRICS_CERT_DIR/node-exporter.key" sslserver "$REDIS_PROMETHEUS_SERVER_NAME" exporter "$REDIS_EXPORTER_BIND_ADDRESS"
renew_one "$METRICS_CERT_DIR/process-exporter.crt" "$METRICS_CERT_DIR/process-exporter.key" sslserver "$REDIS_PROMETHEUS_SERVER_NAME" exporter "$REDIS_EXPORTER_BIND_ADDRESS"
if [[ "$LOKI_CERTIFICATE_PRESENT" == 1 ]]; then
  renew_one "$CERT_DIR/loki-client/client.crt" "$CERT_DIR/loki-client/client.key" sslclient "$LOKI_CLIENT_DNS_NAME" loki
fi
if [[ "$REDIS_CERTIFICATES_CHANGED" == 1 ]] && systemctl is-active --quiet redis-native.service; then
  if ! systemctl restart redis-native.service || ! systemctl is-active --quiet redis-native.service; then
    echo 'Redis restart after certificate rotation failed; restoring previous certificates' >&2
    exit 1
  fi
fi
if [[ "$EXPORTER_CERTIFICATES_CHANGED" == 1 ]]; then
  if ! systemctl restart pay-core-redis-exporter.service pay-core-redis-node-exporter.service pay-core-redis-process-exporter.service; then
    echo 'Exporter restart after certificate rotation failed; restoring previous certificates' >&2
    exit 1
  fi
fi
if [[ "$LOKI_CERTIFICATES_CHANGED" == 1 ]] && systemctl is-active --quiet pay-core-redis-alloy.service; then
  if ! systemctl restart pay-core-redis-alloy.service || ! systemctl is-active --quiet pay-core-redis-alloy.service; then
    echo 'Alloy restart after Loki certificate rotation failed; restoring previous certificate' >&2
    exit 1
  fi
fi
rm -rf "$TMP_BACKUP"
