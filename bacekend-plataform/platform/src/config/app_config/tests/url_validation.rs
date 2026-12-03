use super::*;

#[test]
fn database_url_rejects_missing_host_credentials_and_sensitive_query_parameters() {
    for value in [
        "postgres:///payvia",
        "postgres://tester@127.0.0.1/payvia",
        "postgres://:secret@127.0.0.1/payvia",
        "postgres://tester:secret@127.0.0.1/payvia?password=leaked",
        "postgres://tester:secret@127.0.0.1/payvia?sslpassword=leaked",
        "postgres://tester:secret@127.0.0.1/payvia?application_name=abcdefghijklmnopqrstuvwxyz1234567",
    ] {
        assert!(!validate_database_url(value), "{value}");
    }
}

#[test]
fn database_url_allows_bounded_tls_certificate_paths() {
    let path = "a".repeat(512);
    let valid = format!("postgres://tester:secret@db.internal/payvia?sslrootcert={path}");
    assert!(validate_database_url(&valid));

    let path = "a".repeat(513);
    let invalid = format!("postgres://tester:secret@db.internal/payvia?sslrootcert={path}");
    assert!(!validate_database_url(&invalid));
}

#[test]
fn redis_url_rejects_query_fragment_missing_password_and_unsupported_scheme() {
    for value in [
        "redis://redis.internal/0",
        "http://:secret@redis.internal/0",
        "redis://:secret@redis.internal/0?token=value",
        "redis://:secret@redis.internal/0#fragment",
    ] {
        assert!(!validate_redis_url(value), "{value}");
    }
    assert!(validate_redis_url("redis://:secret@redis.internal/0"));
    assert!(validate_redis_url("rediss://:secret@redis.internal/0"));
}

#[test]
fn nats_url_rejects_embedded_credentials_query_fragment_and_unsupported_scheme() {
    for value in [
        "http://nats.internal:4222",
        "nats://user:secret@nats.internal:4222",
        "nats://nats.internal:4222?token=value",
        "nats://nats.internal:4222#fragment",
    ] {
        assert!(!validate_nats_url(value), "{value}");
    }
    assert!(validate_nats_url("nats://nats.internal:4222"));
    assert!(validate_nats_url("tls://nats.internal:4222"));
}

#[test]
fn otlp_endpoint_rejects_unsupported_scheme_credentials_query_and_fragment() {
    for value in [
        "ftp://collector.internal:4317",
        "https://user:secret@collector.internal:4317",
        "https://collector.internal:4317?token=value",
        "https://collector.internal:4317#fragment",
    ] {
        assert!(!validate_otlp_endpoint(value), "{value}");
    }
    assert!(validate_otlp_endpoint("http://collector.internal:4317"));
    assert!(validate_otlp_endpoint("https://collector.internal:4317"));
}
