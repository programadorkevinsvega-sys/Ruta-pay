//! Loads PostgreSQL, NATS, and Redis credentials from AWS Secrets Manager at startup.
//!
//! Passwords and constructed connection strings stay in memory only and are never
//! logged or written to disk.

use std::{env, fmt};

use aws_config::BehaviorVersion;
use aws_sdk_secretsmanager::Client;
use serde::Deserialize;

#[derive(Deserialize)]
struct PostgresSecretPayload {
    username: String,
    password: String,
    host: Option<String>,
    port_write: Option<u16>,
    port_read: Option<u16>,
    dbname: Option<String>,
}

impl fmt::Debug for PostgresSecretPayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PostgresSecretPayload")
            .field("username", &self.username)
            .field("password", &"[REDACTED]")
            .field("host", &self.host)
            .field("dbname", &self.dbname)
            .finish()
    }
}

#[derive(Deserialize)]
struct NatsSecretPayload {
    username: String,
    password: String,
}

impl fmt::Debug for NatsSecretPayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NatsSecretPayload")
            .field("username", &self.username)
            .field("password", &"[REDACTED]")
            .finish()
    }
}

/// PostgreSQL connection strings built in memory from AWS Secrets Manager.
pub struct PostgresConnectionStrings {
    writer: String,
    reader: Option<String>,
}

impl PostgresConnectionStrings {
    /// Returns the primary (writer) connection string.
    pub fn writer(&self) -> &str {
        &self.writer
    }

    /// Returns the read-replica connection string when configured.
    pub fn reader(&self) -> Option<&str> {
        self.reader.as_deref()
    }
}

impl fmt::Debug for PostgresConnectionStrings {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PostgresConnectionStrings")
            .field("writer", &"[REDACTED]")
            .field("has_reader", &self.reader.is_some())
            .finish()
    }
}

/// Optional mTLS file paths for PostgreSQL `sslmode=verify-full` connections.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TlsPaths {
    pub ca_bundle: String,
    pub cert: String,
    pub key: String,
}

impl TlsPaths {
    /// Reads `TLS_CA_BUNDLE`, `TLS_CERT`, and `TLS_KEY` from the environment if all are set.
    pub fn from_env() -> Result<Option<Self>, Box<dyn std::error::Error>> {
        let ca = non_empty_env("TLS_CA_BUNDLE");
        let cert = non_empty_env("TLS_CERT");
        let key = non_empty_env("TLS_KEY");
        match (ca, cert, key) {
            (Some(ca_bundle), Some(cert), Some(key)) => Ok(Some(Self {
                ca_bundle,
                cert,
                key,
            })),
            (None, None, None) => Ok(None),
            _ => Err("TLS_CA_BUNDLE, TLS_CERT, and TLS_KEY must all be configured together".into()),
        }
    }
}

/// Loads PostgreSQL credentials from `POSTGRES_SECRET_ID` if configured and builds
/// writer/reader connection strings in memory.
pub async fn load_postgres_from_env(
) -> Result<Option<PostgresConnectionStrings>, Box<dyn std::error::Error>> {
    let Some(secret_id) = non_empty_env("POSTGRES_SECRET_ID") else {
        return Ok(None);
    };
    let secret_str = fetch_secret_string(&secret_id).await?;
    let payload: PostgresSecretPayload = serde_json::from_str(&secret_str)?;
    if payload.username.trim().is_empty() || payload.password.is_empty() {
        return Err("POSTGRES_SECRET_ID payload must include username and password".into());
    }
    let host = non_empty_env("POSTGRES_HOST")
        .or(payload.host)
        .filter(|value| !value.trim().is_empty())
        .ok_or("POSTGRES_HOST is required when POSTGRES_SECRET_ID is configured")?;
    let dbname = non_empty_env("POSTGRES_DBNAME")
        .or(payload.dbname)
        .filter(|value| !value.trim().is_empty())
        .ok_or("POSTGRES_DBNAME is required when POSTGRES_SECRET_ID is configured")?;
    let port_write = parse_port_env("POSTGRES_PORT_WRITE")?.or(payload.port_write).unwrap_or(5432);
    let port_read = parse_port_env("POSTGRES_PORT_READ")?.or(payload.port_read);
    let tls = TlsPaths::from_env()?;

    let writer = build_postgres_url(
        &host,
        port_write,
        &dbname,
        &payload.username,
        &payload.password,
        tls.as_ref(),
    )?;
    let reader = port_read
        .map(|port| {
            build_postgres_url(
                &host,
                port,
                &dbname,
                &payload.username,
                &payload.password,
                tls.as_ref(),
            )
        })
        .transpose()?;

    Ok(Some(PostgresConnectionStrings { writer, reader }))
}

