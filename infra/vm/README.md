# VM monitoring configuration

This directory contains Prometheus scrape configurations for the deployed
pay-core VMs only: PostgreSQL, Redis, NATS, and `secretos` (step-ca). It does
not configure application metrics.

The central Prometheus configuration loads rendered files matching
`/etc/prometheus/vm-*.yml`. Keep these imported scrape files beside the main
Prometheus config because `scrape_config_files` globs are constrained to that
directory. Copy the PostgreSQL file directly; render each `.tmpl` file with
the private endpoint, TLS server name, CA path, and password-file path approved
for that VM. Never copy secret values, hashes, certificates, or private keys
into this repository.

The required node-exporter jobs collect CPU, memory, load, filesystem, disk,
network, and `node_uname_info` host metrics. The pinned Linux amd64 binary is
node_exporter 1.13.1; verify SHA-256
`5c00c5234f1ee45900b25539a5a0ab82146a098c15c16a4ec3bc855b597a6477` against
the [official Prometheus download page](https://prometheus.io/download/) before
installation. Process-exporter is optional and is not configured for Redis or
`secretos` by the current host-metrics decision; it is a host-process metric,
not an application metric. Redis and `secretos` have node-exporter systemd/web
templates here. Their dedicated TLS identities are restricted by
[ADR-0014](../../docs/adr/ADR-0014-node-exporter-host-tls-identities.md).

Do not treat these files as evidence that exporters are currently active or
reachable. Verify listeners, TLS SAN/CA, password-file permissions, and the
monitoring-host route before enabling each rendered scrape file. Generate each
exporter private key on its VM and never copy it to the CA or repository.
