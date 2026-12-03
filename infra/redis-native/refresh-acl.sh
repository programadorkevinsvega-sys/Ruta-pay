#!/usr/bin/env bash
set -euo pipefail
umask 077
SECRET_ID=${REDIS_ACL_SECRET_ID:-pay-core/staging/redis/acl}
REDIS_DNS_NAME=${REDIS_DNS_NAME:-redis.tail4eafc5.ts.net}
[[ "$REDIS_DNS_NAME" =~ ^[A-Za-z0-9.-]+$ ]] || { echo 'invalid Redis DNS name' >&2; exit 1; }
SECRET_FILE=$(mktemp /tmp/redis-acl.XXXXXX)
ACL_NEXT=/etc/redis/users.acl.next
ACL_BACKUP=$(mktemp /etc/redis/users.acl.previous.XXXXXX)
EXPORTER_PASSWORD_NEXT=/etc/pay-core/redis/exporter.password.next
EXPORTER_PASSWORD_BACKUP=$(mktemp /etc/pay-core/redis/exporter.password.previous.XXXXXX)
trap 'rm -f "$SECRET_FILE" "$ACL_NEXT" "$ACL_BACKUP" "$EXPORTER_PASSWORD_NEXT" "$EXPORTER_PASSWORD_BACKUP"' EXIT
AWS_PROFILE=pay-core-staging aws secretsmanager get-secret-value --secret-id "$SECRET_ID" --query SecretString --output text >"$SECRET_FILE"
python3 - "$SECRET_FILE" "$ACL_NEXT" "$EXPORTER_PASSWORD_NEXT" "$REDIS_DNS_NAME" <<'PY'
import json, re, sys
secret=json.load(open(sys.argv[1], encoding='utf-8'))
user=secret.get('username','pay-core-cache')
password=secret.get('password','')
exporter_password=secret.get('exporter_password','')
dns=sys.argv[4]
if not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', user) or not re.fullmatch(r'[A-Fa-f0-9]{64}', password):
    raise SystemExit('invalid Redis ACL secret format')
if not re.fullmatch(r'[A-Fa-f0-9]{64}', exporter_password):
    raise SystemExit('invalid Redis exporter password format')
with open(sys.argv[2], 'w', encoding='ascii') as f:
    f.write('user default off\n')
    f.write(f'user {user} on >{password} ~* +ping +get +set +del +unlink +pttl +pexpire +eval\n')
    f.write('user pay-core-redis-exporter on >' + exporter_password + ' ~* +ping +info +config|get +client|list +slowlog|get +latency|latest +command|info +dbsize +cluster|nodes\n')
with open(sys.argv[3], 'w', encoding='ascii') as f:
    json.dump({f'rediss://{dns}:6379': exporter_password}, f, separators=(',', ':'))
PY
if [[ -f /etc/redis/users.acl && -f /etc/pay-core/redis/exporter.password ]] &&
   cmp -s "$ACL_NEXT" /etc/redis/users.acl &&
   cmp -s "$EXPORTER_PASSWORD_NEXT" /etc/pay-core/redis/exporter.password; then
  exit 0
fi
if [[ -f /etc/redis/users.acl ]]; then cp -p /etc/redis/users.acl "$ACL_BACKUP"; fi
if [[ -f /etc/pay-core/redis/exporter.password ]]; then cp -p /etc/pay-core/redis/exporter.password "$EXPORTER_PASSWORD_BACKUP"; fi
chown root:redis "$ACL_NEXT"
chmod 0640 "$ACL_NEXT"
mv -f "$ACL_NEXT" /etc/redis/users.acl
chown root:redis-exporter "$EXPORTER_PASSWORD_NEXT"
chmod 0640 "$EXPORTER_PASSWORD_NEXT"
mv -f "$EXPORTER_PASSWORD_NEXT" /etc/pay-core/redis/exporter.password
if systemctl is-active --quiet redis-native.service; then
  systemctl restart redis-native.service
  if ! systemctl is-active --quiet redis-native.service; then
    printf 'Redis failed after ACL refresh; restoring previous ACL\n' >&2
    if [[ -s "$ACL_BACKUP" ]]; then install -o root -g redis -m 0640 "$ACL_BACKUP" /etc/redis/users.acl; fi
    if [[ -s "$EXPORTER_PASSWORD_BACKUP" ]]; then install -o root -g redis-exporter -m 0640 "$EXPORTER_PASSWORD_BACKUP" /etc/pay-core/redis/exporter.password; fi
    systemctl restart redis-native.service || true
    exit 1
  fi
fi
if systemctl is-active --quiet pay-core-redis-exporter.service; then
  systemctl restart pay-core-redis-exporter.service
fi
