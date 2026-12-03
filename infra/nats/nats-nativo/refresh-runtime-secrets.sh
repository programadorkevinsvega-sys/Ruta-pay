#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf 'nats-secret-refresh: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die 'must run as root'
command -v aws >/dev/null 2>&1 || die 'AWS CLI v2 is required'

# Perfil canónico: pay-core-staging. El alias pay-core-staging-nats se mantiene
# por compatibilidad con instalaciones anteriores.
AWS_PROFILE=${NATS_AWS_PROFILE:-pay-core-staging}
NATS_DIR=/etc/pay-core/nats
CREDENTIALS_DIR=/etc/pay-core/credentials/nats

for group in nats nats-exporter node-exporter process-exporter nats-tls; do
  getent group "$group" >/dev/null || die "system group is missing: $group"
done
install -d -o root -g root -m 0755 /etc/pay-core
install -d -o root -g root -m 0755 "$NATS_DIR"
install -d -o root -g nats-tls -m 0750 "$CREDENTIALS_DIR"

validate_authorization_file() {
  local file=$1 deny_count user_count
  grep -Eq '^[[:space:]]*authorization[[:space:]]*[{:]' "$file" || die 'NATS authorization block is missing'
  grep -Eq '^[[:space:]]*default_permissions[[:space:]]*[{:]' "$file" || die 'default deny permissions are required'
  grep -Eq '^[[:space:]]*users[[:space:]]*:' "$file" || die 'at least one mTLS-mapped workload user is required'
  grep -Eq '^[[:space:]]*publish[[:space:]]*[{:]' "$file" || die 'explicit publish scopes are required'
  grep -Eq '^[[:space:]]*subscribe[[:space:]]*[{:]' "$file" || die 'explicit subscribe scopes are required'
  deny_count=$(grep -Eic 'deny:[[:space:]]*\[[[:space:]]*">"[[:space:]]*\]' "$file" || true)
  [[ "$deny_count" -ge 2 ]] || die 'default publish and subscribe must both deny all subjects'
  user_count=$(grep -Eic '^[[:space:]]*user:' "$file" || true)
  [[ "$user_count" -ge 1 ]] || die 'at least one workload identity is required'
  if grep -Eiq 'allow:[[:space:]]*\[[[:space:]]*">"[[:space:]]*\]' "$file"; then
    die 'unrestricted publish/subscribe permissions are not accepted'
  fi
}

fetch_secret() {
  local secret_name=$1 destination=$2 group=$3 temp_file
  temp_file=$(mktemp "${destination}.XXXXXX")
  if ! AWS_PROFILE="$AWS_PROFILE" aws secretsmanager get-secret-value \
    --secret-id "$secret_name" --query SecretString --output text > "$temp_file"; then
    rm -f "$temp_file"
    die "could not fetch required secret: $secret_name"
  fi
  [[ -s "$temp_file" ]] || { rm -f "$temp_file"; die "required secret is empty: $secret_name"; }
  if [[ "$destination" == "$NATS_DIR/authorization.conf" ]]; then
    validate_authorization_file "$temp_file"
  fi
  chown "root:$group" "$temp_file"
  chmod 0640 "$temp_file"
  mv -f "$temp_file" "$destination"
}

# Leer valor de un env-file sin ejecutarlo
read_env_value() {
  local file=$1 key=$2
  sed -n "s/^${key}=//p" "$file"
}

# Escribir web.yml para un exporter — nunca interpola $, escribe literalmente
write_web_yml() {
  local destination=$1 user=$2 hash=$3 cert=$4 key=$5 temp_file
  temp_file=$(mktemp "${destination}.XXXXXX")
  # printf evita cualquier interpretación del contenido por bash
  printf 'basic_auth_users:\n  "%s": "%s"\ntls_server_config:\n  cert_file: %s\n  key_file: %s\n  min_version: TLS12\n' \
    "$user" "$hash" "$cert" "$key" > "$temp_file"
  chown root:root "$temp_file"
  chmod 0644 "$temp_file"
  mv -f "$temp_file" "$destination"
}

