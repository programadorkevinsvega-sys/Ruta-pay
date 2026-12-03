use std::{env, net::SocketAddr, path::PathBuf, sync::Arc};

use async_nats::ConnectOptions;
use payvia_observability::telemetry::{TelemetryConfig, initialize};
use tokio::{net::TcpListener, sync::watch};

use bacekend_pasarela::{
    aws_secrets, metrics,
    reconciliation_worker::{self, ReconciliationWorkerConfig},
    webhooks::{GatewayWebhookState, load_account_registry, load_event_signing_key, router},
};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let environment = resolve_environment()?;
    let require_mtls = require_nats_mtls(&environment)?;
    let release =
        env::var("GATEWAY_VERSION").unwrap_or_else(|_| env!("CARGO_PKG_VERSION").to_owned());
    let otlp_endpoint = env::var("OTEL_EXPORTER_OTLP_ENDPOINT").ok();
    let sentry_dsn = env::var("GATEWAY_SENTRY_DSN").ok();
    let sentry_traces_sample_rate = env::var("SENTRY_TRACES_SAMPLE_RATE")
        .ok()
        .map(|value| value.parse::<f32>())
        .transpose()?;
    if sentry_traces_sample_rate
        .is_some_and(|rate| !rate.is_finite() || !(0.0..=1.0).contains(&rate))
    {
        return Err("SENTRY_TRACES_SAMPLE_RATE must be between 0 and 1".into());
    }
    let telemetry_runtime = initialize(&TelemetryConfig {
        service_name: "payvia-gateway",
        environment: &environment,
        release: &release,
        otlp_endpoint: otlp_endpoint.as_deref(),
        sentry_dsn: sentry_dsn.as_deref(),
        sentry_traces_sample_rate,
    })?;

    let address = env::var("GATEWAY_HTTP_ADDR")
        .unwrap_or_else(|_| "0.0.0.0:8081".to_owned())
        .parse::<SocketAddr>()?;
    let metrics_address = env::var("GATEWAY_METRICS_ADDR")
        .unwrap_or_else(|_| "127.0.0.1:9091".to_owned())
        .parse::<SocketAddr>()?;
    let app_secrets = aws_secrets::load_gateway_app_secrets_from_env().await?;
    let account_registry = env::var("GATEWAY_WOMPI_ACCOUNTS_JSON")
        .map_err(|_| "GATEWAY_WOMPI_ACCOUNTS_JSON is required")?;
    let env_metrics_token = env::var("PASARELA_METRICS_TOKEN")
        .ok()
        .filter(|value| !value.trim().is_empty());
    let (signing_key, signing_key_id, platform_request_key, platform_request_key_id, metrics_token) =
        match app_secrets {
            Some(secrets) => (
                secrets.event_signing_key,
                secrets.event_signing_key_id,
                secrets.platform_request_verify_key,
                secrets.platform_request_verify_key_id,
                env_metrics_token.or(secrets.metrics_token),
            ),
            None => (
                env::var("GATEWAY_EVENT_SIGNING_KEY")
                    .map_err(|_| "GATEWAY_EVENT_SIGNING_KEY is required")?,
                env::var("GATEWAY_EVENT_SIGNING_KEY_ID")
                    .map_err(|_| "GATEWAY_EVENT_SIGNING_KEY_ID is required")?,
                env::var("GATEWAY_PLATFORM_REQUEST_VERIFY_KEY")
                    .map_err(|_| "GATEWAY_PLATFORM_REQUEST_VERIFY_KEY is required")?,
                env::var("GATEWAY_PLATFORM_REQUEST_VERIFY_KEY_ID")
                    .map_err(|_| "GATEWAY_PLATFORM_REQUEST_VERIFY_KEY_ID is required")?,
                env_metrics_token,
            ),
        };
    if !metrics_address.ip().is_loopback()
        && metrics_token
            .as_deref()
            .is_none_or(|token| token.len() < 32)
    {
        return Err(
            "PASARELA_METRICS_TOKEN must contain at least 32 bytes when metrics are exposed".into(),
        );
    }
    let accounts = load_account_registry(&account_registry)?;
    let signing_key = load_event_signing_key(&signing_key)?;
    let platform_request_key = load_event_signing_key(&platform_request_key)?;
    let tls_paths = resolve_nats_tls_paths();
    let has_tls = tls_paths.0.is_some() && tls_paths.1.is_some() && tls_paths.2.is_some();

    if let Some(postgres_urls) = aws_secrets::load_postgres_from_env().await? {
        tracing::info!(
            event.name = "service.configuration.postgres_secret_loaded",
            component = "gateway_runtime",
            has_writer = !postgres_urls.writer().is_empty(),
            has_reader = postgres_urls.reader().is_some()
        );
    }

    let (configured_nats_url, nats_user, nats_password) =
        aws_secrets::load_nats_from_env(&environment, has_tls, require_mtls).await?;
    let tls_enabled = require_mtls || environment == "production";
    let nats_url = normalize_nats_url(&configured_nats_url, tls_enabled)?;
    let mapped_identity = environment == "production"
        || (tls_enabled && nats_user.trim().is_empty() && nats_password.is_empty());
    if nats_user.trim().is_empty() != nats_password.is_empty() {
        return Err("gateway NATS credentials must be configured together".into());
    }
    if !mapped_identity && (nats_user.trim().is_empty() || nats_password.len() < 32) {
        return Err("gateway NATS credentials are invalid".into());
    }

    let options = build_nats_options(
        nats_user,
        nats_password,
        tls_paths,
        tls_enabled,
        mapped_identity,
    )
    .map_err(|error_code| {
        tracing::error!(
            event.name = "service.configuration.invalid",
            component = "gateway_runtime",
            operation = "configure_nats_mtls",
            error_code,
            error_category = "configuration",
            retryable = false
        );
        std::io::Error::other(error_code)
    })?;
    let nats = options.connect(&nats_url).await.inspect_err(|error| {
        tracing::error!(
            event.name = "service.startup.dependency.failed",
            component = "gateway_runtime",
            operation = "connect_nats",
            dependency = "nats_jetstream",
            error_code = "nats_connect_failed",
            error_category = "connectivity",
            retryable = true,
            error_class = %error
        );
    })?;
    let jetstream = async_nats::jetstream::new(nats);
    let state =
        GatewayWebhookState::new(accounts, jetstream.clone(), &signing_key, signing_key_id)?;
    let worker_config = ReconciliationWorkerConfig {
        platform_request_key: Arc::from(platform_request_key),
        platform_request_key_id: Arc::from(platform_request_key_id),
    };
    let metrics_handle = metrics::install_recorder()?;
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let worker = tokio::spawn(reconciliation_worker::run(
        state.clone(),
        jetstream,
        worker_config,
        shutdown_rx.clone(),
    ));
    let metrics_listener = TcpListener::bind(metrics_address).await?;
    let metrics_task = tokio::spawn(metrics::serve(
        metrics_listener,
        metrics_handle,
        metrics_token,
        shutdown_rx.clone(),
    ));
    let listener = TcpListener::bind(address).await?;
    tracing::info!(
        event.name = "service.started",
        service = "payvia-gateway",
        http_addr = %listener.local_addr()?,
        provider = "wompi",
        callbacks = "enabled",
        reconciliation_worker = "enabled",
        metrics_addr = %metrics_address,
        environment = %environment,
        release = %release
    );
    let server_result = axum::serve(listener, router(state))
        .with_graceful_shutdown(wait_for_shutdown_signal())
        .await;
    let _ = shutdown_tx.send(true);
    worker.await?;
    metrics_task.await??;
    server_result?;
    telemetry_runtime.tracer_provider.shutdown()?;
    telemetry_runtime.logger_provider.shutdown()?;
    Ok(())
}

