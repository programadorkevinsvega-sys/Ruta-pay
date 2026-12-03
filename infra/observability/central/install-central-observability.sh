#!/usr/bin/env bash
# install-central-observability.sh
#
# Installs and configures the central observability stack on the monitoring VM
# (nginx-rag, Tailscale 100.71.13.34). Requires root. Idempotent — can be re-run
# to upgrade binaries or update configuration.
#
# Services installed as native systemd binaries (not Docker):
#   loki              — log aggregation, loopback :3100 / gRPC :9096
#   tempo             — distributed tracing, loopback :3200 / gRPC :9097
#   otelcol-contrib   — OTel Collector, loopback + Tailscale :4317/:4318
#
# Prometheus and Grafana are assumed to be already running on this VM.
# This script adds:
#   - remote-write-receiver flag to Prometheus (for Tempo metrics_generator)
#   - Grafana datasources: Loki + Tempo
#   - Prometheus scrape configs for the observability stack itself
#
# VERSIONS
LOKI_VERSION="${LOKI_VERSION:-3.7.11}"
TEMPO_VERSION="${TEMPO_VERSION:-3.1.1}"
OTELCOL_VERSION="${OTELCOL_VERSION:-0.166.0}"

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root on the central monitoring VM." >&2
  exit 1
fi

for cmd in curl sha256sum tar unzip python3 systemctl install; do
  command -v "${cmd}" >/dev/null 2>&1 || {
    echo "Missing required command: ${cmd}" >&2
    exit 1
  }
done

ensure_user() {
  local user="$1"
  if ! id -u "${user}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "${user}"
    echo "Created system user: ${user}"
  fi
}

workdir="$(mktemp -d)"
cleanup() { rm -rf "${workdir}"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Binary installation functions
# ---------------------------------------------------------------------------

install_loki() {
  local archive="loki-linux-amd64.zip"
  local base_url="https://github.com/grafana/loki/releases/download/v${LOKI_VERSION}"
  echo "Downloading Loki ${LOKI_VERSION}..."
  curl -fsSL "${base_url}/${archive}" -o "${workdir}/${archive}"
  curl -fsSL "${base_url}/SHA256SUMS" -o "${workdir}/loki.SHA256SUMS"
  (
    cd "${workdir}"
    grep " ${archive}$" loki.SHA256SUMS | sha256sum -c -
    python3 - <<'PY'
import zipfile
with zipfile.ZipFile("loki-linux-amd64.zip") as zf:
    zf.extract("loki-linux-amd64", ".")
PY
  )
  install -m 0755 -o root -g root "${workdir}/loki-linux-amd64" /usr/local/bin/loki
  echo "Loki ${LOKI_VERSION} installed."
}

install_tempo() {
  local archive="tempo_${TEMPO_VERSION}_linux_amd64.tar.gz"
  local base_url="https://github.com/grafana/tempo/releases/download/v${TEMPO_VERSION}"
  echo "Downloading Tempo ${TEMPO_VERSION}..."
  curl -fsSL "${base_url}/${archive}" -o "${workdir}/${archive}"
  curl -fsSL "${base_url}/SHA256SUMS" -o "${workdir}/tempo.SHA256SUMS"
  (
    cd "${workdir}"
    grep " ${archive}$" tempo.SHA256SUMS | sha256sum -c -
    tar -xzf "${archive}" tempo
  )
  install -m 0755 -o root -g root "${workdir}/tempo" /usr/local/bin/tempo
  echo "Tempo ${TEMPO_VERSION} installed."
}

install_otelcol() {
  local archive="otelcol-contrib_${OTELCOL_VERSION}_linux_amd64.tar.gz"
  local base_url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_VERSION}"
  echo "Downloading OTel Collector Contrib ${OTELCOL_VERSION}..."
  curl -fsSL "${base_url}/${archive}" -o "${workdir}/${archive}"
  curl -fsSL "${base_url}/${archive}.sha256" -o "${workdir}/${archive}.sha256"
  (
    cd "${workdir}"
    # sha256 file from GitHub releases is a bare hash, not a checksum file
    local expected_sha
    expected_sha="$(awk '{print $1}' "${archive}.sha256")"
    printf '%s  %s\n' "${expected_sha}" "${archive}" | sha256sum -c -
    tar -xzf "${archive}" otelcol-contrib
  )
  install -m 0755 -o root -g root "${workdir}/otelcol-contrib" /usr/local/bin/otelcol-contrib
  echo "OTel Collector Contrib ${OTELCOL_VERSION} installed."
}

