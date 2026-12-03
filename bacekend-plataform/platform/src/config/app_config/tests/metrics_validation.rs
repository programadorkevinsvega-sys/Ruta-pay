use super::*;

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
