#!/usr/bin/env bash
set -euo pipefail

die() { printf 'PostgreSQL mTLS certificate operation failed: %s\n' "$1" >&2; exit 1; }
log() { printf '%s\n' "$1"; }

[[ $(id -u) -eq 0 ]] || die "must run as root"
[[ $# -eq 2 ]] || die "expected step-ca URL and PgBouncer DNS name"

STEP_CA_URL=$1
PGB_DNS=$2
TLS_ROOT=/etc/postgresql/tls
GEN_ROOT="$TLS_ROOT/generations"
PENDING_DIR="$TLS_ROOT/pending"
RENEW_BEFORE_DAYS=${RENEW_BEFORE_DAYS:-10}
STEP_CA_IMAGE=${STEP_CA_IMAGE:-smallstep/step-ca:0.30.2}
DOCKER=$(command -v docker) || die "Docker is missing"
OPENSSL=$(command -v openssl) || die "OpenSSL is missing"

[[ "$STEP_CA_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "step-ca URL is invalid"
[[ "$PGB_DNS" =~ ^[A-Za-z0-9.-]+$ ]] || die "PgBouncer DNS name is invalid"
[[ "$RENEW_BEFORE_DAYS" =~ ^[0-9]+$ ]] && (( RENEW_BEFORE_DAYS >= 1 && RENEW_BEFORE_DAYS <= 29 )) || die "renewal window must be 1..29 days"
[[ -s "$TLS_ROOT/ca-bundle.pem" && -s "$TLS_ROOT/root-ca.pem" ]] || die "step-ca trust certificates are missing under $TLS_ROOT"

install -d -o root -g postgres -m 0750 "$TLS_ROOT" "$GEN_ROOT" "$PENDING_DIR"
chmod 0700 "$PENDING_DIR"

PGB_CERT="$TLS_ROOT/current/pgbouncer-server.pem"
PG_CERT="$TLS_ROOT/current/postgres-server.pem"
PGB_CLIENT_CERT="$TLS_ROOT/current/pgbouncer-client.pem"
CERTIFICATES=(pgbouncer-server postgres-server pgbouncer-client)

make_pending_request() {
  local name=$1 cn=$2 san_type=$3 san_value=$4
  local key="$PENDING_DIR/$name.key" csr="$PENDING_DIR/$name.csr"
  [[ -s "$key" && -s "$csr" ]] && return 0
  rm -f "$key" "$csr"
  "$OPENSSL" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$key" >/dev/null 2>&1 || die "cannot generate local private key for $name"
  cat > "$PENDING_DIR/$name.cnf" <<EOF
[req]
distinguished_name = dn
req_extensions = req_ext
prompt = no
[dn]
CN = $cn
[req_ext]
subjectAltName = $san_type:$san_value
EOF
  "$OPENSSL" req -new -key "$key" -config "$PENDING_DIR/$name.cnf" -out "$csr" >/dev/null 2>&1 || die "cannot create certificate request for $name"
  chown root:postgres "$key" "$csr" "$PENDING_DIR/$name.cnf"
  chmod 0640 "$key" "$csr" "$PENDING_DIR/$name.cnf"
}

NEEDS_INITIAL=0
for name in "${CERTIFICATES[@]}"; do
  if [[ ! -s "$TLS_ROOT/current/$name.pem" || ! -s "$TLS_ROOT/current/$name.key" ]]; then NEEDS_INITIAL=1; fi
done

if (( NEEDS_INITIAL == 1 )); then
  make_pending_request pgbouncer-server "$PGB_DNS" DNS "$PGB_DNS"
  make_pending_request postgres-server localhost IP 127.0.0.1
  make_pending_request pgbouncer-client pgbouncer DNS pgbouncer
  INITIAL_READY=1
  for name in "${CERTIFICATES[@]}"; do [[ -s "$PENDING_DIR/$name.pem" ]] || INITIAL_READY=0; done
  if (( INITIAL_READY == 0 )); then
    cat >&2 <<EOF
Initial certificate requests are ready in $PENDING_DIR/*.csr.
Copy each CSR to the step-ca host, sign it with its local issuer credentials using:
  sudo sign-step-ca-csr <pgbouncer-server|postgres-server|pgbouncer-client> <csr> <certificate-output>
Copy each returned full-chain PEM to $PENDING_DIR/<identity>.pem, then rerun this installer.
Private keys stay on this PostgreSQL host and must not be copied to the CA host.
EOF
    exit 78
  fi
fi

renew_needed() {
  local cert=$1
  [[ -s "$cert" ]] && ! "$OPENSSL" x509 -in "$cert" -checkend "$((RENEW_BEFORE_DAYS * 86400))" -noout >/dev/null 2>&1
}

if (( NEEDS_INITIAL == 0 )); then
  RENEW=0
  for name in "${CERTIFICATES[@]}"; do
    if renew_needed "$TLS_ROOT/current/$name.pem"; then RENEW=1; break; fi
  done
  (( RENEW == 1 )) || exit 0
fi

umask 077
GEN_DIR="$GEN_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-$$"
WORK_DIR=$(mktemp -d /run/postgres-mtls-renewal.XXXXXX)
mkdir -m 0750 "$GEN_DIR"
chown root:postgres "$GEN_DIR"
cleanup() { rm -rf -- "$WORK_DIR"; }
trap cleanup EXIT

for name in "${CERTIFICATES[@]}"; do
  if (( NEEDS_INITIAL == 1 )); then
    cp "$PENDING_DIR/$name.pem" "$WORK_DIR/$name.pem"
    cp "$PENDING_DIR/$name.key" "$WORK_DIR/$name.key"
  else
    cp "$TLS_ROOT/current/$name.pem" "$WORK_DIR/$name.pem"
    cp "$TLS_ROOT/current/$name.key" "$WORK_DIR/$name.key"
    if renew_needed "$WORK_DIR/$name.pem"; then
      "$DOCKER" run --rm --read-only --tmpfs /tmp:rw,noexec,nosuid,size=32m \
        --network host --user "$(id -u):$(id -g)" \
        -e STEPPATH=/tmp/step \
        -v "$WORK_DIR:/work" -v "$TLS_ROOT/root-ca.pem:/root-ca.pem:ro" \
        --entrypoint step "$STEP_CA_IMAGE" ca renew "/work/$name.pem" "/work/$name.key" \
        --ca-url "$STEP_CA_URL" --root /root-ca.pem >/dev/null || die "step-ca renewal failed for $name"
    fi
  fi

  purpose=sslserver
  case "$name" in pgbouncer-client) purpose=sslclient ;; esac
  "$OPENSSL" verify -purpose "$purpose" -CAfile "$TLS_ROOT/ca-bundle.pem" "$WORK_DIR/$name.pem" >/dev/null || die "$name certificate chain or purpose is invalid"
  cert_public=$("$OPENSSL" x509 -in "$WORK_DIR/$name.pem" -pubkey -noout | "$OPENSSL" pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  key_public=$("$OPENSSL" pkey -in "$WORK_DIR/$name.key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  [[ -n "$cert_public" && "$cert_public" == "$key_public" ]] || die "$name certificate does not match its local private key"
  case "$name" in
    pgbouncer-server) "$OPENSSL" x509 -in "$WORK_DIR/$name.pem" -noout -checkhost "$PGB_DNS" >/dev/null 2>&1 || die "PgBouncer certificate SAN does not match $PGB_DNS" ;;
    postgres-server) "$OPENSSL" x509 -in "$WORK_DIR/$name.pem" -noout -checkip 127.0.0.1 >/dev/null 2>&1 || die "PostgreSQL certificate SAN does not match 127.0.0.1" ;;
    pgbouncer-client) "$OPENSSL" x509 -in "$WORK_DIR/$name.pem" -noout -checkhost pgbouncer >/dev/null 2>&1 || die "PgBouncer client certificate SAN is invalid" ;;
  esac
  "$OPENSSL" x509 -in "$WORK_DIR/$name.pem" -checkend "$((RENEW_BEFORE_DAYS * 86400))" -noout >/dev/null || die "$name certificate expires within the renewal window"
  install -o root -g postgres -m 0640 "$WORK_DIR/$name.key" "$GEN_DIR/$name.key"
  install -o root -g postgres -m 0644 "$WORK_DIR/$name.pem" "$GEN_DIR/$name.pem"
done
install -o root -g postgres -m 0644 "$TLS_ROOT/ca-bundle.pem" "$GEN_DIR/ca-bundle.pem"

OLD_TARGET=$(readlink -f "$TLS_ROOT/current" 2>/dev/null || true)
ln -s "$GEN_DIR" "$TLS_ROOT/current.next"
mv -Tf "$TLS_ROOT/current.next" "$TLS_ROOT/current"

restore_previous() {
  [[ -n "$OLD_TARGET" ]] || die "service rejected its first issued certificate set"
  ln -s "$OLD_TARGET" "$TLS_ROOT/current.rollback"
  mv -Tf "$TLS_ROOT/current.rollback" "$TLS_ROOT/current"
  pg_ctlcluster "$PG_VERSION" main reload >/dev/null 2>&1 || true
  systemctl kill --signal=HUP --kill-who=main pgbouncer.service >/dev/null 2>&1 || true
}

PG_VERSION=$(pg_lsclusters -h | awk '$2 == "main" { print $1; exit }')
if [[ -n "$PG_VERSION" ]] && pg_ctlcluster "$PG_VERSION" main status >/dev/null 2>&1; then
  pg_ctlcluster "$PG_VERSION" main reload || { restore_previous; die "PostgreSQL rejected renewed certificates; previous generation restored"; }
fi
if systemctl is-active --quiet pgbouncer.service; then
  systemctl kill --signal=HUP --kill-who=main pgbouncer.service || { restore_previous; die "PgBouncer rejected renewed certificates; previous generation restored"; }
fi

if (( NEEDS_INITIAL == 1 )); then rm -f "$PENDING_DIR"/*.pem "$PENDING_DIR"/*.csr "$PENDING_DIR"/*.cnf "$PENDING_DIR"/*.key; fi
log "step-ca certificates installed atomically; private keys remained on the PostgreSQL host"
