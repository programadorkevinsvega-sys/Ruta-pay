#!/usr/bin/env bash
set -euo pipefail

die() { printf 'step-ca certificate signing failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 3 ]] || die "expected identity, CSR path, and output certificate path"

IDENTITY=$1
CSR_PATH=$(realpath -- "$2")
OUTPUT_CERT=$3
COMPOSE_FILE=/etc/pay-core/step-ca/compose.yml
ENV_FILE=/etc/pay-core/step-ca/step-ca.env
REQUEST_ROOT=/run/step-ca/requests
ROOT_CERT=/var/lib/step-ca/certs/root_ca.crt
INTERMEDIATE_CERT=/var/lib/step-ca/certs/intermediate_ca.crt

[[ -r "$CSR_PATH" ]] || die "CSR is not readable"
openssl req -in "$CSR_PATH" -noout -verify >/dev/null 2>&1 || die "CSR signature is invalid"
SUBJECT=$(openssl req -in "$CSR_PATH" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
CSR_CN=$(sed -n 's/.*CN=\([^,]*\).*/\1/p' <<<"$SUBJECT")
CSR_SAN=$(openssl req -in "$CSR_PATH" -noout -text | awk '/X509v3 Subject Alternative Name/{getline; gsub(/^[[:space:]]+/, ""); print; exit}')
[[ -n "$CSR_CN" && -n "$CSR_SAN" ]] || die "CSR must include a common name and Subject Alternative Name"
case "$IDENTITY" in
  postgres-server)
    [[ "$CSR_CN" == localhost && "$CSR_SAN" == "IP Address:127.0.0.1" ]] || die "postgres-server CSR must be CN=localhost, SAN=IP:127.0.0.1"
    TOKEN_SUBJECT=localhost
    TOKEN_SAN=ip:127.0.0.1
    PURPOSE=sslserver
    ;;
  pgbouncer-client)
    [[ "$CSR_CN" == pgbouncer && "$CSR_SAN" == "DNS:pgbouncer" ]] || die "pgbouncer-client CSR must be CN=pgbouncer, SAN=DNS:pgbouncer"
    TOKEN_SUBJECT=pgbouncer
    TOKEN_SAN=dns:pgbouncer
    PURPOSE=sslclient
    ;;
  pgbouncer-server)
    [[ "$CSR_CN" =~ ^[A-Za-z0-9.-]+$ && "$CSR_SAN" == "DNS:$CSR_CN" ]] || die "pgbouncer-server CSR must use a DNS common name and matching DNS SAN"
    TOKEN_SUBJECT=$CSR_CN
    TOKEN_SAN="dns:$CSR_CN"
    PURPOSE=sslserver
    ;;
  redis-node-exporter)
    [[ "$CSR_CN" == redis.tail4eafc5.ts.net && "$CSR_SAN" == "DNS:redis.tail4eafc5.ts.net" ]] || die "redis-node-exporter CSR must use the exact Redis Tailscale DNS name as CN and sole SAN"
    TOKEN_SUBJECT=redis.tail4eafc5.ts.net
    TOKEN_SAN=redis.tail4eafc5.ts.net
    PURPOSE=sslserver
    ;;
  redis-process-exporter)
    [[ "$CSR_CN" == redis.tail4eafc5.ts.net && "$CSR_SAN" == "DNS:redis.tail4eafc5.ts.net" ]] || die "redis-process-exporter CSR must use the exact Redis Tailscale DNS name as CN and sole SAN"
    TOKEN_SUBJECT=redis.tail4eafc5.ts.net
    TOKEN_SAN=redis.tail4eafc5.ts.net
    PURPOSE=sslserver
    ;;
  secretos-node-exporter)
    [[ "$CSR_CN" == secretos.tail4eafc5.ts.net && "$CSR_SAN" == "DNS:secretos.tail4eafc5.ts.net" ]] || die "secretos-node-exporter CSR must use the exact secretos Tailscale DNS name as CN and sole SAN"
    TOKEN_SUBJECT=secretos.tail4eafc5.ts.net
    TOKEN_SAN=secretos.tail4eafc5.ts.net
    PURPOSE=sslserver
    ;;
  app-client-*)
    ROLE=${IDENTITY#app-client-}
    [[ "$ROLE" =~ ^[a-z_][a-z0-9_]{0,62}$ && "$CSR_CN" == "$ROLE" ]] || die "app-client identity must match its PostgreSQL role"
    EXPECTED_SAN="URI:spiffe://pay-core/postgresql/client/$ROLE"
    [[ "$CSR_SAN" == "$EXPECTED_SAN" ]] || die "app-client CSR URI SAN does not match its role"
    TOKEN_SUBJECT=$ROLE
    TOKEN_SAN="uri:spiffe://pay-core/postgresql/client/$ROLE"
    PURPOSE=sslclient
    ;;
  *) die "unsupported certificate identity: $IDENTITY" ;;
esac

REQUEST_ID="client-$(date -u +%Y%m%dT%H%M%SZ)-$$"
REQUEST_DIR="$REQUEST_ROOT/$REQUEST_ID"
install -d -o root -g 1000 -m 0770 "$REQUEST_DIR"
trap 'rm -rf -- "$REQUEST_DIR"' EXIT
install -o 1000 -g 1000 -m 0640 "$CSR_PATH" "$REQUEST_DIR/request.csr"
STEP_CA_URL=$(sed -n 's/^STEP_CA_URL=//p' "$ENV_FILE")
STEP_CA_PROVISIONER=$(sed -n 's/^STEP_CA_PROVISIONER=//p' "$ENV_FILE")
[[ -n "$STEP_CA_URL" && -n "$STEP_CA_PROVISIONER" ]] || die "step-ca environment is incomplete"

TOKEN_FILE="$REQUEST_DIR/token"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" --profile cli run --rm --no-deps step-ca-cli \
  ca token "$TOKEN_SUBJECT" --san "$TOKEN_SAN" --provisioner "$STEP_CA_PROVISIONER" \
  --provisioner-password-file /run/secrets/provisioner-password \
  --cnf-file "/requests/$REQUEST_ID/request.csr" --ca-url "$STEP_CA_URL" \
  --root /home/step/certs/root_ca.crt > "$TOKEN_FILE" || die "step-ca could not authorize this client identity"
TOKEN=$(<"$TOKEN_FILE")
[[ -n "$TOKEN" ]] || die "step-ca returned an empty one-time token"
docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" --profile cli run --rm --no-deps step-ca-cli \
  ca sign "/requests/$REQUEST_ID/request.csr" "/requests/$REQUEST_ID/certificate.pem" \
  --token "$TOKEN" --not-after=720h --ca-url "$STEP_CA_URL" \
  --root /home/step/certs/root_ca.crt >/dev/null || die "step-ca could not sign client CSR"
unset TOKEN
cat "$REQUEST_DIR/certificate.pem" "$INTERMEDIATE_CERT" > "$REQUEST_DIR/fullchain.pem"
openssl verify -purpose "$PURPOSE" -CAfile "$ROOT_CERT" -untrusted "$INTERMEDIATE_CERT" \
  "$REQUEST_DIR/certificate.pem" >/dev/null || die "issued certificate is not trusted for its intended purpose"
install -D -o root -g root -m 0644 "$REQUEST_DIR/fullchain.pem" "$OUTPUT_CERT"
printf 'Signed certificate for %s: %s\n' "$IDENTITY" "$OUTPUT_CERT"
printf 'Root CA certificate: %s\n' "$ROOT_CERT"
printf 'Copy the signed chain to the requesting host; retain its private key there.\n'
