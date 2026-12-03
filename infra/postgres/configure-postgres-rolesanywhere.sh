#!/usr/bin/env bash
set -euo pipefail

die() { printf 'PostgreSQL Roles Anywhere configuration failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || exec sudo -E bash "$0" "$@"
[[ $# -eq 0 ]] || die "this script takes no arguments"

SCRIPT_DIR=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ARCH=$(uname -m)
case "$ARCH" in
  x86_64) AWSCLI_ARCH=x86_64; HELPER_ARCH=X86_64; HELPER_SHA256=3553fdc515e5682541a9ebdd37031ec7f461169aa13ccbb6fbd5b7259644113d ;;
  aarch64|arm64) AWSCLI_ARCH=aarch64; HELPER_ARCH=Aarch64; HELPER_SHA256=b8a1800a9f483674a376170e1eabc0796a4ad3b7ac048670de9346975e9925dc ;;
  *) die "unsupported architecture for AWS CLI and Roles Anywhere helper: $ARCH" ;;
esac
if ! command -v aws >/dev/null 2>&1 || [[ "$(aws --version 2>&1)" != aws-cli/2.* ]]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y --no-install-recommends curl unzip >/dev/null
  AWSCLI_TMP=$(mktemp -d /run/aws-cli-install.XXXXXX)
  trap 'rm -rf -- "$AWSCLI_TMP"' EXIT
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWSCLI_ARCH}.zip" -o "$AWSCLI_TMP/awscliv2.zip"
  unzip -q "$AWSCLI_TMP/awscliv2.zip" -d "$AWSCLI_TMP"
  "$AWSCLI_TMP/aws/install" --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin --update >/dev/null
  rm -rf -- "$AWSCLI_TMP"
  trap - EXIT
fi
if [[ ! -x /usr/local/bin/aws_signing_helper ]]; then
  if ! command -v curl >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null
    apt-get install -y --no-install-recommends curl ca-certificates >/dev/null
  fi
  HELPER_TMP=$(mktemp /run/aws_signing_helper.XXXXXX)
  trap 'rm -f -- "$HELPER_TMP"' EXIT
  curl -fsSL "https://rolesanywhere.amazonaws.com/releases/1.8.6/${HELPER_ARCH}/Linux/Amzn2023/aws_signing_helper" -o "$HELPER_TMP"
  printf '%s  %s\n' "$HELPER_SHA256" "$HELPER_TMP" | sha256sum -c - >/dev/null || die "AWS signing helper checksum mismatch"
  install -o root -g root -m 0755 "$HELPER_TMP" /usr/local/bin/aws_signing_helper
  rm -f -- "$HELPER_TMP"
  trap - EXIT
fi
command -v aws >/dev/null 2>&1 || die "AWS CLI v2 installation failed"
[[ -x /usr/local/bin/aws_signing_helper ]] || die "aws_signing_helper installation failed"
[[ "$(aws --version 2>&1)" == aws-cli/2.* ]] || die "AWS CLI v2 is required"

CERT_DIR=/etc/pay-core/credentials/postgres-vm
CERT="$CERT_DIR/service.crt"
KEY="$CERT_DIR/service.key"
[[ -s "$CERT" && -s "$KEY" ]] || die "issue the PostgreSQL VM certificate with step-ca before configuring its AWS profile"
install -d -o root -g root -m 0700 /root/.aws "$CERT_DIR"
chown root:root "$KEY" "$CERT"
chmod 0600 "$KEY"
chmod 0644 "$CERT"

CONFIG_TMP=$(mktemp /root/.aws/.config.XXXXXX)
python3 - /root/.aws/config "$CONFIG_TMP" <<'PY'
import pathlib
import re
import sys

source, target = map(pathlib.Path, sys.argv[1:])
existing = source.read_text() if source.exists() else ""
lines = existing.splitlines()
kept = []
skip = False
for line in lines:
    match = re.fullmatch(r"\s*\[([^]]+)\]\s*", line)
    if match:
        skip = match.group(1) == "profile pay-core-postgres"
    if not skip:
        kept.append(line)
block = [
    "[profile pay-core-postgres]",
    "region = us-east-1",
    "credential_process = /usr/local/bin/aws_signing_helper credential-process --certificate /etc/pay-core/credentials/postgres-vm/service.crt --private-key /etc/pay-core/credentials/postgres-vm/service.key --trust-anchor-arn arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931 --profile-arn arn:aws:rolesanywhere:us-east-1:965010002417:profile/ba9e2a58-adbd-4bc9-a773-4f493fcd97f9 --role-arn arn:aws:iam::965010002417:role/pay-core-staging-postgres-vm --region us-east-1",
]
while kept and not kept[-1].strip():
    kept.pop()
target.write_text("\n".join(kept + ([""] if kept else []) + block) + "\n")
PY
chmod 0600 "$CONFIG_TMP"
mv -f "$CONFIG_TMP" /root/.aws/config

install -d -o root -g root -m 0755 "$CERT_DIR"
aws --profile pay-core-postgres ssm get-parameter --name /pay-core/staging/pki/step-ca/root-ca-pem --query Parameter.Value --output text > "$CERT_DIR/root-ca.pem.tmp"
aws --profile pay-core-postgres ssm get-parameter --name /pay-core/staging/pki/step-ca/intermediate-ca-pem --query Parameter.Value --output text > "$CERT_DIR/intermediate-ca.pem.tmp"
chown root:root "$CERT_DIR/root-ca.pem.tmp" "$CERT_DIR/intermediate-ca.pem.tmp"
chmod 0644 "$CERT_DIR/root-ca.pem.tmp" "$CERT_DIR/intermediate-ca.pem.tmp"
mv -f "$CERT_DIR/root-ca.pem.tmp" "$CERT_DIR/root-ca.pem"
mv -f "$CERT_DIR/intermediate-ca.pem.tmp" "$CERT_DIR/intermediate-ca.pem"

if ! command -v step >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null
  apt-get install -y --no-install-recommends curl gpg ca-certificates >/dev/null
  install -d -o root -g root -m 0755 /etc/apt/keyrings
  curl -fsSL https://packages.smallstep.com/keys/apt/repo-signing-key.gpg -o /etc/apt/keyrings/smallstep.asc
  cat > /etc/apt/sources.list.d/smallstep.sources <<'EOF'
Types: deb
URIs: https://packages.smallstep.com/stable/debian
Suites: debs
Components: main
Signed-By: /etc/apt/keyrings/smallstep.asc
EOF
  apt-get update -y >/dev/null
  apt-get install -y step-cli >/dev/null
fi

install -o root -g root -m 0755 "$SCRIPT_DIR/renew-postgres-rolesanywhere-cert.sh" /usr/local/sbin/renew-postgres-rolesanywhere-cert
install -o root -g root -m 0644 "$SCRIPT_DIR/systemd/pay-core-postgres-rolesanywhere-renew.service" /etc/systemd/system/pay-core-postgres-rolesanywhere-renew.service
install -o root -g root -m 0644 "$SCRIPT_DIR/systemd/pay-core-postgres-rolesanywhere-renew.timer" /etc/systemd/system/pay-core-postgres-rolesanywhere-renew.timer
systemctl daemon-reload
systemctl enable --now pay-core-postgres-rolesanywhere-renew.timer >/dev/null
aws --profile pay-core-postgres sts get-caller-identity --query Arn --output text | grep -F 'assumed-role/pay-core-staging-postgres-vm/' >/dev/null || die "the configured profile did not assume the expected staging PostgreSQL role"

printf 'Configured IAM Roles Anywhere for the PostgreSQL VM and enabled daily certificate renewal.\n'
