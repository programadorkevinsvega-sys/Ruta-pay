use super::*;

fn test_config(grpc_addr: &str, metrics_addr: &str, metrics_token: Option<String>) -> AppConfig {
    AppConfig {
        database_url: env::var("PLATFORM_TEST_DATABASE_ADMIN_URL")
            .expect("isolated PostgreSQL test administrator URL is configured"),
        database_read_url: None,
        redis_url: env::var("PLATFORM_REDIS_URL")
            .expect("real development Redis URL is configured"),
        redis_tls_root_ca: None,
        redis_tls_client_cert: None,
        redis_tls_client_key: None,
        nats_tls_root_ca: None,
        nats_tls_client_cert: None,
        nats_tls_client_key: None,
        nats_url: env::var("PLATFORM_NATS_URL")
            .expect("real development JetStream URL is configured"),
        nats_username: env::var("NATS_USER").expect("development NATS user is configured"),
        nats_password: env::var("NATS_PASSWORD").expect("development NATS password is configured"),
        http_addr: "0.0.0.0:8080".parse().expect("address"),
        grpc_addr: grpc_addr.parse().expect("address"),
        metrics_addr: metrics_addr.parse().expect("address"),
        environment: "test".to_owned(),
        require_mtls: false,
        version: "test-version".to_owned(),
        otlp_endpoint: None,
        sentry_dsn: None,
        sentry_traces_sample_rate: None,
        metrics_token,
        gateway_request_signing_key: None,
        gateway_request_signing_key_id: None,
    }
}

#[test]
fn defaults_are_valid_and_bind_metrics_locally() {
    let database_url = env::var("PLATFORM_TEST_DATABASE_ADMIN_URL")
        .expect("isolated PostgreSQL test administrator URL is configured");
    let redis_url =
        env::var("PLATFORM_REDIS_URL").expect("real development Redis URL is configured");
    assert!(validate_database_url(&database_url));
    assert!(validate_redis_url(&redis_url));
}

#[test]
fn otlp_endpoint_rejects_credentials_and_query_strings() {
    assert!(!validate_otlp_endpoint(
        "https://user:password@collector.example:4317"
    ));
    assert!(!validate_otlp_endpoint(
        "https://collector.example:4317?token=sensitive"
    ));
    assert!(validate_otlp_endpoint("https://collector.example:4317"));
}

#[test]
fn sentry_trace_sample_rate_is_bounded_and_finite() {
    assert!(valid_sentry_traces_sample_rate(0.0));
    assert!(valid_sentry_traces_sample_rate(1.0));
    assert!(!valid_sentry_traces_sample_rate(-0.1));
    assert!(!valid_sentry_traces_sample_rate(1.1));
    assert!(!valid_sentry_traces_sample_rate(f32::NAN));
    assert!(!valid_sentry_traces_sample_rate(f32::INFINITY));
}

#[test]
fn database_url_requires_postgres_credentials_and_rejects_non_postgres_schemes() {
    let database_url = env::var("PLATFORM_TEST_DATABASE_ADMIN_URL")
        .expect("isolated PostgreSQL test administrator URL is configured");
    assert!(validate_database_url(&database_url));
    assert!(!validate_database_url("redis://database.invalid/payvia"));
    assert!(!validate_database_url("postgres://db.internal/payvia"));
}

#[test]
fn redis_url_requires_password_and_supported_scheme() {
    let redis_url =
        env::var("PLATFORM_REDIS_URL").expect("real development Redis URL is configured");
    assert!(validate_redis_url(&redis_url));
    assert!(!validate_redis_url("redis://redis.internal/0"));
    assert!(!validate_redis_url("https://redis.internal/0"));
}

#[test]
fn non_loopback_grpc_listener_is_rejected_without_mtls() {
    let config = test_config("0.0.0.0:50051", "127.0.0.1:9090", None);
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "APP_MODULE_GRPC_ADDR"
        })
    );
}

#[test]
fn non_loopback_metrics_requires_a_long_bearer_token() {
    let config = test_config("127.0.0.1:50051", "0.0.0.0:9090", Some("short".to_owned()));
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "APP_METRICS_BEARER_TOKEN"
        })
    );
}

#[test]
fn invalid_bind_address_has_stable_error_code() {
    assert_eq!(
        parse_address("APP_HTTP_ADDR", "not-an-address"),
        Err(ConfigError::InvalidAddress {
            variable: "APP_HTTP_ADDR"
        })
    );
}

fn isolated_valid_config() -> AppConfig {
    AppConfig {
        database_url: "postgres://tester:secret@127.0.0.1/payvia".to_owned(),
        database_read_url: None,
        redis_url: "rediss://:secret@127.0.0.1/0".to_owned(),
        redis_tls_root_ca: None,
        redis_tls_client_cert: None,
        redis_tls_client_key: None,
        nats_tls_root_ca: None,
        nats_tls_client_cert: None,
        nats_tls_client_key: None,
        nats_url: "tls://127.0.0.1:4222".to_owned(),
        nats_username: "ci-user".to_owned(),
        nats_password: "0123456789abcdef0123456789abcdef".to_owned(),
        http_addr: "0.0.0.0:8080".parse().expect("HTTP address"),
        grpc_addr: "127.0.0.1:50051".parse().expect("gRPC address"),
        metrics_addr: "127.0.0.1:9090".parse().expect("metrics address"),
        environment: "test".to_owned(),
        require_mtls: false,
        version: "test-version".to_owned(),
        otlp_endpoint: None,
        sentry_dsn: None,
        sentry_traces_sample_rate: None,
        metrics_token: None,
        gateway_request_signing_key: None,
        gateway_request_signing_key_id: None,
    }
}

