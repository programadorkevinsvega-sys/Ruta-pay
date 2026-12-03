import json
import subprocess
import unittest
from pathlib import Path


REDIS_NATIVE = Path(__file__).resolve().parent


class RedisNativeObservabilityTests(unittest.TestCase):
    def read(self, name: str) -> str:
        return (REDIS_NATIVE / name).read_text(encoding="utf-8")

    def test_shell_scripts_pass_bash_syntax(self) -> None:
        for name in (
            "install-native.sh",
            "deploy-exporter.sh",
            "deploy-loki.sh",
            "refresh-acl.sh",
            "renew-certificates.sh",
            "test-loki-delivery.sh",
        ):
            result = subprocess.run(
                ["bash", "-n", str(REDIS_NATIVE / name)],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, f"{name}: {result.stderr}")

    def test_redis_keeps_cache_only_and_tls(self) -> None:
        config = self.read("redis-pay-core.conf.tmpl")
        self.assertIn("tls-port 6379", config)
        self.assertIn("tls-auth-clients yes", config)
        self.assertIn('save ""', config)
        self.assertIn("appendonly no", config)
        self.assertIn("allkeys-lru", config)

    def test_exporter_has_mtls_and_minimum_privilege_acl(self) -> None:
        service = self.read("redis-exporter.service.tmpl")
        acl = self.read("refresh-acl.sh")
        self.assertIn("rediss://REDIS_DNS_NAME:6379", service)
        self.assertIn("tls-client-cert-file", service)
        self.assertIn("tls-client-key-file", service)
        self.assertIn("tls-ca-cert-file", service)
        self.assertIn("pay-core-redis-exporter", acl)
        self.assertIn("exporter_password", acl)
        self.assertIn("rediss://{dns}:6379", acl)
        self.assertIn("json.dump", acl)
        self.assertIn("+info", acl)
        self.assertNotIn(" +all ", acl)

    def test_prometheus_artifacts_cover_required_signals(self) -> None:
        scrape = self.read("prometheus-redis-scrape.yml.tmpl")
        rules = self.read("prometheus-redis.rules.yml")
        for required in (
            "pay-core-redis",
            "/metrics",
            "RedisExporterTargetDown",
            "RedisScrapeError",
            "RedisMemoryUsageOver90",
            "RedisEvictions",
            "RedisRejectedConnections",
            "RedisConnectionSaturation",
            "RedisSlowlogGrowing",
        ):
            self.assertIn(required, scrape + rules)

    def test_prometheus_scrapes_securely_label_each_exporter(self) -> None:
        scrape = self.read("prometheus-redis-scrape.yml.tmpl")
        for job in (
            "pay-core-redis",
            "pay-core-redis-node",
            "pay-core-redis-processes",
        ):
            self.assertIn(f"job_name: {job}", scrape)
        self.assertEqual(scrape.count("scheme: https"), 3)
        self.assertEqual(scrape.count("basic_auth:"), 3)
        self.assertEqual(scrape.count('app: redis'), 3)
        self.assertEqual(scrape.count('environment: "__REDIS_ENVIRONMENT__"'), 3)
        self.assertEqual(scrape.count('host: "__REDIS_HOST_LABEL__"'), 3)
        self.assertEqual(scrape.count("password_file:"), 3)
        self.assertNotIn("insecure_skip_verify: true", scrape)
        self.assertIn("REDIS_ACL_SECRET_ID=pay-core/staging/redis/acl", self.read(".env.example"))

    def test_grafana_dashboard_is_valid_and_has_cache_signals(self) -> None:
        dashboard = json.loads(self.read("grafana-redis-dashboard.json"))
        titles = {panel["title"] for panel in dashboard["panels"]}
        self.assertIn("pay-core Redis", dashboard["title"])
        for required in (
            "Memory used",
            "Evictions",
            "Connected clients",
            "Rejected and blocked",
            "Commands",
            "Hit ratio",
            "CPU",
            "Export scrape",
        ):
            self.assertIn(required, titles)

    def test_redis_dashboard_queries_follow_host_and_environment_filters(self) -> None:
        dashboard = json.loads(self.read("grafana-redis-dashboard.json"))
        redis_queries = [
            target["expr"]
            for panel in dashboard["panels"]
            for target in panel.get("targets", [])
            if "redis_" in target.get("expr", "")
        ]
        self.assertTrue(redis_queries)
        for expression in redis_queries:
            self.assertIn('app="redis"', expression)
            self.assertIn('service="redis"', expression)
            self.assertIn('host=~"$host"', expression)
            self.assertIn('environment=~"$environment"', expression)
        hit_ratio = next(query for query in redis_queries if "redis_keyspace_hits_total" in query)
        self.assertIn("rate(", hit_ratio)
        process_queries = [
            target["expr"]
            for panel in dashboard["panels"]
            for target in panel.get("targets", [])
            if "namedprocess_namegroup_" in target.get("expr", "")
        ]
        self.assertTrue(process_queries)
        for expression in process_queries:
            self.assertIn('host=~"$host"', expression)
            self.assertIn('environment=~"$environment"', expression)

    def test_grafana_dashboard_covers_host_process_and_application_metrics(self) -> None:
        dashboard = json.loads(self.read("grafana-redis-dashboard.json"))
        serialized = json.dumps(dashboard)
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
            "namedprocess_namegroup_cpu_seconds_total",
            "namedprocess_namegroup_memory_bytes",
            "http_requests_total",
            "http_request_duration_seconds_bucket",
            "process_cpu_seconds_total",
            "process_resident_memory_bytes",
        ):
            self.assertIn(metric, serialized)
        self.assertIn('environment=~\\"$environment\\"', serialized)
        self.assertIn('app=~\\"$app\\"', serialized)
        self.assertIn('service=~\\"$service\\"', serialized)

    def test_installer_deploys_all_redis_monitoring_artifacts(self) -> None:
        installer = self.read("install-native.sh")
        env = self.read(".env.example")
        for required in (
            "prometheus-redis-exporter",
            "redis-exporter.service.tmpl",
            "prometheus-redis-scrape.yml.tmpl",
            "prometheus-redis.rules.yml",
            "grafana-redis-dashboard.json",
            "pay-core-redis-exporter.service",
        ):
            self.assertIn(required, installer)
        self.assertNotIn("promtail", installer.lower())
        self.assertIn("deploy-exporter.sh", self.read("README.md"))
        self.assertIn("REDIS_EXPORTER_BIND_ADDRESS", env)
        self.assertIn("REDIS_EXPORTER_PORT", env)
        self.assertIn("LOKI_PUSH_URL", env)
        self.assertNotIn("LOKI_TENANT_ID", env)

    def test_exporter_redeploy_is_separate_from_active_redis_install(self) -> None:
        deploy = self.read("deploy-exporter.sh")
        acl_unit = self.read("acl-refresh.service")
        self.assertIn("redis-native.service", deploy)
        self.assertIn("REDIS_EXPORTER_BIND_ADDRESS", deploy)
        self.assertIn("verify -purpose sslclient", deploy)
        self.assertIn("/etc/pay-core/redis", acl_unit)
        self.assertIn('!= 0.0.0.0', deploy)
        self.assertNotIn("web.listen-address=0.0.0.0", self.read("redis-exporter.service.tmpl"))
        self.assertNotIn("promtail", deploy.lower())

    def test_aws_roles_anywhere_and_redis_mtls_remain_separate(self) -> None:
        installer = self.read("install-native.sh")
        deploy = self.read("deploy-exporter.sh")
        refresh = self.read("refresh-acl.sh")
        renewal = self.read("renew-certificates.sh")
        self.assertIn("/usr/local/bin/aws_signing_helper", deploy)
        self.assertIn("identity.crt", deploy)
        self.assertIn("identity.key", deploy)
        self.assertIn("exporter-client/client.crt", deploy)
        self.assertIn("exporter-client/client.key", deploy)
        self.assertIn("AWS_PROFILE=pay-core-staging aws secretsmanager get-secret-value", refresh)
        self.assertIn("identity.key\n  chmod 0600", installer)
        self.assertIn("chown root:root /etc/pay-core/credentials/redis/identity.key", installer)
        self.assertNotIn("chown root:redis /etc/pay-core/credentials/redis/identity.key", installer)
        for certificate in (
            "metrics/redis-exporter.crt",
            "metrics/node-exporter.crt",
            "metrics/process-exporter.crt",
        ):
            self.assertIn(certificate, renewal)
        self.assertIn("trap cleanup EXIT", renewal)
        self.assertIn("ROLLBACK_DONE", renewal)

    def test_exporter_install_uses_pinned_versions_and_process_allowlist(self) -> None:
        installer = self.read("install-native.sh")
        process_config = self.read("process-exporter.yml")
        self.assertIn("node_exporter-1.13.1", installer)
        self.assertIn("process-exporter-0.8.7", installer)
        self.assertIn("sha256sum --check", installer)
        self.assertIn("-config.path=/etc/pay-core/redis/monitoring/process-exporter.yml", self.read("process-exporter.service.tmpl"))
        self.assertIn("-children=false", self.read("process-exporter.service.tmpl"))
        self.assertIn("process-exporte", process_config)
        self.assertIn("15 visible characters", process_config)
        self.assertIn("prometheus-redi", process_config)

    def test_loki_collects_only_redis_units_and_redacts_secrets(self) -> None:
        config = self.read("alloy-redis.alloy.tmpl")
        service = self.read("pay-core-redis-alloy.service")
        delivery = self.read("test-loki-delivery.sh")
        for unit in (
            "redis-native.service",
            "pay-core-redis-acl-refresh.service",
            "pay-core-redis-acl-refresh.timer",
            "pay-core-redis-cert-renew.service",
            "pay-core-redis-cert-renew.timer",
            "pay-core-redis-loki-redaction-test.service",
        ):
            self.assertIn(unit, config)
        for label in (
            'service     = "redis"',
            "environment = sys.env",
            "host        = sys.env",
            'component   = "cache"',
        ):
            self.assertIn(label, config)
        self.assertIn("password", config)
        self.assertIn("authorization", config)
        self.assertIn("X-Amz-Signature", config)
        self.assertIn("tls_config", config)
        self.assertIn("stage.replace", config)
        self.assertIn("Bearer", config)
        self.assertIn('target_label  = "level"', config)
        self.assertIn('replacement   = "info"', config)
        self.assertIn("max_backoff_retries = 0", config)
        self.assertIn("LOKI_TLS_CA_FILE", config)
        self.assertIn("/loki-client/client.crt", config)
        self.assertIn("/loki-client/client.key", config)
        self.assertNotIn("tenant_id", config)
        self.assertIn("systemd-journal", service)
        self.assertIn("pay-core-redis-alloy", service)
        self.assertNotIn("X-Scope-OrgID", delivery)
        self.assertIn("systemd-run", delivery)
        self.assertIn("loki/api/v1/query_range", delivery)
        self.assertIn("REDACTION_SENTINEL", delivery)

    def test_loki_deployment_pins_alloy_and_keeps_mtls_identity_separate(self) -> None:
        deploy = self.read("deploy-loki.sh")
        renewal = self.read("renew-certificates.sh")
        self.assertIn("ALLOY_VERSION=1.22.0", deploy)
        self.assertIn("29ca37327c02e30ff7cc3a1e0ff3779217f26092a1adc29ff4738f6a9e4370e3", deploy)
        self.assertIn("860933dcdf9535b7b4503e92ae15722668e45c252be8f095a7ad1ae61fff5b8a", deploy)
        self.assertNotIn("LOKI_TENANT_ID", deploy)
        self.assertNotIn("X-Scope-OrgID", deploy)
        self.assertIn("verify -purpose sslclient", deploy)
        self.assertIn("redis-loki-client", deploy)
        self.assertIn("subjectAltName", deploy)
        self.assertIn("loki-client/client.crt", renewal)
        self.assertIn("loki-client/client.key", renewal)
        self.assertIn("pay-core-redis-alloy.service", renewal)
        self.assertIn("LOKI_CLIENT_DNS_NAME=redis-loki-client", self.read("install-native.sh"))

    def test_grafana_dashboard_includes_loki_panels(self) -> None:
        dashboard = json.loads(self.read("grafana-redis-dashboard.json"))
        titles = {panel["title"] for panel in dashboard["panels"]}
        datasources = json.dumps(dashboard["templating"]["list"])
        self.assertIn("Redis logs", titles)
        self.assertIn("ACL and certificate logs", titles)
        self.assertIn("loki", datasources)
        log_queries = [
            target["expr"]
            for panel in dashboard["panels"]
            if panel["type"] == "logs"
            for target in panel.get("targets", [])
        ]
        self.assertEqual(len(log_queries), 2)
        for expression in log_queries:
            self.assertIn('host=~"$host"', expression)
            self.assertIn('environment=~"$environment"', expression)


if __name__ == "__main__":
    unittest.main()
