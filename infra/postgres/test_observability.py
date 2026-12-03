import json
import subprocess
import unittest
from pathlib import Path


POSTGRES_INFRA = Path(__file__).resolve().parent


class PostgresObservabilityTests(unittest.TestCase):
    def read(self, name: str) -> str:
        return (POSTGRES_INFRA / name).read_text(encoding="utf-8")

    def test_shell_scripts_pass_bash_syntax(self) -> None:
        for name in (
            "install_all-2_postgres_pgbouncer_backup.sh",
            "refresh-runtime-secrets.sh",
            "rotate-postgres-login-secrets.sh",
            "collect-postgres-prometheus-metrics.sh",
        ):
            result = subprocess.run(
                ["bash", "-n", str(POSTGRES_INFRA / name)],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, f"{name}: {result.stderr}")

    def test_dashboard_is_valid_and_covers_requested_metrics(self) -> None:
        dashboard = json.loads(self.read("grafana-postgres-dashboard.json"))
        serialized = json.dumps(dashboard)
        titles = {panel["title"] for panel in dashboard["panels"]}
        self.assertEqual(dashboard["uid"], "pay-core-postgres-infrastructure")
        for title in (
            "CPU usage",
            "Memory usage",
            "Load average",
            "Disk usage by mountpoint",
            "Disk I/O",
            "Network RX / TX",
            "HTTP latency p50 / p95 / p99",
            "HTTP request rate",
            "HTTP 5xx error rate",
            "Top processes by CPU",
            "Top processes by resident memory",
        ):
            self.assertIn(title, titles)
        for metric in (
            "node_cpu_seconds_total",
            "node_memory_MemTotal_bytes",
            "node_memory_MemAvailable_bytes",
            "node_memory_Cached_bytes",
            "node_memory_Buffers_bytes",
            "node_load1",
            "node_load5",
            "node_load15",
            "node_filesystem_size_bytes",
            "node_filesystem_avail_bytes",
            "node_disk_read_bytes_total",
            "node_disk_written_bytes_total",
            "node_network_receive_bytes_total",
            "node_network_transmit_bytes_total",
            "node_uname_info",
            "http_requests_total",
            "http_request_duration_seconds_bucket",
            "process_cpu_seconds_total",
            "process_resident_memory_bytes",
            "namedprocess_namegroup_cpu_seconds_total",
            "namedprocess_namegroup_memory_bytes",
            "pay-core_postgres_connections",
            "pay-core_postgres_max_connections",
            "pay-core_postgres_active_connections",
            "pay-core_postgres_transactions_committed_total",
            "pay-core_postgres_transactions_rolled_back_total",
            "pay-core_postgres_deadlocks_total",
            "pay-core_postgres_blocks_hit_total",
            "pay-core_postgres_blocks_read_total",
            "pay-core_postgres_temp_bytes_total",
            "pay-core_postgres_locks",
            "pay-core_postgres_oldest_transaction_seconds",
            "pay-core_postgres_last_backup_success_timestamp_seconds",
            "pay-core_postgres_last_restore_test_success_timestamp_seconds",
            "pay-core_postgres_tls_earliest_expiry_timestamp_seconds",
        ):
            self.assertIn(metric, serialized)
        self.assertIn('app=~\\"$app\\"', serialized)
        self.assertIn('service=~\\"$service\\"', serialized)
        self.assertIn('host=~\\"$host\\"', serialized)
        self.assertIn('environment=~\\"$environment\\"', serialized)
        for boundary in ('le=\\"0.1\\"', 'le=\\"0.5\\"', 'le=\\"1\\"'):
            self.assertIn(boundary, serialized)

    def test_scrape_jobs_have_stable_labels_and_process_exporter(self) -> None:
        scrape = self.read("prometheus-postgres-scrape.yml.tmpl")
        self.assertIn("job_name: pay-core-postgres-node", scrape)
        self.assertIn("job_name: pay-core-postgres-processes", scrape)
        self.assertIn("honor_labels: true", scrape)
        self.assertIn("app: postgres", scrape)
        self.assertIn('environment: "__POSTGRES_ENVIRONMENT__"', scrape)
        self.assertIn('host: "__POSTGRES_HOST_LABEL__"', scrape)
        self.assertIn("__POSTGRES_PROMETHEUS_BIND_ADDRESS__:9256", scrape)

    def test_database_collection_omits_failed_stats_instead_of_reporting_zero(self) -> None:
        collector = self.read("collect-postgres-prometheus-metrics.sh")
        for metric in (
            "pay-core_postgres_metrics_collection_success",
            "pay-core_postgres_metrics_collection_timestamp_seconds",
            "pay-core_postgres_active_connections",
            "pay-core_postgres_transactions_committed_total",
            "pay-core_postgres_deadlocks_total",
            "pay-core_postgres_blocks_hit_total",
            "pay-core_postgres_temp_bytes_total",
            "pay-core_postgres_locks",
            "pay-core_postgres_oldest_transaction_seconds",
        ):
            self.assertIn(metric, collector)
        self.assertIn("database statistics are unavailable; collection status was published", collector)
        self.assertIn("logger -p daemon.err -t pay-core-postgres-metrics", collector)
        self.assertNotIn("PG_CONNECTIONS=$(runuser", collector)
        self.assertNotIn("PG_CONNECTIONS=0", collector)

    def test_process_exporter_is_allowlisted_and_runs_unprivileged(self) -> None:
        config = self.read("process-exporter.yml")
        service = self.read("process-exporter.service.tmpl")
        self.assertIn("- postgres", config)
        self.assertIn("- pgbouncer", config)
        self.assertIn("children=false", service)
        self.assertIn("threads=false", service)
        self.assertIn("User=postgres-process-exporter", service)
        self.assertIn("NoNewPrivileges=true", service)
        self.assertIn("install -o root -g postgres-process-exporter -m 0640", self.read("install_all-2_postgres_pgbouncer_backup.sh"))
        self.assertNotIn("{{.PID}}", config)
        self.assertNotIn("{{.Cmdline}}", config)

    def test_installer_preserves_existing_aws_tls_backup_and_metrics_setup(self) -> None:
        installer = self.read("install_all-2_postgres_pgbouncer_backup.sh")
        for required in (
            "AWS_PROFILE_NAME",
            "awscli sts get-caller-identity",
            "renew-mtls-certificates.sh",
            "pgbackrest-with-runtime-secrets.sh",
            "compose.node-exporter.yml",
            "prometheus-postgres-scrape.yml.tmpl",
            "grafana-postgres-dashboard.json",
            "process-exporter-0.8.7",
            "sha256sum --check",
            "pay-core-postgres-process-exporter.service",
            "$POSTGRES_ENVIRONMENT $POSTGRES_HOST_LABEL",
            '"$POSTGRES_INFRA_DIR/prometheus-postgres-scrape.yml"',
            "__POSTGRES_PROMETHEUS_BIND_ADDRESS__",
        ):
            self.assertIn(required, installer)

    def test_r2_credentials_use_parameter_store_secure_string(self) -> None:
        installer = self.read("install_all-2_postgres_pgbouncer_backup.sh")
        refresher = self.read("refresh-runtime-secrets.sh")
        self.assertIn(
            "repo1-s3-process-cmd=$R2_CREDENTIAL_HELPER\n"
            "repo1-s3-process-cmd=$R2_ACCOUNT_ID\n"
            "repo1-s3-process-cmd=$R2_BUCKET\n"
            "repo1-s3-process-cmd=$R2_PREFIX",
            installer,
        )
        self.assertIn('/postgres/r2-credentials', installer)
        self.assertIn('Parameter.Type', installer)
        self.assertIn('== SecureString', installer)
        self.assertIn('ssm get-parameter', refresher)
        self.assertIn('--with-decryption', refresher)
        self.assertIn('Parameter.Type', refresher)
        self.assertIn('parameter_type" == SecureString', refresher)
        self.assertIn('R2 credentials must be stored as an SSM SecureString', installer)

    def test_postgres_credentials_and_cipher_use_parameter_store(self) -> None:
        installer = self.read("install_all-2_postgres_pgbouncer_backup.sh")
        refresher = self.read("refresh-runtime-secrets.sh")
        rotator = self.read("rotate-postgres-login-secrets.sh")
        for script in (installer, refresher, rotator):
            self.assertNotIn("secretsmanager", script.lower())
        self.assertIn('postgres/backup-cipher', installer)
        self.assertIn('awscli ssm put-parameter', installer)
        self.assertIn('--type SecureString', installer)
        self.assertIn('fetch_secure_parameter "$BACKUP_CIPHER_PARAMETER_NAME"', refresher)
        self.assertIn('ssm put-parameter', rotator)
        self.assertIn('ssm delete-parameter', rotator)
        self.assertIn('pending_name="$parameter_name/pending"', rotator)

    def test_restore_verifier_resolves_pg_amcheck_from_versioned_binary_path(self) -> None:
        verifier = self.read("verify-backup-restore.sh")
        self.assertIn('PG_AMCHECK="/usr/lib/postgresql/$PG_VERSION/bin/pg_amcheck"', verifier)
        self.assertIn('if [[ ! -x "$PG_AMCHECK" ]]; then', verifier)
        self.assertIn('PG_AMCHECK=$(command -v pg_amcheck)', verifier)
        self.assertIn('--start-conf=manual', verifier)
        self.assertNotIn('--start-conf=disabled', verifier)
        self.assertIn('archive-get %f "%p"', verifier)
        self.assertIn('pgbackrest-with-runtime-secrets', verifier)
        self.assertIn('--pg1-path="$DATA_DIR" archive-get', verifier)
        self.assertIn('RECOVERY_STATE=t\nfor attempt in $(seq 1 300); do', verifier)
        self.assertIn('[[ "$RECOVERY_STATE" == f ]] && break', verifier)
        self.assertIn('--install-missing', verifier)


if __name__ == "__main__":
    unittest.main()