#[test]
fn config_accepts_nonproduction_environments_and_rejects_unknown_values() {
    let mut config = isolated_valid_config();
    for environment in ["development", "test", "staging"] {
        config.environment = environment.to_owned();
        assert_eq!(validate_config(&config), Ok(()), "{environment}");
    }
    config.environment = "production".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_URL"
        })
    );
    for environment in ["", "prod", "local", "Production", "unknown"] {
        config.environment = environment.to_owned();
        assert_eq!(
            validate_config(&config),
            Err(ConfigError::InvalidValue {
                variable: "APP_ENV"
            }),
            "{environment}"
        );
    }
}

#[test]
fn production_requires_verified_database_tls_and_complete_redis_client_identity() {
    let mut config = isolated_valid_config();
    config.environment = "production".to_owned();
    config.database_url =
        "postgres://user:password@db.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned();
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT"
        })
    );

    config.redis_tls_root_ca = Some("/etc/redis/ca.pem".into());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT"
        })
    );
    config.redis_tls_client_cert = Some("/etc/redis/client.crt".into());
    config.redis_tls_client_key = Some("/etc/redis/client.key".into());
    config.redis_url = "redis://:password@redis.internal/0".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT"
        })
    );
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS"
        })
    );
    config.require_mtls = true;
    config.nats_tls_root_ca = Some("/etc/nats/ca.pem".into());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS"
        })
    );
    config.nats_tls_client_cert = Some("/etc/nats/platform.crt".into());
    config.nats_tls_client_key = Some("/etc/nats/platform.key".into());
    assert_eq!(validate_config(&config), Ok(()));
}

#[test]
fn production_database_url_requires_verify_full_and_client_credentials() {
    assert!(validate_production_database_url(
        "postgres://user:password@db.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
    ));
    assert!(!validate_production_database_url(
        "postgres://user:password@db.internal/payvia?sslmode=require&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
    ));
    assert!(!validate_production_database_url(
        "postgres://user:password@db.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem"
    ));
}

#[test]
fn explicit_mtls_requirement_fails_closed_outside_production() {
    let mut config = isolated_valid_config();
    config.environment = "staging".to_owned();
    config.require_mtls = true;
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT"
        })
    );

    config.redis_tls_root_ca = Some("/etc/redis/ca.pem".into());
    config.redis_tls_client_cert = Some("/etc/redis/client.crt".into());
    config.redis_tls_client_key = Some("/etc/redis/client.key".into());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS"
        })
    );
}

#[test]
fn config_rejects_empty_nats_username_and_password_below_minimum_length() {
    let mut config = isolated_valid_config();
    config.nats_username = "   ".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL"
        })
    );

    config = isolated_valid_config();
    config.nats_password = "x".repeat(31);
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL"
        })
    );

    config.nats_password = "x".repeat(32);
    assert_eq!(validate_config(&config), Ok(()));
}

#[test]
fn config_allows_local_metrics_without_token_and_requires_32_bytes_remotely() {
    let mut config = isolated_valid_config();
    assert_eq!(validate_config(&config), Ok(()));

    config.metrics_addr = "0.0.0.0:9090".parse().expect("metrics address");
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "APP_METRICS_BEARER_TOKEN"
        })
    );
    config.metrics_token = Some("x".repeat(31));
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "APP_METRICS_BEARER_TOKEN"
        })
    );
    config.metrics_token = Some("x".repeat(32));
    assert_eq!(validate_config(&config), Ok(()));
}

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

fn production_ready_config() -> AppConfig {
    let mut config = isolated_valid_config();
    config.environment = "production".to_owned();
    config.database_url =
        "postgres://user:password@primary.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned();
    config.database_read_url = Some(
        "postgres://user:password@replica.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned(),
    );
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    config.redis_tls_root_ca = Some("/etc/redis/ca.pem".into());
    config.redis_tls_client_cert = Some("/etc/redis/client.crt".into());
    config.redis_tls_client_key = Some("/etc/redis/client.key".into());
    config.require_mtls = true;
    config.nats_url = "tls://nats.internal:4222".to_owned();
    config.nats_tls_root_ca = Some("/etc/nats/ca.pem".into());
    config.nats_tls_client_cert = Some("/etc/nats/platform.crt".into());
    config.nats_tls_client_key = Some("/etc/nats/platform.key".into());
    config
}

#[test]
fn production_requires_a_distinct_verified_read_database_url() {
    let mut config = production_ready_config();
    assert_eq!(validate_config(&config), Ok(()));

    config.database_read_url = None;
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL"
        })
    );

    config.database_read_url = Some(config.database_url.clone());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL"
        })
    );

    config.database_read_url = Some(
        "postgres://user:password@replica.internal/payvia?sslmode=require&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned(),
    );
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL"
        })
    );
}

#[test]
fn nonproduction_read_database_url_is_optional_and_validated() {
    let mut config = isolated_valid_config();
    assert_eq!(validate_config(&config), Ok(()));

    config.database_read_url = Some("not-a-url".to_owned());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL"
        })
    );

    config.database_read_url = Some("postgres://tester:secret@replica.internal/payvia".to_owned());
    assert_eq!(validate_config(&config), Ok(()));
}
