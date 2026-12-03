#!/usr/bin/env bash
set -euo pipefail

die() { printf 'PostgreSQL Roles Anywhere certificate renewal failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "must run as root"

CERT_DIR=/etc/pay-core/credentials/postgres-vm
CERT="$CERT_DIR/service.crt"
KEY="$CERT_DIR/service.key"
ROOT="$CERT_DIR/root-ca.pem"
INTERMEDIATE="$CERT_DIR/intermediate-ca.pem"
CA_URL=https://secretos.tail4eafc5.ts.net:9000
EXPECTED_DNS=postgres.tail4eafc5.ts.net
AWS_PROFILE_NAME=${AWS_PROFILE:-pay-core-postgres}
RENEW_BEFORE_SECONDS=${RENEW_BEFORE_SECONDS:-1296000}
LOCK_FILE=/run/lock/pay-core-postgres-rolesanywhere-renew.lock

for file in "$CERT" "$KEY" "$ROOT" "$INTERMEDIATE"; do
  [[ -s "$file" ]] || die "required identity or CA file is missing: $file"
done
[[ "$RENEW_BEFORE_SECONDS" =~ ^[0-9]+$ ]] && (( RENEW_BEFORE_SECONDS >= 3600 && RENEW_BEFORE_SECONDS <= 2592000 )) || die "renewal threshold must be 3600..2592000 seconds"

exec 9>"$LOCK_FILE"
flock -n 9 || die "another renewal is in progress"

OPENSSL=$(command -v openssl) || die "OpenSSL is missing"
STEP=$(command -v step) || die "step-cli is missing"
AWS=$(command -v aws) || die "AWS CLI is missing"

"$OPENSSL" x509 -in "$CERT" -noout -checkhost "$EXPECTED_DNS" >/dev/null 2>&1 || die "current certificate DNS SAN is invalid"
if "$OPENSSL" x509 -in "$CERT" -checkend "$RENEW_BEFORE_SECONDS" -noout >/dev/null 2>&1; then
  exit 0
fi

WORK_DIR=$(mktemp -d /run/pay-core-postgres-cert-renew.XXXXXX)
chmod 0700 "$WORK_DIR"
cleanup() { rm -rf -- "$WORK_DIR"; }
trap cleanup EXIT
NEW_CERT="$WORK_DIR/service.crt"

"$STEP" ca renew "$CERT" "$KEY" --ca-url "$CA_URL" --root "$ROOT" --out "$NEW_CERT" --force >/dev/null \
  || die "step-ca did not renew the certificate"
"$OPENSSL" verify -purpose sslclient -CAfile "$ROOT" -untrusted "$INTERMEDIATE" "$NEW_CERT" >/dev/null \
  || die "renewed certificate chain or client-auth purpose is invalid"
"$OPENSSL" x509 -in "$NEW_CERT" -noout -checkhost "$EXPECTED_DNS" >/dev/null 2>&1 \
  || die "renewed certificate SAN does not match $EXPECTED_DNS"
subject=$("$OPENSSL" x509 -in "$NEW_CERT" -noout -subject -nameopt RFC2253)
[[ "$subject" == *"CN=$EXPECTED_DNS"* ]] || die "renewed certificate CN is not the PostgreSQL VM identity"
"$OPENSSL" x509 -in "$NEW_CERT" -checkend "$RENEW_BEFORE_SECONDS" -noout >/dev/null \
  || die "renewed certificate is still inside the renewal window"
cert_public=$("$OPENSSL" x509 -in "$NEW_CERT" -pubkey -noout | "$OPENSSL" pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
key_public=$("$OPENSSL" pkey -in "$KEY" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
[[ -n "$cert_public" && "$cert_public" == "$key_public" ]] || die "renewed certificate does not match the local private key"

OLD_CERT="$WORK_DIR/service.old.crt"
cp -- "$CERT" "$OLD_CERT"
chmod 0644 "$OLD_CERT"
install -o root -g root -m 0644 "$NEW_CERT" "$CERT_DIR/service.crt.next"
mv -Tf "$CERT_DIR/service.crt.next" "$CERT"
if ! caller_arn=$(env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
  -u AWS_DEFAULT_PROFILE AWS_PROFILE="$AWS_PROFILE_NAME" "$AWS" sts get-caller-identity --query Arn --output text 2>/dev/null) \
  || [[ "$caller_arn" != arn:aws:sts::965010002417:assumed-role/pay-core-staging-postgres-vm/* ]]; then
  install -o root -g root -m 0644 "$OLD_CERT" "$CERT_DIR/service.crt.rollback"
  mv -Tf "$CERT_DIR/service.crt.rollback" "$CERT"
  die "renewed identity cannot assume its IAM Roles Anywhere role; previous certificate restored"
fi

printf 'Renewed PostgreSQL VM IAM Roles Anywhere certificate; private key remained on this host.\n'