# --- Cargar secrets desde AWS Secrets Manager ---
fetch_secret pay-core/staging/nats/authorization-runtime-v1 \
  "$NATS_DIR/authorization.conf" nats
fetch_secret pay-core/staging/nats/exporter-auth-runtime-v1 \
  "$CREDENTIALS_DIR/exporter-auth.env" nats-exporter
fetch_secret pay-core/staging/nats/node-exporter-auth-runtime-v1 \
  "$CREDENTIALS_DIR/node-exporter-auth.env" node-exporter
fetch_secret pay-core/staging/nats/process-exporter-auth-runtime-v1 \
  "$CREDENTIALS_DIR/process-exporter-auth.env" process-exporter

# --- Validar los valores cargados ---
# Acepta tanto $2a$ (bcrypt generado por htpasswd) como $2b$ (bcrypt generado por Python/Go)
for pair in \
  'NATS_EXPORTER_HTTP_USER|NATS_EXPORTER_HTTP_BCRYPT_PASSWORD|exporter-auth.env' \
  'NATS_NODE_EXPORTER_HTTP_USER|NATS_NODE_EXPORTER_HTTP_BCRYPT_PASSWORD|node-exporter-auth.env' \
  'NATS_PROCESS_EXPORTER_HTTP_USER|NATS_PROCESS_EXPORTER_HTTP_BCRYPT_PASSWORD|process-exporter-auth.env'; do
  IFS='|' read -r user_key hash_key file <<< "$pair"
  file="$CREDENTIALS_DIR/$file"
  user_value=$(read_env_value "$file" "$user_key")
  hash_value=$(read_env_value "$file" "$hash_key")
  [[ "$user_value" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "invalid exporter authentication username in $file"
  # $2a$ = htpasswd, $2b$ = Python bcrypt / Go bcrypt
  [[ "$hash_value" =~ ^\$2[ab]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || \
    die "invalid exporter bcrypt hash in $file (expected \$2a\$ or \$2b\$)"
done
validate_authorization_file "$NATS_DIR/authorization.conf"

# --- Regenerar web.yml sincronizados con los auth.env ---
# Esto garantiza que los hashes en web.yml siempre coincidan con los secrets
# de Secrets Manager, sin depender de una instalación previa.

NODE_USER=$(read_env_value "$CREDENTIALS_DIR/node-exporter-auth.env" \
  NATS_NODE_EXPORTER_HTTP_USER)
NODE_HASH=$(read_env_value "$CREDENTIALS_DIR/node-exporter-auth.env" \
  NATS_NODE_EXPORTER_HTTP_BCRYPT_PASSWORD)
write_web_yml \
  "$NATS_DIR/node-exporter-web.yml" \
  "$NODE_USER" "$NODE_HASH" \
  "$CREDENTIALS_DIR/node-exporter.crt" \
  "$CREDENTIALS_DIR/node-exporter.key"

PROCESS_USER=$(read_env_value "$CREDENTIALS_DIR/process-exporter-auth.env" \
  NATS_PROCESS_EXPORTER_HTTP_USER)
PROCESS_HASH=$(read_env_value "$CREDENTIALS_DIR/process-exporter-auth.env" \
  NATS_PROCESS_EXPORTER_HTTP_BCRYPT_PASSWORD)
write_web_yml \
  "$NATS_DIR/process-exporter-web.yml" \
  "$PROCESS_USER" "$PROCESS_HASH" \
  "$CREDENTIALS_DIR/process-exporter.crt" \
  "$CREDENTIALS_DIR/process-exporter.key"

# Recargar exporters si están corriendo para que tomen los nuevos hashes
for svc in nats-node-exporter.service nats-process-exporter.service; do
  if systemctl is-active --quiet "$svc"; then
    systemctl restart "$svc" || printf 'nats-secret-refresh: warning: could not restart %s\n' "$svc" >&2
  fi
done

printf 'NATS runtime authorization, exporter hashes and web.yml refreshed from Secrets Manager.\n'
