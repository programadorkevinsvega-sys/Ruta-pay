#!/usr/bin/env bash
# install_all-2_postgres_pgbouncer_backup.sh
#
# Configura PostgreSQL nativo, PgBouncer y pgBackRest en Ubuntu/Debian.
# Las lecturas y escrituras usan el mismo clúster PostgreSQL "main".
# La alta disponibilidad requiere una réplica PostgreSQL en otra VM y no se
# simula creando un segundo clúster en este mismo host.
#
# Uso:
#   sudo bash install_all-2_postgres_pgbouncer_backup.sh [--no-restart] [--skip-backup]
#
# La VM usa credenciales temporales de IAM Roles Anywhere mediante
# AWS_PROFILE (por defecto pay-core-postgres); no se aceptan access keys
# permanentes. Los valores por defecto son la región y el prefijo de staging.
# AWS_SSM_PREFIX contiene parámetros: r2/account-id, r2/bucket,
# postgres/backup-cipher,
# postgres/tls-server-name, pki/step-ca/*, postgres/monitoring/prometheus-bind-address,
# postgres/secret-rotation-days y postgres/capacity/*.
# Las credenciales R2 se leen como SecureString desde
# ${AWS_SSM_PREFIX}/postgres/r2-credentials.
# La notificación de staging se configura en Alertmanager; Resend solo recibe
# la alerta de uso del disco PostgreSQL por encima del 90%.
# APP_DB, APP_USERS, STANZA, PGB_PORT y PGB_LISTEN pueden sobrescribir valores.
#
# Los roles existentes no se modifican. Sus credenciales deben existir como
# SecureString en Parameter Store.
# Las claves privadas se generan y permanecen en el host que las presenta.
# El secreto de cifrado pgBackRest es inmutable: rotarlo requiere migrar/verificar
# el repositorio cifrado completo.
# Reinicia Postgres (necesario para archive_mode y shared_buffers): --no-restart lo evita.
set -euo pipefail

log()  { printf '  • %s\n' "$*"; }
warn() { printf '  ! %s\n' "$*" >&2; }
die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || exec sudo -E bash "$0" "$@"
export DEBIAN_FRONTEND=noninteractive

SCRIPT_DIR=$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)
AWS_REGION="${AWS_REGION:-us-east-1}"
AWS_SSM_PREFIX="${AWS_SSM_PREFIX:-/pay-core/staging}"
AWS_PROFILE_NAME="${AWS_PROFILE:-pay-core-postgres}"

awscli() {
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    -u AWS_DEFAULT_PROFILE AWS_PROFILE="$AWS_PROFILE_NAME" AWS_REGION="$AWS_REGION" \
    AWS_DEFAULT_REGION="$AWS_REGION" aws "$@"
}

ssm_value() {
  local key=$1 required=$2 value
  value=$(awscli ssm get-parameter \
    --name "${AWS_SSM_PREFIX%/}/$key" \
    --query Parameter.Value \
    --output text 2>/dev/null || true)
  if [[ -z "$value" || "$value" == None ]]; then
    [[ "$required" == 0 ]] && return 0
    die "missing required Parameter Store value: ${AWS_SSM_PREFIX%/}/$key"
  fi
  printf '%s' "$value"
}

awscli sts get-caller-identity >/dev/null || die "IAM Roles Anywhere credentials are unavailable for profile $AWS_PROFILE_NAME"

APP_DB="${APP_DB:-$(ssm_value postgres/database-name 0)}"
APP_USERS="${APP_USERS:-$(ssm_value postgres/login-roles 0)}"
R2_ACCOUNT_ID="${R2_ACCOUNT_ID:-$(ssm_value r2/account-id 1)}"
R2_BUCKET="${R2_BUCKET:-$(ssm_value r2/bucket 1)}"
R2_CREDENTIAL_PARAMETER_NAME="${AWS_SSM_PREFIX%/}/postgres/r2-credentials"
BACKUP_CIPHER_PARAMETER_NAME="${AWS_SSM_PREFIX%/}/postgres/backup-cipher"
PG_TLS_SERVER_NAME="${PG_TLS_SERVER_NAME:-$(ssm_value postgres/tls-server-name 1)}"
APP_SECRET_PREFIX="${APP_SECRET_PREFIX:-$(ssm_value postgres/secret-prefix 1)}"
SECRET_ROTATION_DAYS="$(ssm_value postgres/secret-rotation-days 1)"
STEP_CA_URL="$(ssm_value pki/step-ca/url 1)"
STEP_CA_ROOT_PEM="$(ssm_value pki/step-ca/root-ca-pem 1)"
STEP_CA_INTERMEDIATE_PEM="$(ssm_value pki/step-ca/intermediate-ca-pem 1)"
PROMETHEUS_BIND_ADDRESS="$(ssm_value postgres/monitoring/prometheus-bind-address 1)"
POSTGRES_ENVIRONMENT="${AWS_SSM_PREFIX%/}"
POSTGRES_ENVIRONMENT="${POSTGRES_ENVIRONMENT##*/}"
POSTGRES_HOST_LABEL="${POSTGRES_HOST_LABEL:-$(hostname -s)}"
PROCESS_EXPORTER_PORT=9256
RESTORE_TEST_OVERHEAD_PERCENT="${RESTORE_TEST_OVERHEAD_PERCENT:-$(ssm_value postgres/restore-test/overhead-percent 0)}"
STANZA="${STANZA:-$(ssm_value postgres/stanza 0)}"
PGB_PORT="${PGB_PORT:-$(ssm_value postgres/pgbouncer-port 0)}"
APP_DB="${APP_DB:-app}"
APP_USERS="${APP_USERS:-app_user}"
STANZA="${STANZA:-main}"
PGB_PORT="${PGB_PORT:-6432}"