/// Redis connection string and credentials loaded from `REDIS_SECRET_ID`.
pub struct RedisConnectionInfo {
    /// `rediss://username:password@host:port` — TLS scheme, credentials in memory only.
    pub url: String,
}

impl fmt::Debug for RedisConnectionInfo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RedisConnectionInfo")
            .field("url", &"[REDACTED]")
            .finish()
    }
}

#[derive(Deserialize)]
struct RedisSecretPayload {
    username: String,
    password: String,
}

impl fmt::Debug for RedisSecretPayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RedisSecretPayload")
            .field("username", &self.username)
            .field("password", &"[REDACTED]")
            .finish()
    }
}

/// Loads Redis credentials from `REDIS_SECRET_ID` and builds a `rediss://` URL in memory.
///
/// Requires `REDIS_HOST` and optionally `REDIS_PORT` (defaults to 6379).
/// Returns `None` when `REDIS_SECRET_ID` is not configured.
pub async fn load_redis_from_env(
) -> Result<Option<RedisConnectionInfo>, Box<dyn std::error::Error>> {
    let Some(secret_id) = non_empty_env("REDIS_SECRET_ID") else {
        return Ok(None);
    };
    let secret_str = fetch_secret_string(&secret_id).await?;
    let payload: RedisSecretPayload = serde_json::from_str(&secret_str)?;
    if payload.username.trim().is_empty() || payload.password.is_empty() {
        return Err("REDIS_SECRET_ID payload must include username and password".into());
    }
    let host = non_empty_env("REDIS_HOST")
        .ok_or("REDIS_HOST is required when REDIS_SECRET_ID is configured")?;
    let port = parse_port_env("REDIS_PORT")?.unwrap_or(6379);

    // Percent-encode username and password for the URL using the `url` crate.
    let mut parsed = url::Url::parse(&format!("rediss://{host}:{port}"))?;
    parsed
        .set_username(&payload.username)
        .map_err(|()| "invalid Redis username in secret")?;
    parsed
        .set_password(Some(&payload.password))
        .map_err(|()| "invalid Redis password in secret")?;

    // rediss:// activates TLS in the redis crate; mTLS is configured separately on the client.
    let url = parsed.into();
    Ok(Some(RedisConnectionInfo { url }))
}

/// Loads NATS URL and ACL credentials from `NATS_SECRET_ID` when configured, or falls
/// back to `GATEWAY_NATS_URL`, `GATEWAY_NATS_USER`, and `GATEWAY_NATS_PASSWORD`.
pub async fn load_nats_from_env(
    environment: &str,
    has_tls: bool,
    require_mtls: bool,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    if let Some(secret_id) = non_empty_env("NATS_SECRET_ID") {
        let secret_str = fetch_secret_string(&secret_id).await?;
        let payload: NatsSecretPayload = serde_json::from_str(&secret_str)?;
        if payload.username.trim().is_empty() || payload.password.is_empty() {
            return Err("NATS_SECRET_ID payload must include username and password".into());
        }
        let nats_url = match non_empty_env("NATS_HOST") {
            Some(host) => {
                let port = parse_port_env("NATS_PORT")?.unwrap_or(4222);
                build_nats_url(
                    &host,
                    port,
                    has_tls || require_mtls || environment == "production",
                )
            }
            None => env::var("GATEWAY_NATS_URL")
                .unwrap_or_else(|_| "nats://127.0.0.1:4222".to_owned()),
        };
        return Ok((nats_url, payload.username, payload.password));
    }

    let nats_url =
        env::var("GATEWAY_NATS_URL").unwrap_or_else(|_| "nats://127.0.0.1:4222".to_owned());
    let nats_user = env::var("GATEWAY_NATS_USER").unwrap_or_default();
    let nats_password = env::var("GATEWAY_NATS_PASSWORD").unwrap_or_default();
    Ok((nats_url, nats_user, nats_password))
}

/// Builds a NATS connection URL without credentials.
pub fn build_nats_url(host: &str, port: u16, use_tls: bool) -> String {
    let scheme = if use_tls { "tls" } else { "nats" };
    format!("{scheme}://{host}:{port}")
}

