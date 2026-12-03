# PostgreSQL infrastructure observability

This directory owns PostgreSQL-host monitoring configuration. It does not own
application HTTP instrumentation, Prometheus/Grafana deployment, or the
PostgreSQL product domains.

## Scope and ownership

| Signal | Owner here | Collection / integration |
|---|---|---|
| Host CPU, memory, load, filesystem, disk I/O, network, and identity | PostgreSQL VM | `node_exporter`; scrape labels identify the application, service, environment, and host |
| PostgreSQL health and aggregate database statistics | PostgreSQL VM | Existing privileged local collector publishes a node-exporter textfile; no credentials are added to exporter configuration |
| Process CPU and resident memory | PostgreSQL VM | `process-exporter` with a bounded process allowlist |
| HTTP requests, latency, errors, and application process metrics | Each application owner | This dashboard queries real Prometheus series; it does not fabricate targets or instrument other components |
| Prometheus and Grafana operation | Their respective infrastructure owners | Import the scrape/rule configuration and dashboard into the existing monitoring stack |

Process group labels and exporter scrape labels are intentionally low
cardinality. Do not add process IDs, command-line arguments, SQL text, tenant
IDs, database names, or request identifiers as metric labels. `app` and
`service` are required on application HTTP metrics; their owners must provide
them. The application histogram should include the required `le` boundaries
`0.1`, `0.5`, and `1` seconds.

## Integration matrix

| Boundary / component | Decision for this infrastructure unit |
|---|---|
| PostgreSQL | Read local aggregate health/statistics as the existing `postgres` OS account. No product table ownership, migrations, runtime roles, or cross-domain queries are changed. |
| HTTP / BFF / gRPC | Not applicable: this directory adds infrastructure telemetry configuration, not an application endpoint or product request flow. |
| Redis | Not applicable: no cache state is read or written. |
| NATS Core / JetStream / Outbox | Not applicable: scraping is pull-based metrics collection; no business event or durable message is produced. |
| Realtime / WebSocket | Not applicable: monitoring does not mutate user-visible product state. |
| AWS / TLS / backup | Roles Anywhere and step-ca provide workload identity; PostgreSQL configuration and credentials use Parameter Store (`SecureString` for secrets). Only the three R2 values are entered manually. Monitoring does not reuse AWS workload identity or application database credentials. |
| Prometheus | The scrape template is an integration artifact for the Prometheus owner. Render its placeholders and verify that the configured targets are reachable on the intended private interface before deployment. |
| Grafana | Import the dashboard JSON into the existing Grafana instance and select its Prometheus/Loki data sources. This directory does not install or configure Grafana. |

## Metrics and dashboard

The host exporter must expose the node metrics consumed by the dashboard:

- CPU: `node_cpu_seconds_total`
- Memory: `node_memory_MemTotal_bytes`, `node_memory_MemAvailable_bytes`,
  `node_memory_Cached_bytes`, `node_memory_Buffers_bytes`
- Load: `node_load1`, `node_load5`, `node_load15`
- Filesystems: `node_filesystem_size_bytes`, `node_filesystem_avail_bytes`
- Disk I/O: `node_disk_read_bytes_total`, `node_disk_written_bytes_total`
- Network: `node_network_receive_bytes_total`,
  `node_network_transmit_bytes_total`
- Host identity: `node_uname_info`

The process exporter provides `namedprocess_namegroup_cpu_seconds_total` and
`namedprocess_namegroup_memory_bytes`. The dashboard also queries
`http_requests_total`, `http_request_duration_seconds_bucket`,
`process_cpu_seconds_total`, and `process_resident_memory_bytes` when real
application targets publish those metrics with their required `app` and
`service` labels.

PostgreSQL textfile metrics cover readiness, connections and configured
capacity, active sessions, transactions, deadlocks, buffer reads/hits,
temporary bytes, locks, oldest transaction age, data filesystem capacity,
PgBouncer service state, backup/restore verification timestamps, and earliest
database TLS certificate expiry. A statistics-query failure publishes a
failed collection gauge, omits unavailable database statistics, and exits
unsuccessfully; it is not represented as a successful zero-valued statistic.

The scrape endpoints are plain HTTP and must bind to the intended private
monitoring interface only. Confirm that the Prometheus route and host firewall
restrict access to the authorized monitoring path before deployment.

## Network listeners and TLS

The current installer uses the single
`postgres/monitoring/prometheus-bind-address` value for exporter binds and
scrape targets. It does not yet configure PostgreSQL or PgBouncer to listen on
loopback, Tailscale, and VPC addresses together. Do not treat the requested
multi-interface listener setup as deployed. The AWS Security Group is not
managed by this installer and must be checked before exposing any port.

The Tailscale DNS name is a TLS identity/SAN and must resolve to the Tailscale
address; DNS names are not bind addresses. Adding IPs to a TLS certificate
requires a newly signed CSR; `step ca renew` does not add SANs. The AWS Roles
Anywhere identity certificate remains separate from PostgreSQL server
certificate renewal.

For pgBackRest on Cloudflare R2, the owner manually enters only:

- `/pay-core/staging/r2/account-id` (`String`)
- `/pay-core/staging/r2/bucket` (`String`)
- `/pay-core/staging/postgres/r2-credentials` (`SecureString` JSON with
  `parentAccessKeyId` and `parentSecretAccessKey`)

The pgBackRest cipher is provisioned automatically at
`/pay-core/staging/postgres/backup-cipher` as a `SecureString`. PostgreSQL
login credentials are generated and rotated under
`/pay-core/staging/postgres/credentials/<role>` as `SecureString` parameters.
No PostgreSQL credential or cipher is stored in Secrets Manager.

The local `repo1-s3-process-cmd` helper generates temporary credentials scoped
to the configured bucket prefix and emits AWS process-credential JSON version 1.
Its executable and each argument are separate repeatable pgBackRest config
entries, as required by the upstream option format.

## Installation and validation

The existing installer installs the host monitoring components and copies the
Prometheus integration artifacts to `/etc/pay-core/postgres/`. It renders
`prometheus-postgres-scrape.yml` using the configured bind address, environment,
and host label; the collector and scrape target therefore use matching labels.
Review the installer and all rendered configuration before running it: it also
manages PostgreSQL, PgBouncer, backup, AWS Roles Anywhere, and TLS resources. Do
not run it as a dashboard-import or metrics-only operation.

Local configuration tests:

```sh
python3 -m unittest discover -s infra/postgres -p 'test_*.py'
```

These are static artifact and shell-syntax checks. They do not execute the
installer or prove the exporters can reach a live PostgreSQL/Prometheus
deployment.

Before deploying the scrape configuration:

1. Copy the rendered scrape configuration to the Prometheus owner and confirm
   its target address is reachable only through the intended private route.
2. Load the PostgreSQL rules into the existing Prometheus rule configuration.
3. Check Prometheus configuration and rules with the installed `promtool`.
4. Import `grafana-postgres-dashboard.json` and confirm each panel uses the
   expected real series.
5. Verify target `up` and collection-success metrics from the deployed
   Prometheus instance. Local JSON/YAML/shell checks do not prove a live scrape.

The metric templates, dashboard, alert rules, and process allowlist are
implemented in this directory. Live exporter startup, Prometheus scraping,
Grafana rendering, alert delivery, and PostgreSQL permission behavior have not
been validated by the local checks.

The installer is intentionally not executed by local validation. A real
Prometheus/Grafana/PostgreSQL environment is required to validate live
collection, permissions, alert delivery, and dashboard data.
