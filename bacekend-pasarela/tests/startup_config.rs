use std::process::{Command, Output};

fn run_gateway(
    gateway_environment: Option<&str>,
    app_environment: Option<&str>,
    require_mtls: Option<&str>,
) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_bacekend-pasarela"));
    command.env_clear();
    if let Some(environment) = gateway_environment {
        command.env("GATEWAY_ENV", environment);
    }
    if let Some(environment) = app_environment {
        command.env("APP_ENV", environment);
    }
    if let Some(value) = require_mtls {
        command.env("PAYVIA_REQUIRE_MTLS", value);
    }
    command
        .output()
        .expect("gateway startup process should be executable")
}

#[test]
fn rejects_unknown_gateway_environment_before_loading_application_secrets() {
    let output = run_gateway(Some("unknown"), Some("development"), None);
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert!(!output.status.success());
    assert!(stderr.contains("gateway_environment_invalid"));
}

#[test]
fn requires_mtls_in_staging_and_production_with_app_environment_fallback() {
    for (gateway_environment, app_environment) in
        [(Some("StAgInG"), None), (None, Some("PRODUCTION"))]
    {
        let output = run_gateway(gateway_environment, app_environment, Some("false"));
        let stderr = String::from_utf8_lossy(&output.stderr);

        assert!(!output.status.success());
        assert!(stderr.contains("PAYVIA_REQUIRE_MTLS must be true in staging and production"));
    }
}

#[test]
fn accepts_staging_mtls_and_reaches_application_secret_validation() {
    let output = run_gateway(None, Some("StAgInG"), Some("true"));
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert!(!output.status.success());
    assert!(
        stderr.contains("GATEWAY_WOMPI_ACCOUNTS_JSON is required"),
        "expected startup to pass environment and mTLS validation; stderr was: {stderr}"
    );
}

#[test]
fn rejects_invalid_mtls_toggle_before_loading_application_secrets() {
    let output = run_gateway(Some("development"), None, Some("enabled"));
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert!(!output.status.success());
    assert!(stderr.contains("PAYVIA_REQUIRE_MTLS must be true or false"));
}