/// Builds a PostgreSQL connection URL in memory, percent-encoding username and password.
pub fn build_postgres_url(
    host: &str,
    port: u16,
    dbname: &str,
    username: &str,
    password: &str,
    tls: Option<&TlsPaths>,
) -> Result<String, Box<dyn std::error::Error>> {
    let mut parsed = url::Url::parse(&format!("postgres://{host}:{port}/{dbname}"))?;
    parsed
        .set_username(username)
        .map_err(|()| "invalid PostgreSQL username in secret")?;
    parsed
        .set_password(Some(password))
        .map_err(|()| "invalid PostgreSQL password in secret")?;
    if let Some(paths) = tls {
        parsed
            .query_pairs_mut()
            .append_pair("sslmode", "verify-full")
            .append_pair("sslrootcert", &paths.ca_bundle)
            .append_pair("sslcert", &paths.cert)
            .append_pair("sslkey", &paths.key);
    }
    Ok(parsed.into())
}

async fn fetch_secret_string(secret_id: &str) -> Result<String, Box<dyn std::error::Error>> {
    let aws_cfg = aws_config::defaults(BehaviorVersion::latest()).load().await;
    let client = Client::new(&aws_cfg);
    let response = client
        .get_secret_value()
        .secret_id(secret_id)
        .send()
        .await
        .map_err(|error| {
            tracing::error!(
                event.name = "service.configuration.secret_load_failed",
                component = "gateway_runtime",
                operation = "get_secret_value",
                dependency = "aws_secretsmanager",
                secret_id,
                error_code = "aws_secret_fetch_failed",
                error_category = "configuration",
                error_class = %error
            );
            format!("failed to load AWS secret {secret_id}")
        })?;
    let secret = response
        .secret_string()
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("AWS secret {secret_id} did not contain SecretString"))?;
    Ok(secret.to_owned())
}

fn non_empty_env(name: &str) -> Option<String> {
    env::var(name)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn parse_port_env(name: &str) -> Result<Option<u16>, Box<dyn std::error::Error>> {
    let Some(raw) = non_empty_env(name) else {
        return Ok(None);
    };
    let port = raw.parse::<u16>()?;
    if port == 0 {
        return Err(format!("{name} must be greater than zero").into());
    }
    Ok(Some(port))
}

/// Gateway application secrets (Wompi account credentials + HMAC keys + optional metrics token)
/// loaded from `GATEWAY_APP_SECRET_ID`.
#[derive(Clone)]
pub struct GatewayAppSecrets {
    pub wompi_accounts_json: String,
    pub event_signing_key: String,
    pub event_signing_key_id: String,
    pub platform_request_verify_key: String,
    pub platform_request_verify_key_id: String,
    pub metrics_token: Option<String>,
}

impl fmt::Debug for GatewayAppSecrets {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("GatewayAppSecrets")
            .field("wompi_accounts_json", &"[REDACTED]")
            .field("event_signing_key", &"[REDACTED]")
            .field("event_signing_key_id", &self.event_signing_key_id)
            .field("platform_request_verify_key", &"[REDACTED]")
            .field(
                "platform_request_verify_key_id",
                &self.platform_request_verify_key_id,
            )
            .field("has_metrics_token", &self.metrics_token.is_some())
            .finish()
    }
}

#[derive(Deserialize)]
struct GatewayAppSecretPayload {
    wompi_accounts: serde_json::Value,
    event_signing_key: String,
    event_signing_key_id: String,
    platform_request_verify_key: String,
    platform_request_verify_key_id: String,
    #[serde(default)]
    metrics_token: Option<String>,
}

/// Parses and validates the JSON payload stored under `GATEWAY_APP_SECRET_ID`.
pub fn parse_gateway_app_secrets(
    raw: &str,
) -> Result<GatewayAppSecrets, Box<dyn std::error::Error>> {
    let payload: GatewayAppSecretPayload = serde_json::from_str(raw)?;
    let wompi_accounts_json = match payload.wompi_accounts {
        serde_json::Value::String(s) => s,
        other @ serde_json::Value::Array(_) => serde_json::to_string(&other)?,
        _ => {
            return Err(
                "GATEWAY_APP_SECRET_ID wompi_accounts must be a JSON array or JSON string".into(),
            );
        }
    };
    if wompi_accounts_json.trim().is_empty()
        || payload.event_signing_key.trim().is_empty()
        || payload.event_signing_key_id.trim().is_empty()
        || payload.platform_request_verify_key.trim().is_empty()
        || payload.platform_request_verify_key_id.trim().is_empty()
    {
        return Err("GATEWAY_APP_SECRET_ID must include Wompi accounts and HMAC keys/IDs".into());
    }
    Ok(GatewayAppSecrets {
        wompi_accounts_json,
        event_signing_key: payload.event_signing_key.trim().to_owned(),
        event_signing_key_id: payload.event_signing_key_id.trim().to_owned(),
        platform_request_verify_key: payload.platform_request_verify_key.trim().to_owned(),
        platform_request_verify_key_id: payload.platform_request_verify_key_id.trim().to_owned(),
        metrics_token: payload
            .metrics_token
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty()),
    })
}