fn resolve_environment() -> Result<String, &'static str> {
    let configured = env::var_os("GATEWAY_ENV").or_else(|| env::var_os("APP_ENV"));
    let environment = configured
        .map(|value| {
            value
                .into_string()
                .map_err(|_| "gateway_environment_invalid")
        })
        .transpose()?
        .unwrap_or_else(|| "development".to_owned())
        .trim()
        .to_ascii_lowercase();
    match environment.as_str() {
        "development" | "test" | "staging" | "production" => Ok(environment),
        _ => Err("gateway_environment_invalid"),
    }
}

fn require_nats_mtls(environment: &str) -> Result<bool, &'static str> {
    let require_mtls = match env::var_os("PAYVIA_REQUIRE_MTLS") {
        Some(value) => {
            let value = value
                .into_string()
                .map_err(|_| "PAYVIA_REQUIRE_MTLS must be true or false")?;
            match value.trim().to_ascii_lowercase().as_str() {
                "true" => true,
                "false" => false,
                _ => return Err("PAYVIA_REQUIRE_MTLS must be true or false"),
            }
        }
        None => false,
    };
    if matches!(environment, "staging" | "production") && !require_mtls {
        return Err("PAYVIA_REQUIRE_MTLS must be true in staging and production");
    }
    Ok(require_mtls)
}