PG_CLIENT_REPLICAS_MAX="$(ssm_value postgres/capacity/client-replicas-max 1)"
PG_CLIENT_PROCESSES_PER_REPLICA="$(ssm_value postgres/capacity/client-processes-per-replica 1)"
PG_CLIENT_POOL_MAX="$(ssm_value postgres/capacity/client-pool-max 1)"
PG_WORKER_REPLICAS_MAX="$(ssm_value postgres/capacity/worker-replicas-max 1)"
PG_WORKER_PROCESSES_PER_REPLICA="$(ssm_value postgres/capacity/worker-processes-per-replica 1)"
PG_WORKER_POOL_MAX="$(ssm_value postgres/capacity/worker-pool-max 1)"
PG_QUEUE_BUFFER_PERCENT="$(ssm_value postgres/capacity/queue-buffer-percent 1)"
PGB_SERVER_CONNECTION_BUDGET="$(ssm_value postgres/capacity/server-connection-budget 1)"
PG_MAX_CONNECTIONS="$(ssm_value postgres/capacity/max-connections 1)"

PGB_MAX_CLIENT_CONN=0
PGB_DEFAULT_POOL_SIZE=0
TOTAL_CLIENT_POOL_BUDGET=0
PG_TUNING_MEMORY_MB=0

DO_RESTART=1
DO_BACKUP=1
for arg in "$@"; do
  case "$arg" in
    --no-restart)  DO_RESTART=0 ;;
    --skip-backup) DO_BACKUP=0 ;;
    -h|--help)     sed -n '2,26p' "$0"; exit 0 ;;
    *)             die "opción desconocida: $arg" ;;
  esac
done

# --------------------------------------------------------------- comprobaciones
command -v pg_lsclusters >/dev/null 2>&1 || die "PostgreSQL no está instalado (falta pg_lsclusters)"

CLUSTERS=$(pg_lsclusters -h)
MAIN_LINE=$(awk '$2=="main" && !s {print; s=1}' <<<"$CLUSTERS")
[ -n "$MAIN_LINE" ] || die "no encuentro el clúster 'main' (revisa: pg_lsclusters)"
read -r PGV _ P_PORT P_STATUS _ PGDATA _ <<<"$MAIN_LINE"
[ "$P_STATUS" = "online" ] || die "el clúster main no está online ($P_STATUS)"

[[ "$PGV" == 18 ]] || die "this installer requires PostgreSQL 18; found $PGV"

validate_uint() {
  local name=$1 value=$2 minimum=${3:-1}
  [[ "$value" =~ ^[0-9]+$ ]] || die "$name must be an integer"
  (( value >= minimum )) || die "$name must be at least $minimum"
}
for setting in \
  "PG_CLIENT_REPLICAS_MAX:$PG_CLIENT_REPLICAS_MAX" \
  "PG_CLIENT_PROCESSES_PER_REPLICA:$PG_CLIENT_PROCESSES_PER_REPLICA" \
  "PG_CLIENT_POOL_MAX:$PG_CLIENT_POOL_MAX" \
  "PG_WORKER_REPLICAS_MAX:$PG_WORKER_REPLICAS_MAX" \
  "PG_WORKER_PROCESSES_PER_REPLICA:$PG_WORKER_PROCESSES_PER_REPLICA" \
  "PG_WORKER_POOL_MAX:$PG_WORKER_POOL_MAX" \
  "PGB_SERVER_CONNECTION_BUDGET:$PGB_SERVER_CONNECTION_BUDGET" \
  "PG_MAX_CONNECTIONS:$PG_MAX_CONNECTIONS" \
  "SECRET_ROTATION_DAYS:$SECRET_ROTATION_DAYS"; do
  validate_uint "${setting%%:*}" "${setting#*:}"
