#!/usr/bin/env bash
set -euo pipefail

die() { printf 'PostgreSQL credential rotation failed: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 6 ]] || die "expected AWS region, Parameter Store prefix, roles, database, PostgreSQL port, and PgBouncer port"

AWS_REGION=$1
PARAMETER_PREFIX=${2%/}
APP_USERS=$3
APP_DB=$4
PG_PORT=$5
PGB_PORT=$6
AWS_PROFILE_NAME=${AWS_PROFILE:-pay-core-postgres}
ROTATION_DAYS=${SECRET_ROTATION_DAYS:-30}
AWS=$(command -v aws) || die "AWS CLI is missing"
USERLIST_REFRESHER=/usr/local/sbin/refresh-pgbouncer-userlist
LOCK_FILE=/run/lock/postgres-login-secret-rotation.lock

[[ "$PARAMETER_PREFIX" =~ ^/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] ||
  die "invalid PostgreSQL credential Parameter Store prefix"
[[ "$ROTATION_DAYS" =~ ^[0-9]+$ ]] && (( ROTATION_DAYS >= 1 && ROTATION_DAYS <= 365 )) ||
  die "rotation interval must be 1..365 days"
exec 9>"$LOCK_FILE"
flock -n 9 || die "another PostgreSQL credential rotation is running"
WORK_DIR=$(mktemp -d /run/postgres-secret-rotation.XXXXXX)
chmod 0700 "$WORK_DIR"
cleanup() { rm -rf -- "$WORK_DIR"; }
trap cleanup EXIT

awscli() {
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    -u AWS_DEFAULT_PROFILE AWS_PROFILE="$AWS_PROFILE_NAME" AWS_REGION="$AWS_REGION" \
    AWS_DEFAULT_REGION="$AWS_REGION" "$AWS" "$@"
}

get_secure_parameter() {
  local parameter_name=$1 output_file=$2 parameter_type
  parameter_type=$(awscli ssm get-parameter --name "$parameter_name" \
    --query Parameter.Type --output text) || return 1
  [[ "$parameter_type" == SecureString ]] || return 1
  awscli ssm get-parameter --name "$parameter_name" --with-decryption \
    --query Parameter.Value --output text > "$output_file"
}

put_secure_parameter() {
  local parameter_name=$1 value_file=$2
  awscli ssm put-parameter --name "$parameter_name" --type SecureString \
    --value "file://$value_file" --overwrite >/dev/null
}

test_password() {
  local role=$1 secret_file=$2
  local password
  password=$(python3 - "$secret_file" <<'PY'
import json
import pathlib
import sys
value = json.loads(pathlib.Path(sys.argv[1]).read_text())
password = value.get("password")
if not isinstance(password, str) or not password:
    raise SystemExit(1)
print(password, end="")
PY
) || return 1
  PGPASSWORD="$password" PGSSLMODE=verify-ca PGSSLROOTCERT=/etc/postgresql/tls/ca-bundle.pem \
    PGSSLCERT=/etc/postgresql/tls/current/pgbouncer-client.pem \
    PGSSLKEY=/etc/postgresql/tls/current/pgbouncer-client.key \
    psql -h 127.0.0.1 -p "$PGB_PORT" -U "$role" -d "$APP_DB" -X -v ON_ERROR_STOP=1 -Atc 'SELECT 1' >/dev/null 2>&1
}

for role in ${APP_USERS//,/ }; do
  [[ "$role" =~ ^[a-z_][a-z0-9_]*$ && "$role" != pgbouncer_admin ]] ||
    die "invalid application login role"
  parameter_name="$PARAMETER_PREFIX/$role"
  pending_name="$parameter_name/pending"
  current_file="$WORK_DIR/$role.current.json"
  pending_file="$WORK_DIR/$role.pending.json"
  pending_error="$WORK_DIR/$role.pending.error"

  get_secure_parameter "$parameter_name" "$current_file" ||
    die "cannot read current SecureString for role $role"
  if pending_type=$(awscli ssm get-parameter --name "$pending_name" \
    --query Parameter.Type --output text 2>"$pending_error"); then
    [[ "$pending_type" == SecureString ]] ||
      die "pending credential for role $role is not an SSM SecureString"
    get_secure_parameter "$pending_name" "$pending_file" ||
      die "cannot read pending SecureString for role $role"
    "$USERLIST_REFRESHER" "$PG_PORT"
    if test_password "$role" "$pending_file"; then
      awscli ssm put-parameter --name "$parameter_name" --type SecureString \
        --value "file://$pending_file" --overwrite >/dev/null ||
        die "cannot promote pending credential for role $role"
      awscli ssm delete-parameter --name "$pending_name" >/dev/null ||
        die "cannot remove promoted pending credential for role $role"
      continue
    fi
    die "pending credential exists but fails authentication for role $role; reconcile it before another rotation"
  elif ! grep -Fq '(ParameterNotFound)' "$pending_error"; then
    die "cannot determine whether a pending credential exists for role $role"
  fi

  last_changed=$(awscli ssm get-parameter --name "$parameter_name" \
    --query Parameter.LastModifiedDate --output text) ||
    die "cannot inspect credential rotation age for role $role"
  changed_epoch=$(date -d "$last_changed" +%s 2>/dev/null || printf '0')
  (( changed_epoch > 0 )) || die "invalid Parameter Store change timestamp for role $role"
  (( $(date +%s) - changed_epoch >= ROTATION_DAYS * 86400 )) || continue

  new_password=$(openssl rand -hex 32)
  printf '%s' "$new_password" > "$WORK_DIR/$role.password"
  python3 - "$current_file" "$WORK_DIR/$role.password" "$pending_file" <<'PY'
import json
import pathlib
import sys
value = json.loads(pathlib.Path(sys.argv[1]).read_text())
value["password"] = pathlib.Path(sys.argv[2]).read_text()
pathlib.Path(sys.argv[3]).write_text(json.dumps(value, separators=(",", ":")))
PY
  chmod 0600 "$WORK_DIR/$role.password" "$pending_file"
  put_secure_parameter "$pending_name" "$pending_file" ||
    die "cannot stage next credential for role $role"

  printf "ALTER ROLE \"%s\" PASSWORD '%s';\n" "$role" "$new_password" | \
    runuser -u postgres -- psql -p "$PG_PORT" -X -v ON_ERROR_STOP=1 -f - >/dev/null ||
    die "cannot change PostgreSQL password for role $role"
  unset new_password
  "$USERLIST_REFRESHER" "$PG_PORT" || die "cannot refresh PgBouncer SCRAM userlist"
  test_password "$role" "$pending_file" ||
    die "new credential failed PgBouncer verification for role $role"

  put_secure_parameter "$parameter_name" "$pending_file" ||
    die "cannot promote new credential for role $role"
  awscli ssm delete-parameter --name "$pending_name" >/dev/null ||
    die "cannot remove promoted pending credential for role $role"
done
