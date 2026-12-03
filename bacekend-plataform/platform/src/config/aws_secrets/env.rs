use std::env;

use super::ConfigError;

pub(super) fn non_empty_env(name: &str) -> Option<String> {
    env::var(name)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

pub(super) fn parse_port_env(variable: &'static str) -> Result<Option<u16>, ConfigError> {
    let Some(raw) = non_empty_env(variable) else {
        return Ok(None);
    };
    let port = raw
        .parse::<u16>()
        .map_err(|_| ConfigError::InvalidValue { variable })?;
    if port == 0 {
        return Err(ConfigError::InvalidValue { variable });
    }
    Ok(Some(port))
}
