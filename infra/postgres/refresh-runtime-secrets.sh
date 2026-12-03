#!/usr/bin/env bash
set -euo pipefail

die() { printf 'runtime secret refresh failed: %s\n' "$1" >&2; exit 1; }

[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 3 ]] || die "expected AWS region, R2 credential parameter name, and backup cipher parameter name"

AWS_REGION=$1
R2_CREDENTIAL_PARAMETER_NAME=$2
BACKUP_CIPHER_PARAMETER_NAME=$3
AWS_PROFILE_NAME=${AWS_PROFILE:-pay-core-postgres}
CACHE_DIR=/run/pgbackrest
AWS_BIN=$(command -v aws) || die "AWS CLI is missing"
PYTHON_BIN=$(command -v python3) || die "Python 3 is missing"

install -d -o root -g postgres -m 0750 "$CACHE_DIR"

fetch_secure_parameter() {
  local parameter_name=$1 output_file=$2 parameter_type
  parameter_type=$(env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    -u AWS_DEFAULT_PROFILE AWS_PROFILE="$AWS_PROFILE_NAME" \
    "$AWS_BIN" ssm get-parameter \
      --region "$AWS_REGION" \
      --name "$parameter_name" \
      --query Parameter.Type \
      --output text) || return 1
  [[ "$parameter_type" == SecureString ]] || return 1
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    -u AWS_DEFAULT_PROFILE AWS_PROFILE="$AWS_PROFILE_NAME" \
    "$AWS_BIN" ssm get-parameter \
      --region "$AWS_REGION" \
      --name "$parameter_name" \
      --with-decryption \
      --query Parameter.Value \
      --output text > "$output_file"
}

R2_TMP=$(mktemp "$CACHE_DIR/.r2-parent.XXXXXX")
CIPHER_TMP=$(mktemp "$CACHE_DIR/.cipher-pass.XXXXXX")
cleanup() { rm -f "$R2_TMP" "$CIPHER_TMP"; }
trap cleanup EXIT
chmod 0600 "$R2_TMP" "$CIPHER_TMP"

fetch_secure_parameter "$R2_CREDENTIAL_PARAMETER_NAME" "$R2_TMP" ||
  die "cannot read R2 SecureString from Parameter Store"
"$PYTHON_BIN" - "$R2_TMP" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
try:
    value = json.loads(path.read_text())
    if not isinstance(value.get("parentAccessKeyId"), str) or not value["parentAccessKeyId"]:
        raise ValueError
    if not isinstance(value.get("parentSecretAccessKey"), str) or not value["parentSecretAccessKey"]:
        raise ValueError
except (OSError, json.JSONDecodeError, ValueError, AttributeError):
    raise SystemExit("R2 secret must be JSON with parentAccessKeyId and parentSecretAccessKey")
PY

fetch_secure_parameter "$BACKUP_CIPHER_PARAMETER_NAME" "$CIPHER_TMP" ||
  die "cannot read backup cipher SecureString from Parameter Store"
tr -d '\r\n' < "$CIPHER_TMP" > "$CIPHER_TMP.clean"
mv "$CIPHER_TMP.clean" "$CIPHER_TMP"
[[ $(wc -c < "$CIPHER_TMP") -ge 32 ]] || die "backup cipher secret is missing or too short"

chown root:postgres "$R2_TMP" "$CIPHER_TMP"
chmod 0640 "$R2_TMP" "$CIPHER_TMP"
mv -f "$R2_TMP" "$CACHE_DIR/r2-parent.json"
mv -f "$CIPHER_TMP" "$CACHE_DIR/cipher-pass"
chown root:postgres "$CACHE_DIR/r2-parent.json" "$CACHE_DIR/cipher-pass"
chmod 0640 "$CACHE_DIR/r2-parent.json" "$CACHE_DIR/cipher-pass"
trap - EXIT
