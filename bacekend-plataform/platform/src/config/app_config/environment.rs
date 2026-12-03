use std::{env, net::SocketAddr, path::PathBuf, str::FromStr};

use super::{
    ConfigError, validate_database_url, validate_nats_url, validate_otlp_endpoint,
    validate_redis_url,
};

pub(super) fn database_url() -> Result<String, ConfigError> {
    let value = env::var("PLATFORM_DATABASE_URL").map_err(|_| ConfigError::InvalidValue {
        variable: "PLATFORM_DATABASE_URL",
    })?;
    if !validate_database_url(&value) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_URL",
        });
    }
    Ok(value)
}

pub(super) fn optional_database_read_url() -> Result<Option<String>, ConfigError> {
    let Some(value) = optional("PLATFORM_DATABASE_READ_URL") else {
        return Ok(None);
    };
    if !validate_database_url(&value) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_DATABASE_READ_URL",
        });
    }
    Ok(Some(value))
}

pub(super) fn redis_url() -> Result<String, ConfigError> {
    let value = env::var("PLATFORM_REDIS_URL").map_err(|_| ConfigError::InvalidValue {
        variable: "PLATFORM_REDIS_URL",
    })?;
    if !validate_redis_url(&value) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_REDIS_URL",
        });
    }
    Ok(value)
}

pub(super) fn nats_url() -> Result<String, ConfigError> {
    let value =
        env::var("PLATFORM_NATS_URL").unwrap_or_else(|_| "nats://127.0.0.1:4222".to_owned());
    if !validate_nats_url(&value) {
        return Err(ConfigError::InvalidValue {
            variable: "PLATFORM_NATS_URL",
        });
    }
    Ok(value)
}

fn required(variable: &'static str) -> Result<String, ConfigError> {
    env::var(variable)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .ok_or(ConfigError::InvalidValue { variable })
}

pub(super) fn nats_credential(
    variable: &'static str,
    require_mtls: bool,
) -> Result<String, ConfigError> {
    if require_mtls {
        Ok(optional(variable).unwrap_or_default())
    } else {
        required(variable)
    }
}

pub(super) fn optional_path(variable: &'static str) -> Option<PathBuf> {
    env::var_os(variable)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

pub(super) fn boolean(variable: &'static str, default: bool) -> Result<bool, ConfigError> {
    match env::var(variable) {
        Ok(value) => parse_boolean(variable, &value),
        Err(env::VarError::NotPresent) => Ok(default),
        Err(env::VarError::NotUnicode(_)) => Err(ConfigError::InvalidValue { variable }),
    }
}

pub(super) fn parse_boolean(variable: &'static str, value: &str) -> Result<bool, ConfigError> {
    if value.eq_ignore_ascii_case("true") {
        Ok(true)
    } else if value.eq_ignore_ascii_case("false") {
        Ok(false)
    } else {
        Err(ConfigError::InvalidValue { variable })
    }
}

pub(super) fn address(variable: &'static str, default: &str) -> Result<SocketAddr, ConfigError> {
    let value = env::var(variable).unwrap_or_else(|_| default.to_owned());
    parse_address(variable, &value)
}

pub(super) fn parse_address(
    variable: &'static str,
    value: &str,
) -> Result<SocketAddr, ConfigError> {
    SocketAddr::from_str(value).map_err(|_| ConfigError::InvalidAddress { variable })
}

pub(super) fn value(variable: &str, default: &str) -> String {
    env::var(variable).unwrap_or_else(|_| default.to_owned())
}

pub(super) fn otlp_endpoint() -> Result<Option<String>, ConfigError> {
    let endpoint = optional("OTEL_EXPORTER_OTLP_ENDPOINT");
    if endpoint
        .as_deref()
        .is_some_and(|value| !validate_otlp_endpoint(value))
    {
        return Err(ConfigError::InvalidValue {
            variable: "OTEL_EXPORTER_OTLP_ENDPOINT",
        });
    }
    Ok(endpoint)
}

pub(super) fn sentry_dsn() -> Result<Option<String>, ConfigError> {
    let dsn = optional("SENTRY_DSN");
    if dsn
        .as_deref()
        .is_some_and(|value| value.parse::<sentry::types::Dsn>().is_err())
    {
        return Err(ConfigError::InvalidValue {
            variable: "SENTRY_DSN",
        });
    }
    Ok(dsn)
}

pub(super) fn sentry_traces_sample_rate() -> Result<Option<f32>, ConfigError> {
    let rate = optional("SENTRY_TRACES_SAMPLE_RATE")
        .map(|value| {
            value.parse::<f32>().map_err(|_| ConfigError::InvalidValue {
                variable: "SENTRY_TRACES_SAMPLE_RATE",
            })
        })
        .transpose()?;
    if rate.is_some_and(|value| !valid_sentry_traces_sample_rate(value)) {
        return Err(ConfigError::InvalidValue {
            variable: "SENTRY_TRACES_SAMPLE_RATE",
        });
    }
    Ok(rate)
}

pub(super) fn valid_sentry_traces_sample_rate(rate: f32) -> bool {
    rate.is_finite() && (0.0..=1.0).contains(&rate)
}

pub(super) fn optional(variable: &str) -> Option<String> {
    env::var(variable)
        .ok()
        .filter(|value| !value.trim().is_empty())
}