done
for setting in \
  "PG_CLIENT_REPLICAS_MAX:$PG_CLIENT_REPLICAS_MAX" \
  "PG_WORKER_REPLICAS_MAX:$PG_WORKER_REPLICAS_MAX"; do
  (( ${setting#*:} <= 64 )) || die "${setting%%:*} must not exceed 64"
done
for setting in \
  "PG_CLIENT_PROCESSES_PER_REPLICA:$PG_CLIENT_PROCESSES_PER_REPLICA" \
  "PG_WORKER_PROCESSES_PER_REPLICA:$PG_WORKER_PROCESSES_PER_REPLICA"; do
  (( ${setting#*:} <= 256 )) || die "${setting%%:*} must not exceed 256"
done
for setting in \
  "PG_CLIENT_POOL_MAX:$PG_CLIENT_POOL_MAX" \
  "PG_WORKER_POOL_MAX:$PG_WORKER_POOL_MAX"; do
  (( ${setting#*:} <= 4096 )) || die "${setting%%:*} must not exceed 4096"
done
(( PG_MAX_CONNECTIONS <= 65535 )) || die "PG_MAX_CONNECTIONS must not exceed 65535"
(( PGB_SERVER_CONNECTION_BUDGET <= 65535 )) || die "server connection budget must not exceed 65535"
validate_uint PG_QUEUE_BUFFER_PERCENT "$PG_QUEUE_BUFFER_PERCENT" 0
if [[ -z "$RESTORE_TEST_OVERHEAD_PERCENT" ]]; then RESTORE_TEST_OVERHEAD_PERCENT=25; fi
validate_uint RESTORE_TEST_OVERHEAD_PERCENT "$RESTORE_TEST_OVERHEAD_PERCENT" 1
(( PG_QUEUE_BUFFER_PERCENT <= 200 )) || die "PG_QUEUE_BUFFER_PERCENT must not exceed 200"
[[ "$R2_ACCOUNT_ID" =~ ^[a-fA-F0-9]{32}$ ]] || die "R2 account ID must be 32 hexadecimal characters"
[[ "$R2_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "R2 bucket name is invalid"
[[ "$APP_SECRET_PREFIX" =~ ^/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || die "PostgreSQL credential parameter prefix is invalid"
(( ${#APP_SECRET_PREFIX} <= 900 )) || die "PostgreSQL credential parameter prefix is too long"
[[ "$APP_SECRET_PREFIX" == "${AWS_SSM_PREFIX%/}/postgres/credentials" ]] ||
  die "PostgreSQL login credentials must use the staging credentials Parameter Store path"
[[ "$PGB_PORT" =~ ^[0-9]+$ ]] && (( PGB_PORT >= 1024 && PGB_PORT <= 65535 )) || die "PgBouncer port is invalid"
[[ "$STEP_CA_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "step-ca URL must be HTTPS with a DNS host"
[[ "$POSTGRES_ENVIRONMENT" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,31}$ ]] || die "AWS_SSM_PREFIX must end with a valid environment name"
[[ "$POSTGRES_HOST_LABEL" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ ]] || die "POSTGRES_HOST_LABEL is invalid"
[[ "$STANZA" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}$ ]] || die "PostgreSQL stanza name is invalid"
command -v tailscale >/dev/null 2>&1 || die "Tailscale must be installed and connected on the PostgreSQL VM"
STEP_CA_HOST=${STEP_CA_URL#https://}
STEP_CA_HOST=${STEP_CA_HOST%%:*}
STEP_CA_IPV4=$(getent ahostsv4 "$STEP_CA_HOST" | awk 'NR == 1 {print $1}' || true)
[[ -n "$STEP_CA_IPV4" ]] || die "step-ca MagicDNS name does not resolve to IPv4"
STEP_CA_ROUTE_DEVICE=$(ip route get "$STEP_CA_IPV4" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}' || true)
PG_TAILSCALE_IPV4=$(tailscale ip -4 2>/dev/null | head -n1)
if [[ "$STEP_CA_IPV4" == "$PG_TAILSCALE_IPV4" ]]; then
  [[ "$STEP_CA_ROUTE_DEVICE" == lo ]] || die "local step-ca URL must resolve to this VM's Tailscale IP"
else
  [[ "$STEP_CA_ROUTE_DEVICE" == tailscale0 ]] || die "step-ca URL must route through tailscale0, not a public interface"
fi
[[ "$PROMETHEUS_BIND_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Prometheus bind address must be an IPv4 interface address"
[[ "$STEP_CA_ROOT_PEM" == *"BEGIN CERTIFICATE"* && "$STEP_CA_INTERMEDIATE_PEM" == *"BEGIN CERTIFICATE"* ]] || die "step-ca public trust certificates are invalid"
R2_CREDENTIAL_PARAMETER_TYPE=$(awscli ssm get-parameter \
  --name "$R2_CREDENTIAL_PARAMETER_NAME" \
  --query Parameter.Type \
  --output text) || die "R2 credential parameter is missing or inaccessible"
[[ "$R2_CREDENTIAL_PARAMETER_TYPE" == SecureString ]] || \
  die "R2 credentials must be stored as an SSM SecureString"
BACKUP_CIPHER_PARAMETER_TYPE=$(awscli ssm get-parameter \
  --name "$BACKUP_CIPHER_PARAMETER_NAME" \
  --query Parameter.Type \
  --output text) || die "pgBackRest cipher parameter is missing or inaccessible"
[[ "$BACKUP_CIPHER_PARAMETER_TYPE" == SecureString ]] || \
  die "pgBackRest cipher must be stored as an SSM SecureString"

CPU_COUNT=$(nproc)
TOTAL_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
CLIENT_POOL_DEMAND=$(( PG_CLIENT_REPLICAS_MAX * PG_CLIENT_PROCESSES_PER_REPLICA * PG_CLIENT_POOL_MAX ))
WORKER_POOL_DEMAND=$(( PG_WORKER_REPLICAS_MAX * PG_WORKER_PROCESSES_PER_REPLICA * PG_WORKER_POOL_MAX ))
TOTAL_CLIENT_POOL_BUDGET=$(( CLIENT_POOL_DEMAND + WORKER_POOL_DEMAND ))
PGB_MAX_CLIENT_CONN=$(( TOTAL_CLIENT_POOL_BUDGET + (TOTAL_CLIENT_POOL_BUDGET * PG_QUEUE_BUFFER_PERCENT + 99) / 100 + 50 ))
PGB_DEFAULT_POOL_SIZE=$(( PGB_SERVER_CONNECTION_BUDGET < CPU_COUNT * 8 ? PGB_SERVER_CONNECTION_BUDGET : CPU_COUNT * 8 ))
(( PGB_DEFAULT_POOL_SIZE >= 1 )) || die "PgBouncer pool size resolved below one"
(( PGB_MAX_CLIENT_CONN <= 65536 )) || die "calculated PgBouncer client limit exceeds the safe file-descriptor ceiling"
(( PGB_SERVER_CONNECTION_BUDGET + 30 < PG_MAX_CONNECTIONS )) || die "server connection budget leaves insufficient PostgreSQL admin and maintenance reserve"
[[ "$TOTAL_MB" -ge 2048 ]] || die "at least 2 GiB RAM is required"

declare -A APP_USER_SEEN=()
for u in ${APP_USERS//,/ }; do
  [[ "$u" =~ ^[a-z_][a-z0-9_]*$ ]] || die "invalid PostgreSQL application role: '$u'"
  (( ${#u} <= 63 )) || die "application role name exceeds PostgreSQL's 63-byte identifier limit"
  [[ "$u" != pgbouncer_admin ]] || die "pgbouncer_admin is reserved and cannot be an application role"
  [[ -z "${APP_USER_SEEN[$u]:-}" ]] || die "duplicate application role configured: $u"
  APP_USER_SEEN[$u]=1
done
for u in "$APP_DB" pgbouncer_admin; do
  [[ "$u" =~ ^[a-z_][a-z0-9_]*$ ]] || die "nombre no válido: '$u' (usa minúsculas, números y _)"
done

SB_P=$(( TOTAL_MB / 4 ));  ECS_P=$(( TOTAL_MB / 2 ))
MWM=$(( TOTAL_MB / 64 ))
(( MWM >= 64 )) || MWM=64

echo "=== PostgreSQL $PGV :$P_PORT | RAM ${TOTAL_MB} MB | CPU ${CPU_COUNT} ==="
echo "=== PgBouncer: clients=$PGB_MAX_CLIENT_CONN | backend_budget=$PGB_SERVER_CONNECTION_BUDGET | pool_size=$PGB_DEFAULT_POOL_SIZE ==="
echo "=== Client pool capacity: $CLIENT_POOL_DEMAND runtime + $WORKER_POOL_DEMAND worker ==="

psqlp() {  # psqlp <puerto> [args de psql]
  local port=$1; shift
  runuser -u postgres -- psql -p "$port" -X -v ON_ERROR_STOP=1 -At "$@"
}

wait_ready() {  # wait_ready <puerto>
  local i
  for i in $(seq 1 90); do
    if pg_isready -q -p "$1"; then return 0; fi
    sleep 1
  done
  die "Postgres no respondió en el puerto $1 tras reiniciar"
}

# ------------------------------------------------------------------- paquetes
log "instalando PostgreSQL TLS, PgBouncer, pgBackRest y herramientas de verificación..."
apt-get update -y >/dev/null
apt-get install -y pgbouncer pgbackrest postgresql-contrib-18 python3 openssl jq cron curl >/dev/null
command -v aws >/dev/null 2>&1 || die "install AWS CLI v2 and configure IAM Roles Anywhere profile $AWS_PROFILE_NAME before continuing"
AWS_VERSION=$(aws --version 2>&1 | awk '{print $1}')
[[ "$AWS_VERSION" == aws-cli/2.* ]] || die "AWS CLI v2 is required; found $AWS_VERSION"
command -v docker >/dev/null 2>&1 || die "Docker Engine is required for node-exporter and the step-ca renewal client"
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required"
systemctl is-active --quiet docker.service || die "Docker service must be active"
PGB_VER=$(pgbouncer --version 2>&1 | grep -m1 -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || echo "0")
dpkg --compare-versions "$PGB_VER" ge 1.26.1 || die "PgBouncer 1.26.1 or newer is required for security fixes and connection-limit settings; found $PGB_VER"

case "$(uname -m)" in
  x86_64)
    PROCESS_EXPORTER_ARCH=amd64
    PROCESS_EXPORTER_SHA256=6d274cca5e94c6a25e55ec05762a472561859ce0a05b984aaedb67dd857ceee2
    ;;
  aarch64|arm64)
    PROCESS_EXPORTER_ARCH=arm64
    PROCESS_EXPORTER_SHA256=4a2502f290323e57eeeb070fc10e64047ad0cd838ae5a1b347868f75667b5ab0
    ;;
  *) die "unsupported architecture for process-exporter: $(uname -m)" ;;
esac
PROCESS_EXPORTER_ARCHIVE="process-exporter-0.8.7.linux-${PROCESS_EXPORTER_ARCH}.tar.gz"
PROCESS_EXPORTER_WORK=$(mktemp -d /run/pay-core-postgres-process-exporter.XXXXXX)
curl --fail --silent --show-error --location \
  "https://github.com/ncabatoff/process-exporter/releases/download/v0.8.7/$PROCESS_EXPORTER_ARCHIVE" \
  --output "$PROCESS_EXPORTER_WORK/$PROCESS_EXPORTER_ARCHIVE" ||
  { rm -rf -- "$PROCESS_EXPORTER_WORK"; die "cannot download pinned process-exporter release"; }
printf '%s  %s\n' "$PROCESS_EXPORTER_SHA256" "$PROCESS_EXPORTER_WORK/$PROCESS_EXPORTER_ARCHIVE" |
  sha256sum --check --status ||
  { rm -rf -- "$PROCESS_EXPORTER_WORK"; die "process-exporter archive checksum verification failed"; }
tar -xzf "$PROCESS_EXPORTER_WORK/$PROCESS_EXPORTER_ARCHIVE" --no-same-owner --no-same-permissions -C "$PROCESS_EXPORTER_WORK" ||
  { rm -rf -- "$PROCESS_EXPORTER_WORK"; die "cannot extract verified process-exporter archive"; }
PROCESS_EXPORTER_BINARY=$(find "$PROCESS_EXPORTER_WORK" -type f -name process-exporter -print -quit)
[[ -n "$PROCESS_EXPORTER_BINARY" ]] ||
  { rm -rf -- "$PROCESS_EXPORTER_WORK"; die "process-exporter binary is missing from verified archive"; }
install -o root -g root -m 0755 "$PROCESS_EXPORTER_BINARY" /usr/local/bin/process-exporter ||
  { rm -rf -- "$PROCESS_EXPORTER_WORK"; die "cannot install process-exporter"; }
rm -rf -- "$PROCESS_EXPORTER_WORK"
if ! getent group postgres-process-exporter >/dev/null; then
  groupadd --system postgres-process-exporter
fi
if ! id postgres-process-exporter >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin \
    --gid postgres-process-exporter postgres-process-exporter
fi

# ------------------------------------------------------------------ pgBackRest
PGBR_CONF=/etc/pgbackrest/pgbackrest.conf
PGBR_BIN=$(command -v pgbackrest)
PGBR_WRAPPER=/usr/local/sbin/pgbackrest-with-runtime-secrets
R2_CREDENTIAL_HELPER=/usr/local/libexec/pgbackrest-r2-credentials.py
RUNTIME_SECRET_REFRESHER=/usr/local/sbin/refresh-pgbackrest-runtime-secrets
CERT_RENEWER=/usr/local/sbin/renew-postgres-mtls-certificates
USERLIST_REFRESHER=/usr/local/sbin/refresh-pgbouncer-userlist
RESTORE_VERIFIER=/usr/local/sbin/verify-pgbackrest-restore
METRICS_COLLECTOR=/usr/local/sbin/collect-postgres-prometheus-metrics
SECRET_ROTATOR=/usr/local/sbin/rotate-postgres-login-secrets
BACKUP_MARKER=/usr/local/sbin/mark-pgbackrest-backup-success
POSTGRES_INFRA_DIR=/etc/pay-core/postgres
install -d -o root -g root -m 0755 /usr/local/libexec
mkdir -p /etc/pgbackrest /var/spool/pgbackrest "$POSTGRES_INFRA_DIR" /var/lib/node_exporter/textfile_collector /etc/postgresql/tls
chown postgres:postgres /var/spool/pgbackrest
install -o root -g root -m 0755 "$SCRIPT_DIR/pgbackrest-with-runtime-secrets.sh" "$PGBR_WRAPPER"
install -o root -g root -m 0755 "$SCRIPT_DIR/pgbackrest-r2-credentials.py" "$R2_CREDENTIAL_HELPER"
install -o root -g root -m 0755 "$SCRIPT_DIR/refresh-runtime-secrets.sh" "$RUNTIME_SECRET_REFRESHER"
install -o root -g root -m 0755 "$SCRIPT_DIR/renew-mtls-certificates.sh" "$CERT_RENEWER"
install -o root -g root -m 0755 "$SCRIPT_DIR/refresh-pgbouncer-userlist.sh" "$USERLIST_REFRESHER"
install -o root -g root -m 0755 "$SCRIPT_DIR/verify-backup-restore.sh" "$RESTORE_VERIFIER"
install -o root -g root -m 0755 "$SCRIPT_DIR/collect-postgres-prometheus-metrics.sh" "$METRICS_COLLECTOR"
install -o root -g root -m 0755 "$SCRIPT_DIR/rotate-postgres-login-secrets.sh" "$SECRET_ROTATOR"
install -o root -g root -m 0755 "$SCRIPT_DIR/mark-backup-success.sh" "$BACKUP_MARKER"
install -o root -g root -m 0640 "$SCRIPT_DIR/compose.node-exporter.yml" "$POSTGRES_INFRA_DIR/compose.node-exporter.yml"
install -o root -g postgres-process-exporter -m 0640 "$SCRIPT_DIR/process-exporter.yml" "$POSTGRES_INFRA_DIR/process-exporter.yml"
install -o root -g root -m 0640 "$SCRIPT_DIR/prometheus-postgres.rules.yml" "$POSTGRES_INFRA_DIR/prometheus-postgres.rules.yml"
install -o root -g root -m 0640 "$SCRIPT_DIR/prometheus-postgres-scrape.yml.tmpl" "$POSTGRES_INFRA_DIR/prometheus-postgres-scrape.yml.tmpl"
install -o root -g root -m 0640 "$SCRIPT_DIR/grafana-postgres-dashboard.json" "$POSTGRES_INFRA_DIR/grafana-postgres-dashboard.json"
install -o root -g root -m 0640 "$SCRIPT_DIR/alertmanager-postgres-route.yml.tmpl" "$POSTGRES_INFRA_DIR/alertmanager-postgres-route.yml.tmpl"
POSTGRES_SCRAPE_TMP=$(mktemp "$POSTGRES_INFRA_DIR/.prometheus-scrape.XXXXXX")
sed \
  -e "s|__POSTGRES_PROMETHEUS_BIND_ADDRESS__|$PROMETHEUS_BIND_ADDRESS|g" \
  -e "s|__POSTGRES_ENVIRONMENT__|$POSTGRES_ENVIRONMENT|g" \
  -e "s|__POSTGRES_HOST_LABEL__|$POSTGRES_HOST_LABEL|g" \
  "$SCRIPT_DIR/prometheus-postgres-scrape.yml.tmpl" > "$POSTGRES_SCRAPE_TMP"
install -o root -g root -m 0640 "$POSTGRES_SCRAPE_TMP" \
  "$POSTGRES_INFRA_DIR/prometheus-postgres-scrape.yml"
rm -f -- "$POSTGRES_SCRAPE_TMP"
PROCESS_EXPORTER_UNIT_TMP=$(mktemp "$POSTGRES_INFRA_DIR/.process-exporter-unit.XXXXXX")
sed \
  -e "s|__PROCESS_EXPORTER_BIND_ADDRESS__|$PROMETHEUS_BIND_ADDRESS|g" \
  -e "s|__PROCESS_EXPORTER_PORT__|$PROCESS_EXPORTER_PORT|g" \
  "$SCRIPT_DIR/process-exporter.service.tmpl" > "$PROCESS_EXPORTER_UNIT_TMP"
install -o root -g root -m 0644 "$PROCESS_EXPORTER_UNIT_TMP" \
  /etc/systemd/system/pay-core-postgres-process-exporter.service
rm -f -- "$PROCESS_EXPORTER_UNIT_TMP"
[[ ! -f "$PGBR_CONF" ]] || cp -a "$PGBR_CONF" "$PGBR_CONF.bak-$(date +%Y%m%d-%H%M%S)"

R2_PREFIX="pgbackrest/$(hostname -s)/$STANZA/"
R2_REPO_PATH="/pgbackrest/$(hostname -s)/$STANZA"
"$RUNTIME_SECRET_REFRESHER" "$AWS_REGION" "$R2_CREDENTIAL_PARAMETER_NAME" "$BACKUP_CIPHER_PARAMETER_NAME"

printf '%s\n%s\n' "$STEP_CA_INTERMEDIATE_PEM" "$STEP_CA_ROOT_PEM" > /etc/postgresql/tls/ca-bundle.pem
printf '%s\n' "$STEP_CA_ROOT_PEM" > /etc/postgresql/tls/root-ca.pem
chown root:postgres /etc/postgresql/tls/ca-bundle.pem
chown root:postgres /etc/postgresql/tls/root-ca.pem
chmod 0644 /etc/postgresql/tls/ca-bundle.pem
chmod 0644 /etc/postgresql/tls/root-ca.pem
"$CERT_RENEWER" "$STEP_CA_URL" "$PG_TLS_SERVER_NAME"

REPO_CFG="repo1-type=s3
repo1-s3-bucket=$R2_BUCKET
repo1-s3-endpoint=$R2_ACCOUNT_ID.r2.cloudflarestorage.com
repo1-s3-region=auto
repo1-s3-uri-style=path
repo1-s3-key-type=process
repo1-s3-process-cmd=$R2_CREDENTIAL_HELPER
repo1-s3-process-cmd=$R2_ACCOUNT_ID
repo1-s3-process-cmd=$R2_BUCKET
repo1-s3-process-cmd=$R2_PREFIX
repo1-path=$R2_REPO_PATH"

cat > "$PGBR_CONF" <<EOF
[global]
$REPO_CFG
repo1-cipher-type=aes-256-cbc
repo1-retention-full=4
repo1-retention-diff=7
compress-type=zst
compress-level=3
process-max=2
start-fast=y
delta=y
archive-async=y
spool-path=/var/spool/pgbackrest
log-level-console=info
log-level-file=detail

[$STANZA]
pg1-path=$PGDATA
pg1-port=$P_PORT
pg1-socket-path=/var/run/postgresql
EOF
chown root:postgres "$PGBR_CONF"
chmod 640 "$PGBR_CONF"
log "escrito $PGBR_CONF"

PGBR=("$PGBR_WRAPPER" --config="$PGBR_CONF" --stanza="$STANZA")

# ------------------------------------------------------------ ajuste de Postgres
preload_for() {  # preload_for <puerto>
  local cur
  cur=$(psqlp "$1" -c "SHOW shared_preload_libraries" 2>/dev/null || true)
  case ",$cur," in
    *,pg_stat_statements,*) echo "$cur" ;;
    ,,)                     echo "pg_stat_statements" ;;
    *)                      echo "$cur,pg_stat_statements" ;;
  esac
}

write_tuning() {  # write_tuning <clúster> <puerto> <shared_buffers_mb> <eff_cache_mb>
  local cl=$1 port=$2 sb=$3 ecs=$4
  local dir="/etc/postgresql/$PGV/$cl/conf.d"
  local pre
  pre=$(preload_for "$port")
  mkdir -p "$dir"
  {
    cat <<EOF
# Generado por install_all-2_postgres_pgbouncer_backup.sh (se regenera al repetirlo)
max_connections = $PG_MAX_CONNECTIONS
shared_buffers = ${sb}MB
effective_cache_size = ${ecs}MB
work_mem = 4MB
maintenance_work_mem = ${MWM}MB
huge_pages = try
wal_compression = on
min_wal_size = 1GB
max_wal_size = 4GB
checkpoint_timeout = 15min
checkpoint_completion_target = 0.9
random_page_cost = 1.1
effective_io_concurrency = 200
max_worker_processes = 4
max_parallel_workers = 2
max_parallel_workers_per_gather = 1
idle_in_transaction_session_timeout = 5min
ssl = on
ssl_min_protocol_version = 'TLSv1.2'
ssl_cert_file = '/etc/postgresql/tls/current/postgres-server.pem'
ssl_key_file = '/etc/postgresql/tls/current/postgres-server.key'
ssl_ca_file = '/etc/postgresql/tls/ca-bundle.pem'
shared_preload_libraries = '$pre'
log_min_duration_statement = 1000
log_checkpoints = on
log_lock_waits = on
log_temp_files = 10MB
log_line_prefix = '%m [%p] %q%u@%d '
archive_mode = on
archive_command = '$PGBR_WRAPPER --config=$PGBR_CONF --stanza=$STANZA archive-push %p'
EOF
  } > "$dir/20-tuning.conf"
  log "escrito $dir/20-tuning.conf (shared_buffers ${sb} MB)"
}

write_tuning main "$P_PORT" "$SB_P" "$ECS_P"

HBA_FILE="/etc/postgresql/$PGV/main/pg_hba.conf"
HBA_TMP=$(mktemp "${HBA_FILE}.XXXXXX")
awk '
  $0 == "# BEGIN pay-core PGB mTLS" { skip=1; next }
  $0 == "# END pay-core PGB mTLS" { skip=0; next }
  !skip { print }
' "$HBA_FILE" > "$HBA_TMP"
{
  cat <<'EOF'
# BEGIN pay-core PGB mTLS
hostnossl all all 127.0.0.1/32 reject
hostssl all all 127.0.0.1/32 scram-sha-256 clientcert=verify-ca
# END pay-core PGB mTLS
EOF
  cat "$HBA_TMP"
} > "$HBA_FILE"
rm -f "$HBA_TMP"
chown postgres:postgres "$HBA_FILE"
chmod 640 "$HBA_FILE"

if [ "$DO_RESTART" -eq 1 ]; then
  log "reiniciando Postgres (corte breve de conexiones)..."
  systemctl restart "postgresql@${PGV}-main"
  wait_ready "$P_PORT"
else
  warn "--no-restart: reinicia Postgres tú mismo para que apliquen archive_mode y shared_buffers"
  DO_BACKUP=0
fi

# ---------------------------------------------------------------- roles y base
ensure_role() {  # ensure_role <rol> <LOGIN|NOLOGIN>
  local r=$1 mode=$2 exists pw secret_name secret_tmp pw_tmp secret_type
  secret_name="${APP_SECRET_PREFIX%/}/$r"
  exists=$(psqlp "$P_PORT" -c "SELECT 1 FROM pg_roles WHERE rolname='$r'")
  if [ -z "$exists" ]; then
    pw=$(openssl rand -hex 24)
    secret_tmp=$(mktemp /run/pgbackrest/role-secret.XXXXXX)
    pw_tmp=$(mktemp /run/pgbackrest/role-password.XXXXXX)
    printf '%s' "$pw" > "$pw_tmp"
    chmod 0600 "$secret_tmp" "$pw_tmp"
    if ! python3 - "$r" "$pw_tmp" "$APP_DB" "$PG_TLS_SERVER_NAME" "$PGB_PORT" > "$secret_tmp" <<'PY'
import json
import sys
from pathlib import Path

username, password_file, database, host, port = sys.argv[1:]
password = Path(password_file).read_text()
secret = {
    "username": username,
    "password": password,
    "database": database,
    "host": host,
    "port": int(port),
    "sslmode": "verify-full",
}
print(json.dumps(secret, separators=(",", ":")))
PY
    then
      rm -f "$secret_tmp" "$pw_tmp"
      die "cannot prepare login secret for role $r"
    fi
    awscli ssm put-parameter \
      --name "$secret_name" \
      --type SecureString \
      --value "file://$secret_tmp" \
      --tier Standard \
      --overwrite >/dev/null || {
        rm -f "$secret_tmp" "$pw_tmp"
        die "cannot write login SecureString for role $r"
      }
    rm -f "$secret_tmp" "$pw_tmp"
    printf "SET log_statement = 'none';\nSET password_encryption = 'scram-sha-256';\nCREATE ROLE %s %s PASSWORD '%s';\n" "$r" "$mode" "$pw" | psqlp "$P_PORT" -f - >/dev/null
    unset pw
    log "rol $r creado; credencial almacenada como SecureString en Parameter Store"
  else
    secret_type=$(awscli ssm get-parameter --name "$secret_name" \
      --query Parameter.Type --output text) || \
      die "existing role $r has no Parameter Store credential; migrate it before enabling this installer"
    [[ "$secret_type" == SecureString ]] || \
      die "existing role $r credential must be an SSM SecureString"
    log "rol $r ya existe (no se modifica)"
  fi
}

FIRST_USER=${APP_USERS%%,*}
for u in ${APP_USERS//,/ }; do ensure_role "$u" LOGIN; done
ensure_role pgbouncer_admin LOGIN

if [ -z "$(psqlp "$P_PORT" -c "SELECT 1 FROM pg_database WHERE datname='$APP_DB'")" ]; then
  psqlp "$P_PORT" -c "CREATE DATABASE $APP_DB OWNER $FIRST_USER" >/dev/null
  log "base $APP_DB creada (dueño: $FIRST_USER)"
else
  log "base $APP_DB ya existe"
fi

if psqlp "$P_PORT" -d "$APP_DB" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" >/dev/null 2>&1; then
  log "extensión pg_stat_statements activa en $APP_DB"
else
  warn "no se pudo crear pg_stat_statements (¿falta reiniciar Postgres?)"
fi

# ------------------------------------------------------------------- PgBouncer
LISTEN="${PGB_LISTEN:-}"
if [ -z "$LISTEN" ]; then
  LISTEN="127.0.0.1"
  if command -v tailscale >/dev/null 2>&1; then
    TS_IP=$(tailscale ip -4 2>/dev/null | grep -m1 . || true)
    if [ -n "$TS_IP" ]; then LISTEN="127.0.0.1,$TS_IP"; fi
  fi
fi

install -o root -g postgres -m 0640 /dev/null /etc/pgbouncer/runtime-roles.txt
for u in ${APP_USERS//,/ }; do printf '%s\n' "$u" >> /etc/pgbouncer/runtime-roles.txt; done
"$USERLIST_REFRESHER" "$P_PORT"

PREP_LINE=""
if dpkg --compare-versions "$PGB_VER" ge 1.21; then PREP_LINE="max_prepared_statements = 200"; fi

[ -f /etc/pgbouncer/pgbouncer.ini ] && cp -a /etc/pgbouncer/pgbouncer.ini "/etc/pgbouncer/pgbouncer.ini.bak-$(date +%Y%m%d-%H%M%S)"
cat > /etc/pgbouncer/pgbouncer.ini <<EOF
[databases]
${APP_DB} = host=127.0.0.1 port=$P_PORT dbname=$APP_DB

[pgbouncer]
listen_addr = $LISTEN
listen_port = $PGB_PORT
unix_socket_dir = /var/run/postgresql
logfile = /var/log/postgresql/pgbouncer.log
pidfile = /var/run/postgresql/pgbouncer.pid

auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
admin_users = pgbouncer_admin

pool_mode = transaction
max_client_conn = $PGB_MAX_CLIENT_CONN
max_db_client_connections = $PGB_MAX_CLIENT_CONN
default_pool_size = $PGB_DEFAULT_POOL_SIZE
min_pool_size = 0
reserve_pool_size = 0
max_db_connections = $PGB_SERVER_CONNECTION_BUDGET

; tiempo que se mantienen abiertas las conexiones al servidor
server_idle_timeout = 600
server_lifetime = 3600
server_connect_timeout = 15
query_wait_timeout = 120
idle_transaction_timeout = 60

tcp_keepalive = 1
tcp_keepidle = 60
tcp_keepintvl = 10
tcp_keepcnt = 6

client_tls_sslmode = verify-ca
client_tls_ca_file = /etc/postgresql/tls/ca-bundle.pem
client_tls_cert_file = /etc/postgresql/tls/current/pgbouncer-server.pem
client_tls_key_file = /etc/postgresql/tls/current/pgbouncer-server.key
client_tls_protocols = secure

server_tls_sslmode = verify-full
server_tls_ca_file = /etc/postgresql/tls/ca-bundle.pem
server_tls_cert_file = /etc/postgresql/tls/current/pgbouncer-client.pem
server_tls_key_file = /etc/postgresql/tls/current/pgbouncer-client.key
server_tls_protocols = secure

$PREP_LINE
EOF
chown postgres:postgres /etc/pgbouncer/pgbouncer.ini
chmod 640 /etc/pgbouncer/pgbouncer.ini

mkdir -p /etc/systemd/system/pgbouncer.service.d
printf '[Service]\nLimitNOFILE=65536\nRestart=on-failure\nRestartSec=3s\n' > /etc/systemd/system/pgbouncer.service.d/50-pgbouncer-limits.conf
systemctl daemon-reload
systemctl enable pgbouncer >/dev/null 2>&1 || true
systemctl restart pgbouncer
log "PgBouncer escuchando en $LISTEN:$PGB_PORT"

cat > /etc/systemd/system/pgbackrest-secrets-refresh.service <<EOF
[Unit]
Description=Refresh transient pgBackRest credentials from AWS Parameter Store
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$RUNTIME_SECRET_REFRESHER $AWS_REGION $R2_CREDENTIAL_PARAMETER_NAME $BACKUP_CIPHER_PARAMETER_NAME
EOF

mkdir -p "/etc/systemd/system/postgresql@${PGV}-main.service.d"
cat > "/etc/systemd/system/postgresql@${PGV}-main.service.d/50-pay-core-recovery.conf" <<'EOF'
[Unit]
After=pgbackrest-secrets-refresh.service
Wants=pgbackrest-secrets-refresh.service

[Service]
Restart=on-failure
RestartSec=5s
EOF

cat > "$POSTGRES_INFRA_DIR/node-exporter.env" <<EOF
PROMETHEUS_BIND_ADDRESS=$PROMETHEUS_BIND_ADDRESS
EOF
chmod 0640 "$POSTGRES_INFRA_DIR/node-exporter.env"
docker compose --env-file "$POSTGRES_INFRA_DIR/node-exporter.env" \
  -f "$POSTGRES_INFRA_DIR/compose.node-exporter.yml" up -d
systemctl daemon-reload
systemctl enable --now pay-core-postgres-process-exporter.service
systemctl is-active --quiet pay-core-postgres-process-exporter.service ||
  die "PostgreSQL process-exporter service failed"

cat > /etc/cron.d/pay-core-postgres <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=UTC
MAILTO=""
*/5 * * * * root $RUNTIME_SECRET_REFRESHER $AWS_REGION $R2_CREDENTIAL_PARAMETER_NAME $BACKUP_CIPHER_PARAMETER_NAME
* * * * * root $METRICS_COLLECTOR $P_PORT $PGB_PORT $PGDATA $STANZA $POSTGRES_ENVIRONMENT $POSTGRES_HOST_LABEL
0 3 * * 0 postgres $PGBR_WRAPPER --config=$PGBR_CONF --stanza=$STANZA --type=full backup && $BACKUP_MARKER
0 3 * * 1-6 postgres $PGBR_WRAPPER --config=$PGBR_CONF --stanza=$STANZA --type=diff backup && $BACKUP_MARKER
17 4 * * * root SECRET_ROTATION_DAYS=$SECRET_ROTATION_DAYS $SECRET_ROTATOR $AWS_REGION ${APP_SECRET_PREFIX%/} $APP_USERS $APP_DB $P_PORT $PGB_PORT
0 2 * * * root $CERT_RENEWER $STEP_CA_URL $PG_TLS_SERVER_NAME
0 8 1 * * root RESTORE_TEST_OVERHEAD_PERCENT=$RESTORE_TEST_OVERHEAD_PERCENT $RESTORE_VERIFIER $PGV $STANZA $PGDATA
EOF
chown root:root /etc/cron.d/pay-core-postgres
chmod 0644 /etc/cron.d/pay-core-postgres

systemctl daemon-reload
systemctl enable cron >/dev/null 2>&1 || true
systemctl restart cron
log "cron activo: respaldos, rotación de credenciales, renovación mTLS, prueba de restauración y métricas Prometheus"

if [ "$DO_RESTART" -eq 1 ]; then
  runuser -u postgres -- "${PGBR[@]}" stanza-create
  runuser -u postgres -- "${PGBR[@]}" check
  log "pgBackRest: stanza creado y archivado de WAL verificado"
  if [ "$DO_BACKUP" -eq 1 ]; then
    log "ejecutando el primer backup completo (puede tardar)..."
    runuser -u postgres -- "${PGBR[@]}" --type=full backup
    "$BACKUP_MARKER"
  fi
fi

# ---------------------------------------------------------------- verificación
echo
echo "=== Verificación ==="
ss -ltn 2>/dev/null | grep -E ":($P_PORT|${R_PORT:-0}|$PGB_PORT) " || true

APP_TLS_TMP=$(mktemp -d /run/postgres-app-mtls-check.XXXXXX)
chmod 0700 "$APP_TLS_TMP"
trap 'rm -rf -- "$APP_TLS_TMP"' EXIT
umask 077
awscli ssm get-parameter \
  --name "${APP_SECRET_PREFIX%/}/$FIRST_USER" \
  --with-decryption --query Parameter.Value --output text > "$APP_TLS_TMP/app.json"
python3 - "$APP_TLS_TMP/app.json" "$APP_TLS_TMP" <<'PY'
import json
import pathlib
import sys

app_secret_path, output_dir = map(pathlib.Path, sys.argv[1:])
app_secret = json.loads(app_secret_path.read_text())
if app_secret.get("sslmode") != "verify-full" or not app_secret.get("password"):
    raise SystemExit("application secret is missing a password or verify-full TLS setting")
(output_dir / "password").write_text(app_secret["password"])
PY
chmod 0600 "$APP_TLS_TMP"/password
if PGPASSWORD="$(cat "$APP_TLS_TMP/password")" PGSSLMODE=verify-full PGSSLROOTCERT=/etc/postgresql/tls/ca-bundle.pem \
  PGSSLCERT=/etc/postgresql/tls/current/pgbouncer-client.pem PGSSLKEY=/etc/postgresql/tls/current/pgbouncer-client.key \
  PGHOSTADDR=127.0.0.1 psql -h "$PG_TLS_SERVER_NAME" -p "$PGB_PORT" -U "$FIRST_USER" -d "$APP_DB" -Atc 'SELECT 1' >/dev/null 2>&1; then
  log "mTLS + SCRAM por PgBouncer (lectura/escritura) OK"
else
  die "mTLS + SCRAM verification through PgBouncer failed"
fi
rm -rf -- "$APP_TLS_TMP"
trap - EXIT

runuser -u postgres -- pgbackrest --config="$PGBR_CONF" info

cat <<EOF

✅ Listo.

Conexión desde las apps (por PgBouncer, puerto $PGB_PORT):
   host=$PG_TLS_SERVER_NAME  port=$PGB_PORT  dbname=$APP_DB
   acceso:     Parameter Store SecureString: ${APP_SECRET_PREFIX%/}/<rol>
   CA:         step-ca externo (${STEP_CA_URL})
   certificados PostgreSQL/PgBouncer: claves locales; renovación automática diaria contra step-ca
   instalación inicial: genera CSR locales en /etc/postgresql/tls/pending para firma en el host step-ca
IMPORTANTE:
 - La clave de cifrado de pgBackRest se almacena como SecureString en Parameter Store y se carga en memoria/archivos temporales protegidos; no se escribe en pgbackrest.conf.
 - Las lecturas y escrituras usan el mismo clúster PostgreSQL y endpoint PgBouncer.
 - Esta instalación de una sola VM no proporciona alta disponibilidad ante fallo de host. Hace falta una VM standby independiente y un mecanismo probado de failover.
 - Cierra el acceso directo a 5432/5433 desde fuera: que las apps entren solo por $PGB_PORT.
EOF
