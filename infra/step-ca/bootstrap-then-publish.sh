#!/usr/bin/env bash
# bootstrap-then-publish.sh
#
# Resuelve el bootstrap de step-ca en VMs fuera de AWS (InterServer):
#
#   Fase 1 — Bootstrap sin AWS:
#     Instala step-ca inicializando la CA solo con Docker.
#     No requiere credenciales AWS previas.
#     Genera contraseñas localmente y las guarda en /run/step-ca/.
#
#   Fase 2 — Publicar en AWS y activar Roles Anywhere:
#     Con el certificado raíz ya generado, crea el trust anchor en AWS.
#     Actualiza las trust policies de los roles para usar el ARN real.
#     Publica root-ca-pem, intermediate-ca-pem, fingerprint y url en SSM.
#     Habilita los perfiles de Roles Anywhere.
#
# Uso (en la VM de InterServer como root):
#
#   Fase 1 (sudo env pasa explícitamente los valores aunque sudo -E esté deshabilitado):
#     sudo env STEP_CA_DNS_NAME=secretos.taild1234.ts.net \
#       STEP_CA_BIND_ADDRESS=100.64.0.1 \
#       STEP_CA_PROVISIONER=pay-core-step-ca-admin \
#       bash infra/step-ca/bootstrap-then-publish.sh bootstrap
#     Lee configuración de .env junto a este script si no se pasa en el entorno
#     o como argumento. Las opciones de publish en terminal tienen prioridad.
#
#   Fase 2 (tras configurar aws-signing-helper y credenciales Roles Anywhere):
#     sudo bash infra/step-ca/bootstrap-then-publish.sh publish \
#       --region us-east-1 \
#       --ssm-prefix /pay-core/staging \
#       --trust-anchor-name pay-core-staging-step-ca \
#       --profile-arn arn:aws:rolesanywhere:us-east-1:965010002417:profile/f75fea0c-c48f-46bf-92ad-a0975811c3d8 \
#       --step-ca-role-arn arn:aws:iam::965010002417:role/pay-core-staging-step-ca-vm \
#       --postgres-role-arn arn:aws:iam::965010002417:role/pay-core-staging-postgres-vm \
#       --postgres-profile-arn arn:aws:rolesanywhere:us-east-1:965010002417:profile/ba9e2a58-adbd-4bc9-a773-4f493fcd97f9

set -euo pipefail

COMPOSE_FILE=/etc/pay-core/step-ca/compose.yml
DATA_DIR=/var/lib/step-ca
RUNTIME_DIR=/run/step-ca
SCRIPT_DIR=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE="$SCRIPT_DIR/.env"

die() { printf 'bootstrap-then-publish: %s\n' "$1" >&2; exit 1; }
log() { printf '  • %s\n' "$*"; }

