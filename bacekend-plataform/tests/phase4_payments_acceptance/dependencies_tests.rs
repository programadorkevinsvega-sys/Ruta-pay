use super::super::postgres_dependencies::validate_postgres_test_urls;
use super::{
    is_remote_host, normalize_service_scheme, select_nats_authentication, validate_mtls_identity,
};
use platform_runtime::event_workers::NatsAuthentication;
use url::Url;

#[test]
fn classifies_loopback_and_vm_hosts() {
    assert!(!is_remote_host(&Url::parse("postgresql://localhost/test").unwrap()).unwrap());
    assert!(is_remote_host(&Url::parse("postgresql://192.0.2.1/test").unwrap()).unwrap());
}

#[test]
fn plaintext_postgres_removes_tls_parameters_and_preserves_other_options() {
    let configured = "postgresql://acceptance:secret@192.0.2.1/postgres?sslmode=verify-full&sslrootcert=/run/vault/ca.pem&sslcert=/run/vault/client.crt&sslkey=/run/vault/client.key&application_name=phase4";
    let normalized = Url::parse(
        &payvia_platform_core::config::app_config::plaintext_database_url(configured)
            .expect("database URL normalizes"),
    )
    .expect("normalized URL parses");
    assert_eq!(
        normalized.query_pairs().find(|(key, _)| key == "sslmode"),
        Some(("sslmode".into(), "disable".into()))
    );
    assert!(!normalized.query().unwrap_or_default().contains("sslcert"));
    assert!(
        normalized
            .query_pairs()
            .any(|(key, value)| key == "application_name" && value == "phase4")
    );
}

#[test]
fn service_urls_match_the_selected_transport_mode() {
    assert_eq!(
        normalize_service_scheme(
            "rediss://redis.internal/0",
            "rediss",
            "redis",
            false,
            "Redis"
        )
        .expect("plaintext mode downgrades the scheme"),
        "redis://redis.internal/0"
    );
    assert_eq!(
        normalize_service_scheme("nats://nats.internal:4222", "tls", "nats", true, "NATS")
            .expect("TLS mode upgrades the scheme"),
        "tls://nats.internal:4222"
    );
    assert!(
        normalize_service_scheme("http://redis.internal/0", "rediss", "redis", false, "Redis")
            .is_err()
    );
}

#[test]
fn local_postgres_can_keep_the_per_database_runtime_role() {
    let runtime = validate_postgres_test_urls("postgresql://admin@localhost/postgres", None)
        .expect("local test database setup remains supported");
    assert!(runtime.is_none());
}

#[test]
fn postgres_runtime_identity_must_share_the_admin_endpoint() {
    let result = validate_postgres_test_urls(
        "postgresql://admin@localhost/postgres",
        Some("postgresql://runtime@192.0.2.1/postgres"),
    );
    assert!(result.is_err());
}

#[test]
fn postgres_runtime_identity_must_use_a_distinct_role() {
    let result = validate_postgres_test_urls(
        "postgresql://acceptance@localhost/postgres",
        Some("postgresql://acceptance@localhost/postgres"),
    );
    assert!(result.is_err());
}

#[test]
fn postgres_runtime_role_supports_the_documented_hyphenated_name() {
    let runtime = validate_postgres_test_urls(
        "postgresql://acceptance@localhost/postgres",
        Some("postgresql://phase4-postgres-runtime@localhost/postgres"),
    )
    .expect("documented runtime role is valid");
    assert!(runtime.is_some());
}

#[test]
fn postgres_runtime_role_rejects_sql_identifier_injection() {
    let result = validate_postgres_test_urls(
        "postgresql://admin@localhost/postgres",
        Some("postgresql://runtime%22%3BDROP%20ROLE%20admin@localhost/postgres"),
    );
    assert!(result.is_err());
}

#[test]
fn requires_client_identity_only_when_mtls_is_enabled() {
    assert!(validate_mtls_identity("Redis", true, false).is_err());
    assert!(validate_mtls_identity("NATS", true, false).is_err());
    assert!(validate_mtls_identity("Redis", false, false).is_ok());
    assert!(validate_mtls_identity("NATS", false, false).is_ok());
}

#[test]
fn remote_nats_uses_certificate_mapping_without_password_credentials() {
    let authentication = select_nats_authentication(true, None).expect("mapped identity");
    assert!(matches!(
        authentication,
        NatsAuthentication::CertificateMapped
    ));
    assert!(select_nats_authentication(false, None).is_err());
}
