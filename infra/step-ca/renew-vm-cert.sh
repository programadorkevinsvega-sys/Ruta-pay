#!/usr/bin/env bash
# Renueva el certificado mTLS de la VM actual usando el certificado vigente.
# Se ejecuta por el timer pay-core-renew-vm-cert.timer.
# Variables requeridas (leídas del entorno o de /etc/pay-core/step-ca/step-ca.env):
#   STEP_CA_URL       — URL HTTPS de step-ca, p.ej. https://secretos.tail4eafc5.ts.net:9000
#   VM_CERT_DIR       — directorio donde residen service.key y service.crt
#   VM_CERT_NOT_AFTER — vigencia del certificado renovado, p.ej. 720h (por defecto)
#   STEP_CA_PROVISIONER — nombre del provisioner JWK
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
ENV_FILE=/etc/pay-core/step-ca/step-ca.env

load_env() {
  [[ -r "$ENV_FILE" ]] || return 0
  local line key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*($|#) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(STEP_CA_URL|STEP_CA_PROVISIONER|VM_CERT_DIR|VM_CERT_NOT_AFTER)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    value="${value#\"}"; value="${value%\"}"
    value="${value#\'}"; value="${value%\'}"
    [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
  done < "$ENV_FILE"
}

load_env

die()  { printf 'renew-vm-cert: %s\n' "$1" >&2; exit 1; }
log()  { printf 'renew-vm-cert: %s\n' "$*"; }

[[ $(id -u) -eq 0 ]] || die "debe ejecutarse como root"

STEP_CA_URL=${STEP_CA_URL:-}
STEP_CA_PROVISIONER=${STEP_CA_PROVISIONER:-}
VM_CERT_DIR=${VM_CERT_DIR:-/etc/pay-core/credentials/step-ca-vm}
VM_CERT_NOT_AFTER=${VM_CERT_NOT_AFTER:-720h}

[[ -n "$STEP_CA_URL" ]]        || die "STEP_CA_URL no está definido"
[[ -n "$STEP_CA_PROVISIONER" ]] || die "STEP_CA_PROVISIONER no está definido"

CERT="$VM_CERT_DIR/service.crt"
KEY="$VM_CERT_DIR/service.key"
CSR="$VM_CERT_DIR/service.csr"

[[ -f "$CERT" ]] || die "certificado no encontrado: $CERT"
[[ -f "$KEY"  ]] || die "clave privada no encontrada: $KEY"

# Verificar cuántos días faltan para el vencimiento
EXPIRY=$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)
EXPIRY_EPOCH=$(date -d "$EXPIRY" +%s 2>/dev/null || date -j -f "%b %d %T %Y %Z" "$EXPIRY" +%s)
NOW_EPOCH=$(date +%s)
DAYS_LEFT=$(( (EXPIRY_EPOCH - NOW_EPOCH) / 86400 ))
log "certificado vence en ${DAYS_LEFT} días ($EXPIRY)"

# Renovar si quedan menos de 15 días
if (( DAYS_LEFT > 15 )); then
  log "renovación no necesaria todavía (umbral: 15 días)"
  exit 0
fi

log "renovando certificado..."

# Regenerar CSR con la clave existente y conservar la identidad DNS del leaf.
# La trust policy IAM valida tanto el CN como el SAN DNS.
SUBJECT=$(openssl x509 -in "$CERT" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
CERT_CN=$(openssl x509 -in "$CERT" -noout -subject -nameopt RFC2253 | sed -n 's/^subject=.*CN=\([^,]*\).*$/\1/p')
SAN_LINE=$(openssl x509 -in "$CERT" -noout -ext subjectAltName | sed -n '2{s/[[:space:]]//g;p}')
[[ "$CERT_CN" =~ ^[A-Za-z0-9.-]+$ && "$SAN_LINE" == "DNS:$CERT_CN" ]] || \
  die "the existing IAM identity certificate must have one DNS SAN matching its CN"
openssl req -new -key "$KEY" -subj "$SUBJECT" \
  -addext "subjectAltName=DNS:$CERT_CN" -out "$CSR"

# Copiar CSR al directorio de requests de step-ca-cli
REQUESTS_DIR=/run/step-ca/requests
install -d -o root -g 1000 -m 0775 "$REQUESTS_DIR"
cp "$CSR" "$REQUESTS_DIR/renew.csr"
chown 1000:1000 "$REQUESTS_DIR/renew.csr"

COMPOSE_FILE=/etc/pay-core/step-ca/compose.yml
ENV_FILE_COMPOSE=/etc/pay-core/step-ca/step-ca.env

# Firmar el nuevo certificado con step-ca-cli
docker compose \
  --env-file "$ENV_FILE_COMPOSE" \
  -f "$COMPOSE_FILE" \
  --profile cli run --rm --no-deps \
  step-ca-cli \
  ca sign \
  --ca-url "$STEP_CA_URL" \
  --root /home/step/certs/root_ca.crt \
  --provisioner "$STEP_CA_PROVISIONER" \
  --provisioner-password-file /run/secrets/provisioner-password \
  --not-after "$VM_CERT_NOT_AFTER" \
  /requests/renew.csr /requests/renew.crt

openssl x509 -in "$REQUESTS_DIR/renew.crt" -noout -subject -nameopt RFC2253 | \
  grep -F "CN=$CERT_CN" >/dev/null || die "renewed certificate CN changed"
openssl x509 -in "$REQUESTS_DIR/renew.crt" -noout -checkhost "$CERT_CN" >/dev/null 2>&1 || \
  die "renewed certificate DNS SAN changed"

# Instalar atómicamente el nuevo certificado
cp "$REQUESTS_DIR/renew.crt" "$VM_CERT_DIR/service.crt.new"
chmod 0644 "$VM_CERT_DIR/service.crt.new"
mv -f "$VM_CERT_DIR/service.crt.new" "$CERT"

# Limpiar archivos temporales
rm -f "$REQUESTS_DIR/renew.csr" "$REQUESTS_DIR/renew.crt" "$CSR"

log "certificado renovado — nuevo vencimiento:"
openssl x509 -in "$CERT" -noout -enddate