fn normalize_nats_url(value: &str, require_mtls: bool) -> Result<String, &'static str> {
    let (scheme, endpoint) = value
        .trim()
        .split_once("://")
        .ok_or("gateway_nats_url_invalid")?;
    if !matches!(scheme.to_ascii_lowercase().as_str(), "nats" | "tls")
        || endpoint.is_empty()
        || endpoint.chars().any(char::is_whitespace)
    {
        return Err("gateway_nats_url_invalid");
    }
    let scheme = if require_mtls || scheme.eq_ignore_ascii_case("tls") {
        "tls"
    } else {
        "nats"
    };
    Ok(format!("{scheme}://{endpoint}"))
}

fn build_nats_options(
    username: String,
    password: String,
    tls_paths: (Option<PathBuf>, Option<PathBuf>, Option<PathBuf>),
    tls_enabled: bool,
    mapped_identity: bool,
) -> Result<ConnectOptions, &'static str> {
    let (root, certificate, private_key) = tls_paths;
    match (root, certificate, private_key) {
        (Some(root), Some(certificate), Some(private_key)) if mapped_identity => {
            Ok(ConnectOptions::new()
                .add_root_certificates(root)
                .add_client_certificate(certificate, private_key)
                .require_tls(true))
        }
        (Some(root), Some(certificate), Some(private_key)) => {
            Ok(ConnectOptions::with_user_and_password(username, password)
                .add_root_certificates(root)
                .add_client_certificate(certificate, private_key)
                .require_tls(true))
        }
        (None, None, None) if !tls_enabled => {
            Ok(ConnectOptions::with_user_and_password(username, password))
        }
        (None, None, None) => Err("gateway_nats_mtls_required"),
        _ => Err("gateway_nats_mtls_configuration_incomplete"),
    }
}

fn resolve_nats_tls_paths() -> (Option<PathBuf>, Option<PathBuf>, Option<PathBuf>) {
    let root = env::var_os("NATS_TLS_ROOT_CA")
        .or_else(|| env::var_os("TLS_CA_BUNDLE"))
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    let certificate = env::var_os("NATS_TLS_CLIENT_CERT")
        .or_else(|| env::var_os("TLS_CERT"))
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    let private_key = env::var_os("NATS_TLS_CLIENT_KEY")
        .or_else(|| env::var_os("TLS_KEY"))
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    (root, certificate, private_key)
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut signal) => {
                signal.recv().await;
            }
            Err(error) => {
                tracing::error!(
                    event.name = "service.shutdown.signal_registration_failed",
                    component = "gateway_runtime",
                    signal = "SIGTERM",
                    error_code = %error
                );
                std::future::pending::<()>().await;
            }
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        result = tokio::signal::ctrl_c() => {
            if let Err(error) = result {
                tracing::error!(
                    event.name = "service.shutdown.signal_failed",
                    component = "gateway_runtime",
                    signal = "SIGINT",
                    error_code = %error
                );
            }
        }
        _ = terminate => {
            tracing::info!(
                event.name = "service.shutdown.signal_received",
                component = "gateway_runtime",
                signal = "SIGTERM"
            );
        }
    }
}
#[cfg(test)]
mod tests {
    use super::normalize_nats_url;

    #[test]
    fn normalizes_nats_url_scheme_to_match_mtls_configuration() {
        assert_eq!(
            normalize_nats_url("nats://localhost:4222", true),
            Ok("tls://localhost:4222".to_owned())
        );
        assert_eq!(
            normalize_nats_url("tls://localhost:4222", false),
            Ok("tls://localhost:4222".to_owned())
        );
        assert_eq!(
            normalize_nats_url("nats://localhost:4222", false),
            Ok("nats://localhost:4222".to_owned())
        );
    }

    #[test]
    fn rejects_invalid_nats_url_scheme() {
        assert_eq!(
            normalize_nats_url("http://localhost:4222", false),
            Err("gateway_nats_url_invalid")
        );
    }
}