# ---------------------------------------------------------------------------
# System users
# ---------------------------------------------------------------------------

ensure_user loki
ensure_user tempo
ensure_user otelcol

# ---------------------------------------------------------------------------
# Install binaries (skip if already at target version)
# ---------------------------------------------------------------------------

current_loki=$(/usr/local/bin/loki --version 2>&1 | grep -oP '\d+\.\d+\.\d+' | head -1 || true)
if [[ "${current_loki}" != "${LOKI_VERSION}" ]]; then
  install_loki
else
  echo "Loki ${LOKI_VERSION} already installed, skipping binary download."
fi

current_tempo=$(/usr/local/bin/tempo --version 2>&1 | grep -oP '\d+\.\d+\.\d+' | head -1 || true)
if [[ "${current_tempo}" != "${TEMPO_VERSION}" ]]; then
  install_tempo
else
  echo "Tempo ${TEMPO_VERSION} already installed, skipping binary download."
fi

current_otelcol=$(/usr/local/bin/otelcol-contrib --version 2>&1 | grep -oP '\d+\.\d+\.\d+' | head -1 || true)
if [[ "${current_otelcol}" != "${OTELCOL_VERSION}" ]]; then
  install_otelcol
else
  echo "OTel Collector ${OTELCOL_VERSION} already installed, skipping binary download."
fi

# ---------------------------------------------------------------------------
# Directories and config — Loki
# ---------------------------------------------------------------------------

install -d -m 0750 -o root -g loki /etc/loki
install -d -m 0750 -o loki -g loki \
  /var/lib/loki \
  /var/lib/loki/chunks \
  /var/lib/loki/rules \
  /var/lib/loki/rules-temp \
  /var/lib/loki/compactor \
  /var/lib/loki/wal
install -m 0640 -o root -g loki "${script_dir}/loki/config.yaml" /etc/loki/config.yaml

# Validate Loki config
/usr/local/bin/loki -config.file=/etc/loki/config.yaml -verify-config
echo "Loki config OK"

# ---------------------------------------------------------------------------
# Directories and config — Tempo
# ---------------------------------------------------------------------------

install -d -m 0750 -o root -g tempo /etc/tempo
install -d -m 0750 -o tempo -g tempo \
  /var/lib/tempo \
  /var/lib/tempo/wal \
  /var/lib/tempo/blocks \
  /var/lib/tempo/generator/wal \
  /var/lib/tempo/live-store/traces \
  /var/lib/tempo/live-store/shutdown-marker \
  /var/lib/tempo/block-builder/wal \
  /var/lib/tempo/scheduler
install -m 0640 -o root -g tempo "${script_dir}/tempo/config.yaml" /etc/tempo/config.yaml

# Validate Tempo config (exits 0 on success even if warnings)
/usr/local/bin/tempo -config.file=/etc/tempo/config.yaml -config.verify=true -target=all
echo "Tempo config OK"

# ---------------------------------------------------------------------------
# Config — OTel Collector
# ---------------------------------------------------------------------------

install -d -m 0750 -o root -g otelcol /etc/otelcol-contrib
install -m 0640 -o root -g otelcol "${script_dir}/otel-collector/config.yaml" /etc/otelcol-contrib/config.yaml

# Validate OTel config
/usr/local/bin/otelcol-contrib validate --config=/etc/otelcol-contrib/config.yaml
echo "OTel Collector config OK"

# ---------------------------------------------------------------------------
# Prometheus scrape configs
# ---------------------------------------------------------------------------

install -m 0640 -o root -g prometheus \
  "${script_dir}/prometheus/prometheus.yml" /etc/prometheus/prometheus.yml
install -m 0640 -o root -g prometheus \
  "${script_dir}/prometheus/observability-central.yml" /etc/prometheus/observability-central.yml

/usr/local/bin/promtool check config /etc/prometheus/prometheus.yml
echo "Prometheus config OK"