/// Loads gateway Wompi accounts, HMAC keys, and optional metrics token from
/// `GATEWAY_APP_SECRET_ID` when configured.
pub async fn load_gateway_app_secrets_from_env(
) -> Result<Option<GatewayAppSecrets>, Box<dyn std::error::Error>> {
    let Some(secret_id) = non_empty_env("GATEWAY_APP_SECRET_ID") else {
        return Ok(None);
    };
    let secret_str = fetch_secret_string(&secret_id).await?;
    Ok(Some(parse_gateway_app_secrets(&secret_str)?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_postgres_url_and_redacts_debug() {
        let tls = TlsPaths {
            ca_bundle: "/etc/ensambria/credentials/app-principal/ca-bundle.crt".to_owned(),
            cert: "/etc/ensambria/credentials/app-principal/service.crt".to_owned(),
            key: "/etc/ensambria/credentials/app-principal/service.key".to_owned(),
        };
        let writer = build_postgres_url(
            "postgres.tail4eafc5.ts.net",
            5432,
            "ruta_pay",
            "pasarela_rt",
            "secret#123",
            Some(&tls),
        )
        .expect("url builds");
        let parsed = url::Url::parse(&writer).expect("valid url");
        assert_eq!(parsed.password(), Some("secret%23123"));

        let conn = PostgresConnectionStrings {
            writer,
            reader: None,
        };
        let debug_text = format!("{conn:?}");
        assert!(!debug_text.contains("secret"));
        assert!(debug_text.contains("[REDACTED]"));
    }

    #[test]
    fn builds_nats_url_with_tls_when_enabled() {
        assert_eq!(
            build_nats_url("nats.tail4eafc5.ts.net", 4222, true),
            "tls://nats.tail4eafc5.ts.net:4222"
        );
    }

    #[test]
    fn parses_gateway_app_secrets_from_json_array_and_redacts_debug() {
        let parsed = parse_gateway_app_secrets(
            r#"{
                "wompi_accounts": [{"account_reference": "acc-1", "private_key": "prv_secret"}],
                "event_signing_key": "  gw-sign-key  ",
                "event_signing_key_id": "gw-v1",
                "platform_request_verify_key": "plat-verify-key",
                "platform_request_verify_key_id": "plat-v1",
                "metrics_token": "tok-123456"
            }"#,
        )
        .expect("valid gateway app secrets");
        assert!(parsed.wompi_accounts_json.contains("acc-1"));
        assert_eq!(parsed.event_signing_key, "gw-sign-key");
        assert_eq!(parsed.event_signing_key_id, "gw-v1");
        assert_eq!(parsed.platform_request_verify_key, "plat-verify-key");
        assert_eq!(parsed.platform_request_verify_key_id, "plat-v1");
        assert_eq!(parsed.metrics_token.as_deref(), Some("tok-123456"));

        let debug_text = format!("{parsed:?}");
        assert!(!debug_text.contains("prv_secret"));
        assert!(!debug_text.contains("gw-sign-key"));
        assert!(!debug_text.contains("plat-verify-key"));
        assert!(!debug_text.contains("tok-123456"));
        assert!(debug_text.contains("[REDACTED]"));
        assert!(debug_text.contains("gw-v1"));
    }

    #[test]
    fn rejects_gateway_app_secrets_with_invalid_payload() {
        let error = parse_gateway_app_secrets(
            r#"{
                "wompi_accounts": 123,
                "event_signing_key": "k",
                "event_signing_key_id": "id",
                "platform_request_verify_key": "k2",
                "platform_request_verify_key_id": "id2"
            }"#,
        )
        .expect_err("non-array wompi_accounts must fail");
        assert!(error.to_string().contains("wompi_accounts"));
    }
}
