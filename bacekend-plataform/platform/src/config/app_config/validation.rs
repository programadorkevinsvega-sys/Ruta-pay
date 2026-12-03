use super::{
    AppConfig, ConfigError, valid_sentry_traces_sample_rate, validate_database_url,
    validate_nats_url, validate_production_database_url, validate_redis_url,
};

pub(super) fn validate_config(config: &AppConfig) -> Result<(), ConfigError> {
    if config
        .sentry_traces_sample_rate
        .is_some_and(|rate| !valid_sentry_traces_sample_rate(rate))
    {
        return Err(ConfigError::InvalidValue {
            variable: "SENTRY_TRACES_SAMPLE_RATE",
        });
    }
    if !validate_database_url(&config.database_url) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_URL",
        });
    }
    if config
        .database_read_url
        .as_deref()
        .is_some_and(|url| !validate_database_url(url))
    {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL",
        });
    }
    if !validate_redis_url(&config.redis_url) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_URL",
        });
    }
    let has_username = !config.nats_username.trim().is_empty();
    let username_is_whitespace =
        !config.nats_username.is_empty() && config.nats_username.trim().is_empty();
    let has_password = !config.nats_password.is_empty();
    if !validate_nats_url(&config.nats_url)
        || username_is_whitespace
        || (has_username != has_password)
        || (!config.require_mtls && (!has_username || config.nats_password.len() < 32))
        || (config.require_mtls && has_username && config.nats_password.len() < 32)
    {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL",
        });
    }
    if !["development", "test", "staging", "production"].contains(&config.environment.as_str()) {
        return Err(ConfigError::InvalidValue {
            variable: "APP_ENV",
        });
    }
    let redis_tls_paths = [
        config.redis_tls_root_ca.is_some(),
        config.redis_tls_client_cert.is_some(),
        config.redis_tls_client_key.is_some(),
    ];
    let nats_tls_paths = [
        config.nats_tls_root_ca.is_some(),
        config.nats_tls_client_cert.is_some(),
        config.nats_tls_client_key.is_some(),
    ];
    if redis_tls_paths.iter().any(|configured| *configured)
        && !redis_tls_paths.iter().all(|configured| *configured)
    {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT",
        });
    }
    if matches!(config.environment.as_str(), "production" | "staging") && !config.require_mtls {
        return Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS",
        });
    }
    if config.require_mtls && !validate_production_database_url(&config.database_url) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_URL",
        });
    }
    if config.environment == "production" {
        let read_url = config
            .database_read_url
            .as_deref()
            .ok_or(ConfigError::InvalidValue {
                variable: "PLATFORM_DATABASE_READ_URL",
            })?;
        if read_url == config.database_url || !validate_production_database_url(read_url) {
            return Err(ConfigError::InvalidValue {
                variable: "PLATFORM_DATABASE_READ_URL",
            });
        }
    }
    if config.require_mtls && !redis_tls_paths.iter().all(|configured| *configured) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_TLS_CLIENT_CERT",
        });
    }
    if (config.environment == "production" || config.require_mtls)
        && url::Url::parse(&config.redis_url).is_ok_and(|url| url.scheme() != "rediss")
    {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_URL",
        });
    }
    if config.require_mtls && !nats_tls_paths.iter().all(|configured| *configured) {
        return Err(ConfigError::InvalidValue {
            variable: "NATS_TLS_CLIENT_CERT",
        });
    }
    if config.require_mtls
        && url::Url::parse(&config.nats_url).is_ok_and(|url| url.scheme() != "tls")
    {
        return Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS",
        });
    }
    if !config.require_mtls
        && (url::Url::parse(&config.database_url).is_ok_and(|url| {
            url.query_pairs()
                .find(|(key, _)| key == "sslmode")
                .is_none_or(|(_, value)| value != "disable")
        }) || url::Url::parse(&config.redis_url).is_ok_and(|url| url.scheme() != "redis")
            || url::Url::parse(&config.nats_url).is_ok_and(|url| url.scheme() != "nats")
            || redis_tls_paths.iter().any(|configured| *configured)
            || nats_tls_paths.iter().any(|configured| *configured))
    {
        return Err(ConfigError::InvalidValue {
            variable: "PAYVIA_REQUIRE_MTLS",
        });
    }
    if !config.grpc_addr.ip().is_loopback() {
        return Err(ConfigError::InvalidValue {
            variable: "APP_MODULE_GRPC_ADDR",
        });
    }
    if !config.metrics_addr.ip().is_loopback()
        && config
            .metrics_token
            .as_deref()
            .is_none_or(|token| token.len() < 32)
    {
        return Err(ConfigError::InvalidValue {
            variable: "APP_METRICS_BEARER_TOKEN",
        });
    }
    Ok(())
}
