#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE="$SCRIPT_DIR/.env"

load_step_ca_env() {
  [[ -r "$ENV_FILE" ]] || return 0
  local line key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*($|#) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(AWS_REGION|AWS_SSM_PREFIX|STEP_CA_SECRET_PREFIX|STEP_CA_URL|STEP_CA_DNS_NAME|STEP_CA_BIND_ADDRESS|STEP_CA_PROVISIONER)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    value="${value#\"}"; value="${value%\"}"
    value="${value#\'}"; value="${value%\'}"
    [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
  done < "$ENV_FILE"
}

load_step_ca_env

# Required environment: AWS_REGION, AWS_SSM_PREFIX, STEP_CA_SECRET_PREFIX,
# STEP_CA_URL, STEP_CA_DNS_NAME, STEP_CA_BIND_ADDRESS, STEP_CA_PROVISIONER.
# Reads the allowed settings from .env next to this script (shell environment
# takes precedence). Alternatively, pass values explicitly, for example:
# sudo env AWS_REGION=us-east-1 AWS_SSM_PREFIX=/pay-core/staging \
#   STEP_CA_SECRET_PREFIX=pay-core/staging/step-ca \
#   STEP_CA_URL=https://secrets.example.ts.net \
#   STEP_CA_DNS_NAME=secrets.example.ts.net STEP_CA_BIND_ADDRESS=100.64.0.1 \
#   STEP_CA_PROVISIONER=pay-core-step-ca-admin \
#   bash infra/step-ca/install-step-ca.sh

die() { printf 'step-ca installation failed: %s\n' "$1" >&2; exit 1; }
log() { printf '  • %s\n' "$*"; }

[[ $(id -u) -eq 0 ]] || exec sudo env \
  AWS_REGION="${AWS_REGION:-}" \
  AWS_SSM_PREFIX="${AWS_SSM_PREFIX:-}" \
  STEP_CA_SECRET_PREFIX="${STEP_CA_SECRET_PREFIX:-}" \
  STEP_CA_URL="${STEP_CA_URL:-}" \
  STEP_CA_DNS_NAME="${STEP_CA_DNS_NAME:-}" \
  STEP_CA_BIND_ADDRESS="${STEP_CA_BIND_ADDRESS:-}" \
  STEP_CA_PROVISIONER="${STEP_CA_PROVISIONER:-}" \
  bash "$0" "$@"
[[ $# -eq 0 ]] || die "this installer takes configuration from environment variables"

AWS_REGION=${AWS_REGION:-}
AWS_SSM_PREFIX=${AWS_SSM_PREFIX:-}
STEP_CA_SECRET_PREFIX=${STEP_CA_SECRET_PREFIX:-}
STEP_CA_URL=${STEP_CA_URL:-}
STEP_CA_DNS_NAME=${STEP_CA_DNS_NAME:-}
STEP_CA_BIND_ADDRESS=${STEP_CA_BIND_ADDRESS:-}
STEP_CA_PROVISIONER=${STEP_CA_PROVISIONER:-}
for setting in AWS_REGION AWS_SSM_PREFIX STEP_CA_SECRET_PREFIX STEP_CA_URL STEP_CA_DNS_NAME STEP_CA_BIND_ADDRESS STEP_CA_PROVISIONER; do
  [[ -n "${!setting}" ]] || die "set $setting before running this installer"
done
[[ "$STEP_CA_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "STEP_CA_URL must be an HTTPS URL with a DNS host"
[[ "$STEP_CA_DNS_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || die "STEP_CA_DNS_NAME is invalid"
[[ "$STEP_CA_BIND_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "STEP_CA_BIND_ADDRESS must be an IPv4 interface address"
STEP_CA_URL_HOST=${STEP_CA_URL#https://}
STEP_CA_URL_HOST=${STEP_CA_URL_HOST%%:*}
[[ "$STEP_CA_URL_HOST" == "$STEP_CA_DNS_NAME" ]] || die "STEP_CA_URL host must match STEP_CA_DNS_NAME"
[[ "$STEP_CA_PROVISIONER" =~ ^[A-Za-z0-9._@+-]+$ ]] || die "STEP_CA_PROVISIONER contains unsupported characters"
[[ "$STEP_CA_SECRET_PREFIX" =~ ^[A-Za-z0-9/_+=.@-]{1,440}$ ]] || die "STEP_CA_SECRET_PREFIX is invalid"

for tool in aws docker jq openssl systemctl tailscale getent; do command -v "$tool" >/dev/null 2>&1 || die "$tool is required"; done
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required"
systemctl is-active --quiet docker.service || die "Docker Engine must be active"
TAILSCALE_IPV4=$(tailscale ip -4 2>/dev/null | head -n1)
[[ -n "$TAILSCALE_IPV4" && "$STEP_CA_BIND_ADDRESS" == "$TAILSCALE_IPV4" ]] || \
  die "STEP_CA_BIND_ADDRESS must be this VM's active Tailscale IPv4 address"
DNS_IPV4=$(getent ahostsv4 "$STEP_CA_DNS_NAME" | awk 'NR == 1 {print $1}' || true)
[[ "$DNS_IPV4" == "$TAILSCALE_IPV4" ]] || die "STEP_CA_DNS_NAME must resolve through MagicDNS to this VM's Tailscale IP"
AWS_VERSION=$(aws --version 2>&1 | awk '{print $1}')
[[ "$AWS_VERSION" == aws-cli/2.* ]] || die "AWS CLI v2 is required; found $AWS_VERSION"

awscli() {
  env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE -u AWS_DEFAULT_REGION \
    AWS_REGION="$AWS_REGION" AWS_DEFAULT_REGION="$AWS_REGION" aws "$@"
}
awscli sts get-caller-identity >/dev/null || die "EC2 instance-profile credentials are unavailable"

INSTALL_DIR=/etc/pay-core/step-ca
DATA_DIR=/var/lib/step-ca
RUNTIME_DIR=/run/step-ca
COMPOSE_FILE="$INSTALL_DIR/compose.yml"
ENV_FILE="$INSTALL_DIR/step-ca.env"
SECRET_REFRESHER=/usr/local/sbin/refresh-step-ca-secrets
CA_KEY_PASSWORD_SECRET="${STEP_CA_SECRET_PREFIX%/}/ca-key-password"
PROVISIONER_PASSWORD_SECRET="${STEP_CA_SECRET_PREFIX%/}/provisioner-password"

apt-get update -y >/dev/null
apt-get install -y jq openssl >/dev/null
install -d -o root -g root -m 0750 "$INSTALL_DIR"
install -d -o 1000 -g 1000 -m 0750 "$DATA_DIR"
install -d -o root -g 1000 -m 0750 "$RUNTIME_DIR"
install -o root -g root -m 0640 "$SCRIPT_DIR/compose.yml" "$COMPOSE_FILE"
install -o root -g root -m 0755 "$SCRIPT_DIR/refresh-secrets.sh" "$SECRET_REFRESHER"
install -o root -g root -m 0755 "$SCRIPT_DIR/sign-csr.sh" /usr/local/sbin/sign-step-ca-csr

ensure_password_secret() {
  local name=$1 password_file
  if awscli secretsmanager describe-secret --secret-id "$name" >/dev/null 2>&1; then return 0; fi
  password_file=$(mktemp "$RUNTIME_DIR/bootstrap.XXXXXX")
  chmod 0600 "$password_file"
  openssl rand -hex 32 > "$password_file"
  if ! awscli secretsmanager create-secret --name "$name" \
      --description "Encrypted step-ca staging credential" \
      --secret-string "file://$password_file" \
      --tags Key=ManagedBy,Value=pay-core-Step-CA >/dev/null; then
    rm -f "$password_file"
    die "cannot create required Secrets Manager secret $name"
  fi
  rm -f "$password_file"
}

ensure_password_secret "$CA_KEY_PASSWORD_SECRET"
ensure_password_secret "$PROVISIONER_PASSWORD_SECRET"
cat > "$ENV_FILE" <<EOF
STEP_CA_BIND_ADDRESS=$STEP_CA_BIND_ADDRESS
STEP_CA_DNS_NAME=$STEP_CA_DNS_NAME
STEP_CA_PROVISIONER=$STEP_CA_PROVISIONER
STEP_CA_URL=$STEP_CA_URL
EOF
chown root:root "$ENV_FILE"
chmod 0640 "$ENV_FILE"
"$SECRET_REFRESHER" "$AWS_REGION" "$CA_KEY_PASSWORD_SECRET" "$PROVISIONER_PASSWORD_SECRET"

if [[ ! -f "$DATA_DIR/config/ca.json" ]]; then
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" --profile init run --rm step-ca-init
fi
jq '.authority.claims = (.authority.claims // {}) | .authority.claims.minTLSCertDuration = "5m" | .authority.claims.maxTLSCertDuration = "720h" | .authority.claims.defaultTLSCertDuration = "720h"' \
  "$DATA_DIR/config/ca.json" > "$DATA_DIR/config/ca.json.tmp"
chown 1000:1000 "$DATA_DIR/config/ca.json.tmp"
chmod 0600 "$DATA_DIR/config/ca.json.tmp"
mv -f "$DATA_DIR/config/ca.json.tmp" "$DATA_DIR/config/ca.json"

cat > /etc/systemd/system/pay-core-step-ca.service <<EOF
[Unit]
Description=pay-core step-ca certificate authority in Docker
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=$SECRET_REFRESHER $AWS_REGION $CA_KEY_PASSWORD_SECRET $PROVISIONER_PASSWORD_SECRET
ExecStart=/usr/bin/docker compose --env-file $ENV_FILE -f $COMPOSE_FILE up --no-color
ExecStop=/usr/bin/docker compose --env-file $ENV_FILE -f $COMPOSE_FILE down
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable pay-core-step-ca.service >/dev/null
systemctl restart pay-core-step-ca.service

CA_HEALTHY=0
for attempt in $(seq 1 60); do
  if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" --profile cli run --rm --no-deps step-ca-cli \
      ca health --ca-url "$STEP_CA_URL" --root /home/step/certs/root_ca.crt >/dev/null 2>&1; then
    CA_HEALTHY=1
    break
  fi
  sleep 2
done
(( CA_HEALTHY == 1 )) || die "step-ca did not become healthy"

ROOT_PARAMETER="${AWS_SSM_PREFIX%/}/pki/step-ca/root-ca-pem"
INTERMEDIATE_PARAMETER="${AWS_SSM_PREFIX%/}/pki/step-ca/intermediate-ca-pem"
FINGERPRINT_PARAMETER="${AWS_SSM_PREFIX%/}/pki/step-ca/fingerprint"
URL_PARAMETER="${AWS_SSM_PREFIX%/}/pki/step-ca/url"
awscli ssm put-parameter --name "$ROOT_PARAMETER" --type String \
  --value "$(cat "$DATA_DIR/certs/root_ca.crt")" --overwrite >/dev/null
awscli ssm put-parameter --name "$INTERMEDIATE_PARAMETER" --type String \
  --value "$(cat "$DATA_DIR/certs/intermediate_ca.crt")" --overwrite >/dev/null
FINGERPRINT=$(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" --profile cli run --rm --no-deps step-ca-cli \
  certificate fingerprint /home/step/certs/root_ca.crt)
awscli ssm put-parameter --name "$FINGERPRINT_PARAMETER" --type String --value "$FINGERPRINT" --overwrite >/dev/null
awscli ssm put-parameter --name "$URL_PARAMETER" --type String --value "$STEP_CA_URL" --overwrite >/dev/null

log "step-ca is running at $STEP_CA_URL; public trust anchors were published to Parameter Store"
log "initial certificate CSRs can be signed on this CA host with sign-step-ca-csr"
