#!/usr/bin/env bash
set -euo pipefail

die() { printf 'step-ca secret refresh failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 3 ]] || die "expected AWS region, CA key password secret, and provisioner password secret"

AWS_REGION=$1
CA_SECRET=$2
PROVISIONER_SECRET=$3
AWS=$(command -v aws) || die "AWS CLI is missing"
install -d -o root -g 1000 -m 0750 /run/step-ca
exec 9>/run/lock/pay-core-step-ca-secrets-refresh.lock
flock -n 9 || die "another step-ca secret refresh is running"

CA_TMP=$(mktemp /run/step-ca/.ca-password.XXXXXX)
PROVISIONER_TMP=$(mktemp /run/step-ca/.provisioner-password.XXXXXX)
cleanup() { rm -f -- "$CA_TMP" "$PROVISIONER_TMP"; }
trap cleanup EXIT
chmod 0600 "$CA_TMP" "$PROVISIONER_TMP"

fetch_secret() {
  local name=$1 output=$2
  AWS_PROFILE=pay-core-staging "$AWS" --region "$AWS_REGION" secretsmanager get-secret-value \
      --secret-id "$name" --version-stage AWSCURRENT \
      --query SecretString --output text > "$output"
  [[ $(wc -c < "$output") -ge 32 ]] || die "step-ca password secret is missing or too short"
  tr -d '\r\n' < "$output" > "$output.clean"
  mv -f "$output.clean" "$output"
}

fetch_secret "$CA_SECRET" "$CA_TMP" || die "cannot read step-ca key password"
fetch_secret "$PROVISIONER_SECRET" "$PROVISIONER_TMP" || die "cannot read step-ca provisioner password"
chown root:1000 "$CA_TMP" "$PROVISIONER_TMP"
chmod 0440 "$CA_TMP" "$PROVISIONER_TMP"
mv -f "$CA_TMP" /run/step-ca/ca-key-password
mv -f "$PROVISIONER_TMP" /run/step-ca/provisioner-password
trap - EXIT