# Enable remote-write-receiver in Prometheus (required for Tempo metrics_generator)
if ! grep -q 'enable-remote-write-receiver' /etc/systemd/system/prometheus.service; then
  sed -i 's|--web.listen-address=127.0.0.1:9090|--web.listen-address=127.0.0.1:9090 --web.enable-remote-write-receiver|' \
    /etc/systemd/system/prometheus.service
  echo "Added --web.enable-remote-write-receiver to prometheus.service"
  systemctl daemon-reload
  systemctl restart prometheus.service
  sleep 3
  systemctl is-active prometheus.service
fi

# Reload Prometheus configuration (SIGHUP — systemctl reload not supported)
kill -HUP "$(systemctl show -p MainPID prometheus.service | cut -d= -f2)"
echo "Prometheus config reloaded via SIGHUP"

# ---------------------------------------------------------------------------
# Grafana datasource provisioning
# ---------------------------------------------------------------------------

install -m 0640 -o root -g grafana \
  "${script_dir}/grafana/provisioning/datasources/prometheus.yml" \
  /etc/grafana/provisioning/datasources/prometheus.yml
install -m 0640 -o root -g grafana \
  "${script_dir}/grafana/provisioning/datasources/loki-tempo.yml" \
  /etc/grafana/provisioning/datasources/loki-tempo.yml
install -m 0640 -o root -g grafana \
  "${script_dir}/grafana/provisioning/dashboards/ensambria.yml" \
  /etc/grafana/provisioning/dashboards/ensambria.yml

# ---------------------------------------------------------------------------
# Systemd unit files
# ---------------------------------------------------------------------------

install -m 0644 -o root -g root "${script_dir}/systemd/loki.service" \
  /etc/systemd/system/loki.service
install -m 0644 -o root -g root "${script_dir}/systemd/tempo.service" \
  /etc/systemd/system/tempo.service
install -m 0644 -o root -g root "${script_dir}/systemd/otelcol-contrib.service" \
  /etc/systemd/system/otelcol-contrib.service

systemctl daemon-reload
systemctl enable loki.service tempo.service otelcol-contrib.service

# ---------------------------------------------------------------------------
# Start / restart services in dependency order
# ---------------------------------------------------------------------------

echo "Stopping observability services..."
systemctl stop otelcol-contrib.service loki.service tempo.service 2>/dev/null || true
sleep 2

echo "Starting Loki..."
systemctl start loki.service
sleep 3

echo "Starting Tempo..."
systemctl start tempo.service
sleep 5

echo "Starting OTel Collector..."
systemctl start otelcol-contrib.service
sleep 5

echo "Restarting Grafana to reload provisioned datasources..."
systemctl restart grafana-server.service
sleep 3

# ---------------------------------------------------------------------------
# Health check
# ---------------------------------------------------------------------------

echo ""
echo "=== Service health ==="
failed=0
for svc in loki tempo otelcol-contrib prometheus grafana-server; do
  state="$(systemctl is-active "${svc}.service" 2>&1)"
  printf "  %-22s %s\n" "${svc}" "${state}"
  if [[ "${state}" != "active" ]]; then
    systemctl status "${svc}.service" --no-pager -n 20 >&2
    failed=1
  fi
done

if [[ "${failed}" -eq 1 ]]; then
  echo "ERROR: one or more services are not running." >&2
  exit 1
fi

echo ""
echo "=== Prometheus targets ==="
sleep 5  # wait for scrape cycle
curl -s http://127.0.0.1:9090/api/v1/targets \
  | python3 -c "
import sys, json
d = json.load(sys.stdin)
obs = [t for t in d['data']['activeTargets']
       if t['labels'].get('job','') in ('loki','tempo','otel-collector','otel-exported','prometheus')]
for t in sorted(obs, key=lambda x: x['labels']['job']):
    print('  {:20s} {}'.format(t['labels']['job'], t['health']))
"

echo ""
echo "Central observability stack installed successfully."
echo "  Loki      : http://127.0.0.1:3100   (gRPC :9096)"
echo "  Tempo     : http://127.0.0.1:3200   (gRPC :9097, ingest :4327/:4328)"
echo "  OTelCol   : loopback :4317/:4318 + Tailscale 100.71.13.34:4317/:4318"
echo "  Prometheus: http://127.0.0.1:9090   (remote-write enabled)"
echo "  Grafana   : http://100.71.13.34:3000"