load_bootstrap_env() {
  [[ -r "$ENV_FILE" ]] || return 0
  local line key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*($|#) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(STEP_CA_DNS_NAME|STEP_CA_BIND_ADDRESS|STEP_CA_PROVISIONER|STEP_CA_URL|AWS_REGION|AWS_SSM_PREFIX|TRUST_ANCHOR_NAME|STEP_CA_PROFILE_ARN|STEP_CA_ROLE_ARN|POSTGRES_ROLE_ARN|POSTGRES_PROFILE_ARN)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    value="${value#\"}"; value="${value%\"}"
    value="${value#\'}"; value="${value%\'}"
    [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
  done < "$ENV_FILE"
}

load_bootstrap_env

[[ $(id -u) -eq 0 ]] || exec sudo env \
  STEP_CA_DNS_NAME="${STEP_CA_DNS_NAME:-}" \
  STEP_CA_BIND_ADDRESS="${STEP_CA_BIND_ADDRESS:-}" \
  STEP_CA_PROVISIONER="${STEP_CA_PROVISIONER:-}" \
  STEP_CA_URL="${STEP_CA_URL:-}" \
  AWS_REGION="${AWS_REGION:-}" \
  AWS_SSM_PREFIX="${AWS_SSM_PREFIX:-}" \
  TRUST_ANCHOR_NAME="${TRUST_ANCHOR_NAME:-}" \
  STEP_CA_PROFILE_ARN="${STEP_CA_PROFILE_ARN:-}" \
  STEP_CA_ROLE_ARN="${STEP_CA_ROLE_ARN:-}" \
  POSTGRES_ROLE_ARN="${POSTGRES_ROLE_ARN:-}" \
  POSTGRES_PROFILE_ARN="${POSTGRES_PROFILE_ARN:-}" \
  bash "$0" "$@"
[[ $# -ge 1 ]] || die "usage: $0 bootstrap | publish [opciones]"

PHASE=$1; shift

##############################################################################
# FASE 1 — BOOTSTRAP LOCAL SIN AWS
##############################################################################
if [[ "$PHASE" == bootstrap ]]; then
  log "Verificando prerrequisitos"
  for tool in docker openssl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool es requerido"
  done
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 es requerido"
  systemctl is-active --quiet docker.service || die "Docker Engine debe estar activo"

  STEP_CA_DNS_NAME="${STEP_CA_DNS_NAME:-}"
  STEP_CA_PROVISIONER="${STEP_CA_PROVISIONER:-pay-core-step-ca-admin}"
  [[ -n "$STEP_CA_DNS_NAME" ]] || die "define STEP_CA_DNS_NAME (ej: secretos.taild1234.ts.net)"

  # The init container runs as UID/GID 1000; it needs directory traversal
  # to read the password files mounted from this host directory.
  install -d -o root -g 1000 -m 0750 "$RUNTIME_DIR"
  install -d -o 1000 -g 1000 -m 0750 "$DATA_DIR"

  if [[ ! -f "$RUNTIME_DIR/ca-key-password" ]]; then
    log "Generando contraseña de CA key (local, no en AWS aún)"
    openssl rand -hex 32 | tr -d '\n' > "$RUNTIME_DIR/ca-key-password"
    chmod 0440 "$RUNTIME_DIR/ca-key-password"
    chown root:1000 "$RUNTIME_DIR/ca-key-password"
  else
    log "Contraseña de CA key ya existe, reutilizando"
  fi

  if [[ ! -f "$RUNTIME_DIR/provisioner-password" ]]; then
    log "Generando contraseña de provisioner (local, no en AWS aún)"
    openssl rand -hex 32 | tr -d '\n' > "$RUNTIME_DIR/provisioner-password"
    chmod 0440 "$RUNTIME_DIR/provisioner-password"
    chown root:1000 "$RUNTIME_DIR/provisioner-password"
  else
    log "Contraseña de provisioner ya existe, reutilizando"
  fi

  # Normalize reused credentials too; failed earlier runs may have changed
  # their owner or mode. The init container reads them as UID/GID 1000:1000.
  chown root:1000 "$RUNTIME_DIR/ca-key-password" "$RUNTIME_DIR/provisioner-password"
  chmod 0440 "$RUNTIME_DIR/ca-key-password" "$RUNTIME_DIR/provisioner-password"

  if ! docker run --rm \
      -u 1000:1000 \
      -v "$RUNTIME_DIR:/mnt/step-ca:ro" \
      --entrypoint sh \
      smallstep/step-ca:0.30.2 \
      -c 'test -r /mnt/step-ca/ca-key-password && test -r /mnt/step-ca/provisioner-password'; then
    die "the step-ca container cannot read the bootstrap passwords from $RUNTIME_DIR; expected directory root:1000 mode 0750 and files root:1000 mode 0440"
  fi

  if [[ ! -f "$DATA_DIR/config/ca.json" ]]; then
    log "Inicializando step-ca con step ca init"
    STEP_CA_BIND_ADDRESS="${STEP_CA_BIND_ADDRESS:-0.0.0.0}"
    docker run --rm \
      -u 1000:1000 \
      -e STEPPATH=/home/step \
      -v "$DATA_DIR:/home/step" \
      -v "$RUNTIME_DIR:/run/step-ca:ro" \
      --entrypoint step \
      smallstep/step-ca:0.30.2 \
      ca init \
        --name "pay-core Staging" \
        --dns "$STEP_CA_DNS_NAME" \
        --address ":9000" \
        --provisioner "$STEP_CA_PROVISIONER" \
        --password-file /run/step-ca/ca-key-password \
        --provisioner-password-file /run/step-ca/provisioner-password
    log "step-ca inicializada"
  else
    log "step-ca ya está inicializada, saltando init"
  fi

  log ""
  log "Bootstrap completado."
  log "Certificado raíz disponible en: $DATA_DIR/certs/root_ca.crt"
  log ""
  log "Próximos pasos:"
  log "  1. Instala aws-signing-helper en esta VM"
  log "  2. Copia $DATA_DIR/certs/root_ca.crt a tu máquina local"
  log "  3. Ejecuta la fase 'publish' con las opciones indicadas"
  exit 0
fi

##############################################################################
# FASE 2 — PUBLICAR EN AWS Y ACTIVAR ROLES ANYWHERE
##############################################################################
if [[ "$PHASE" == publish ]]; then
  AWS_REGION="${AWS_REGION:-}"
  SSM_PREFIX="${AWS_SSM_PREFIX:-}"
  TRUST_ANCHOR_NAME="${TRUST_ANCHOR_NAME:-}"
  PROFILE_ARN="${STEP_CA_PROFILE_ARN:-}"
  STEP_CA_ROLE_ARN="${STEP_CA_ROLE_ARN:-}"
  POSTGRES_ROLE_ARN="${POSTGRES_ROLE_ARN:-}"
  POSTGRES_PROFILE_ARN="${POSTGRES_PROFILE_ARN:-}"

  while [[ $# -gt 0 ]]; do
    case $1 in
      --region)              AWS_REGION=$2;            shift 2 ;;
      --ssm-prefix)          SSM_PREFIX=$2;            shift 2 ;;
      --trust-anchor-name)   TRUST_ANCHOR_NAME=$2;     shift 2 ;;
      --profile-arn)         PROFILE_ARN=$2;           shift 2 ;;
      --step-ca-role-arn)    STEP_CA_ROLE_ARN=$2;      shift 2 ;;
      --postgres-role-arn)   POSTGRES_ROLE_ARN=$2;     shift 2 ;;
      --postgres-profile-arn) POSTGRES_PROFILE_ARN=$2; shift 2 ;;
      *) die "opción desconocida: $1" ;;
    esac
  done

  for v in AWS_REGION SSM_PREFIX TRUST_ANCHOR_NAME PROFILE_ARN STEP_CA_ROLE_ARN POSTGRES_ROLE_ARN POSTGRES_PROFILE_ARN; do
    [[ -n "${!v}" ]] || die "falta --$(echo "$v" | tr '[:upper:]' '[:lower:]' | tr '_' '-')"
  done

  [[ -f "$DATA_DIR/certs/root_ca.crt" ]] || die "root_ca.crt no existe en $DATA_DIR/certs/; ejecuta bootstrap primero"

  for tool in aws jq docker; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool es requerido"
  done

  awscli() {
    env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE \
      AWS_REGION="$AWS_REGION" AWS_DEFAULT_REGION="$AWS_REGION" aws "$@"
  }

  awscli sts get-caller-identity >/dev/null || die "credenciales AWS no disponibles"

  # Guardar contraseñas de bootstrap en Secrets Manager
  CA_SECRET="${SSM_PREFIX%/}/step-ca/ca-key-password"
  PROV_SECRET="${SSM_PREFIX%/}/step-ca/provisioner-password"

  for SECRET_NAME in "$CA_SECRET" "$PROV_SECRET"; do
    if awscli secretsmanager describe-secret --secret-id "$SECRET_NAME" >/dev/null 2>&1; then
      log "Secreto $SECRET_NAME ya existe, actualizando valor"
    else
      log "Creando secreto $SECRET_NAME en Secrets Manager"
    fi
  done

  awscli secretsmanager put-secret-value \
    --secret-id "$CA_SECRET" \
    --secret-string "$(cat $RUNTIME_DIR/ca-key-password)" \
    --region "$AWS_REGION" >/dev/null || \
  awscli secretsmanager create-secret \
    --name "$CA_SECRET" \
    --secret-string "$(cat $RUNTIME_DIR/ca-key-password)" \
    --tags Key=ManagedBy,Value=pay-core-Step-CA \
    --region "$AWS_REGION" >/dev/null
  log "Contraseña CA key publicada en Secrets Manager"

  awscli secretsmanager put-secret-value \
    --secret-id "$PROV_SECRET" \
    --secret-string "$(cat $RUNTIME_DIR/provisioner-password)" \
    --region "$AWS_REGION" >/dev/null || \
  awscli secretsmanager create-secret \
    --name "$PROV_SECRET" \
    --secret-string "$(cat $RUNTIME_DIR/provisioner-password)" \
    --tags Key=ManagedBy,Value=pay-core-Step-CA \
    --region "$AWS_REGION" >/dev/null
  log "Contraseña provisioner publicada en Secrets Manager"

  # Trust anchor, roles y perfiles ya fueron creados desde la máquina de administración.
  # La VM solo publica certificados y secretos.
  ROOT_CA_PEM=$(cat "$DATA_DIR/certs/root_ca.crt")
  TRUST_ANCHOR_ARN="arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931"
  log "Trust anchor y perfiles ya configurados (creados desde máquina de administración)"

  # Publicar parámetros en SSM
  log "Publicando certificados y URL en Parameter Store"
  FINGERPRINT=$(docker run --rm \
    -u 1000:1000 \
    -e STEPPATH=/home/step \
    -v "$DATA_DIR:/home/step:ro" \
    --entrypoint step \
    smallstep/step-ca:0.30.2 \
    certificate fingerprint /home/step/certs/root_ca.crt)

  awscli ssm put-parameter \
    --name "${SSM_PREFIX%/}/pki/step-ca/root-ca-pem" \
    --type String \
    --value "$ROOT_CA_PEM" \
    --overwrite >/dev/null
  awscli ssm put-parameter \
    --name "${SSM_PREFIX%/}/pki/step-ca/intermediate-ca-pem" \
    --type String \
    --value "$(cat $DATA_DIR/certs/intermediate_ca.crt)" \
    --overwrite >/dev/null
  awscli ssm put-parameter \
    --name "${SSM_PREFIX%/}/pki/step-ca/fingerprint" \
    --type String \
    --value "$FINGERPRINT" \
    --overwrite >/dev/null
  awscli ssm put-parameter \
    --name "${SSM_PREFIX%/}/pki/step-ca/url" \
    --type String \
    --value "${STEP_CA_URL:-https://${STEP_CA_DNS_NAME:-}:9000}" \
    --overwrite >/dev/null
  log "Parámetros publicados en SSM"

  log ""
  log "Publicación completada. Trust anchor ARN: $TRUST_ANCHOR_ARN"
  log ""
  log "Próximos pasos en cada VM:"
  log "  1. Instala aws_signing_helper:"
  log "     curl -Lo /usr/local/bin/aws_signing_helper \\"
  log "       https://rolesanywhere.amazonaws.com/releases/latest/X86_64/Linux/aws_signing_helper"
  log "     chmod +x /usr/local/bin/aws_signing_helper"
  log ""
  log "  2. En la VM de step-ca, configura ~/.aws/config:"
  log "     [profile pay-core-step-ca]"
  log "     credential_process = aws_signing_helper credential-process \\"
  log "       --certificate /etc/pay-core/credentials/step-ca-vm/service.crt \\"
  log "       --private-key /etc/pay-core/credentials/step-ca-vm/service.key \\"
  log "       --trust-anchor-arn $TRUST_ANCHOR_ARN \\"
  log "       --profile-arn $PROFILE_ARN \\"
  log "       --role-arn $STEP_CA_ROLE_ARN \\"
  log "       --endpoint https://rolesanywhere.us-east-1.amazonaws.com \\"
  log "       --region $AWS_REGION"
  log ""
  log "  3. En la VM de PostgreSQL, configura ~/.aws/config:"
  log "     [profile pay-core-postgres]"
  log "     credential_process = aws_signing_helper credential-process \\"
  log "       --certificate /etc/pay-core/credentials/postgres-vm/service.crt \\"
  log "       --private-key /etc/pay-core/credentials/postgres-vm/service.key \\"
  log "       --trust-anchor-arn $TRUST_ANCHOR_ARN \\"
  log "       --profile-arn $POSTGRES_PROFILE_ARN \\"
  log "       --role-arn $POSTGRES_ROLE_ARN \\"
  log "       --endpoint https://rolesanywhere.us-east-1.amazonaws.com \\"
  log "       --region $AWS_REGION"
  exit 0
fi

die "fase desconocida: $PHASE (usa bootstrap o publish)"
