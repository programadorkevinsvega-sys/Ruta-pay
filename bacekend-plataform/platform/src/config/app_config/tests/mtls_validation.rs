use super::*;

#[test]
fn production_requires_verified_database_tls_and_complete_redis_client_identity() {
    let mut config = isolated_valid_config();
    config.environment = "production".to_owned();
    config.require_mtls = true;
    config.database_read_url = Some(
        "postgres://reader:password@db-reader.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned(),
    );
    config.database_url =
        "postgres://user:password@db.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned();
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    config.nats_url = "tls://nats.internal:4222".to_owned();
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
            variable: "PLATFORM_REDIS_URL"
        })
    );
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "NATS_TLS_CLIENT_CERT"
        })
    );
    config.nats_tls_root_ca = Some("/etc/nats/ca.pem".into());
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "NATS_TLS_CLIENT_CERT"
        })
    );
    config.nats_tls_client_cert = Some("/etc/nats/platform.crt".into());
    config.nats_tls_client_key = Some("/etc/nats/platform.key".into());
    assert_eq!(validate_config(&config), Ok(()));
    config.nats_username.clear();
    config.nats_password.clear();
    assert_eq!(validate_config(&config), Ok(()));
    config.nats_username = " ".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL"
        })
    );
    config.nats_username = "partial-user".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL"
        })
    );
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
fn mtls_can_be_enabled_for_staging_when_all_tls_material_is_configured() {
    let mut config = isolated_valid_config();
    config.environment = "staging".to_owned();
    config.require_mtls = true;
    config.database_url =
        "postgres://user:password@db.internal/payvia?sslmode=verify-full&sslrootcert=/etc/ca.pem&sslcert=/etc/client.crt&sslkey=/etc/client.key"
            .to_owned();
    config.redis_url = "rediss://:password@redis.internal/0".to_owned();
    config.nats_url = "tls://nats.internal:4222".to_owned();
    assert_eq!(
        validate_config(&config),
        Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT"
        })
    );

    config.redis_tls_root_ca = Some("/etc/redis/ca.pem".into());
    config.redis_tls_client_cert = Some("/etc/redis/client.crt".into());
    config.redis_tls_client_key = Some("/etc/redis/client.key".into());
    config.nats_tls_root_ca = Some("/etc/nats/ca.pem".into());
    config.nats_tls_client_cert = Some("/etc/nats/client.crt".into());
    config.nats_tls_client_key = Some("/etc/nats/client.key".into());
    assert_eq!(validate_config(&config), Ok(()));
}
