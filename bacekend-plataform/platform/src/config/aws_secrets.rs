//! Loads PostgreSQL, NATS, and Redis credentials from AWS Secrets Manager at startup.
//!
//! Passwords and constructed connection strings stay in memory only and are never
//! logged or written to disk.

use std::{env, fmt};

use aws_config::BehaviorVersion;
use aws_sdk_secretsmanager::Client;
use serde::Deserialize;

use super::ConfigError;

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

/// Optional mTLS file paths for PostgreSQL `sslmode=verify-full` connections.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TlsPaths {
    pub ca_bundle: String,
    pub cert: String,
    pub key: String,
}

impl TlsPaths {
    /// Reads `TLS_CA_BUNDLE`, `TLS_CERT`, and `TLS_KEY` from the environment if all are set.
    pub fn from_env() -> Result<Option<Self>, ConfigError> {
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
            (None, _, _) => Err(ConfigError::InvalidValue {
                variable: "TLS_CA_BUNDLE",
            }),
            (_, None, _) => Err(ConfigError::InvalidValue {
                variable: "TLS_CERT",
            }),
            (_, _, None) => Err(ConfigError::InvalidValue {
                variable: "TLS_KEY",
            }),
        }
    }
}

/// Fetches the PostgreSQL secret from AWS Secrets Manager and builds writer/reader URLs in memory.
pub async fn load_postgres_urls(secret_id: &str) -> Result<(String, Option<String>), ConfigError> {
    let secret_str = fetch_secret_string(secret_id, "POSTGRES_SECRET_ID").await?;
    let payload: PostgresSecretPayload =
        serde_json::from_str(&secret_str).map_err(|_| ConfigError::InvalidValue {
            variable: "POSTGRES_SECRET_ID",
        })?;
    if payload.username.trim().is_empty() || payload.password.is_empty() {
        return Err(ConfigError::InvalidValue {
            variable: "POSTGRES_SECRET_ID",
        });
    }

    let host = non_empty_env("POSTGRES_HOST")
        .or(payload.host)
        .filter(|value| !value.trim().is_empty())
        .ok_or(ConfigError::InvalidValue {
            variable: "POSTGRES_HOST",
        })?;
    let dbname = non_empty_env("POSTGRES_DBNAME")
        .or(payload.dbname)
        .filter(|value| !value.trim().is_empty())
        .ok_or(ConfigError::InvalidValue {
            variable: "POSTGRES_DBNAME",
        })?;
    let port_write = parse_port_env("POSTGRES_PORT_WRITE")?.or(payload.port_write).unwrap_or(5432);
    let port_read = parse_port_env("POSTGRES_PORT_READ")?.or(payload.port_read);
    let tls = TlsPaths::from_env()?;

    let writer_url = build_postgres_url(
        &host,
        port_write,
        &dbname,
        &payload.username,
        &payload.password,
        tls.as_ref(),
    )?;
    let reader_url = port_read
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

    Ok((writer_url, reader_url))
}

/// Redis connection URL built in memory from AWS Secrets Manager.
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

/// Fetches Redis ACL credentials from AWS Secrets Manager and builds a `rediss://` URL in memory.
///
/// Requires `REDIS_HOST` and optionally `REDIS_PORT` (defaults to 6379).
pub async fn load_redis_credentials(secret_id: &str) -> Result<RedisConnectionInfo, ConfigError> {
    let secret_str = fetch_secret_string(secret_id, "REDIS_SECRET_ID").await?;
    let payload: RedisSecretPayload =
        serde_json::from_str(&secret_str).map_err(|_| ConfigError::InvalidValue {
            variable: "REDIS_SECRET_ID",
        })?;
    if payload.username.trim().is_empty() || payload.password.is_empty() {
        return Err(ConfigError::InvalidValue {
            variable: "REDIS_SECRET_ID",
        });
    }
    let host = non_empty_env("REDIS_HOST").ok_or(ConfigError::InvalidValue {
        variable: "REDIS_HOST",
    })?;
    let port = parse_port_env("REDIS_PORT")?.unwrap_or(6379);

    let mut parsed =
        url::Url::parse(&format!("rediss://{host}:{port}")).map_err(|_| ConfigError::InvalidValue {
            variable: "REDIS_HOST",
        })?;
    parsed
        .set_username(&payload.username)
        .map_err(|()| ConfigError::InvalidValue {
            variable: "REDIS_SECRET_ID",
        })?;
    parsed
        .set_password(Some(&payload.password))
        .map_err(|()| ConfigError::InvalidValue {
            variable: "REDIS_SECRET_ID",
        })?;

    Ok(RedisConnectionInfo { url: parsed.into() })
}

/// Fetches the NATS ACL credentials from AWS Secrets Manager in memory.
pub async fn load_nats_credentials(secret_id: &str) -> Result<(String, String), ConfigError> {
    let secret_str = fetch_secret_string(secret_id, "NATS_SECRET_ID").await?;
    let payload: NatsSecretPayload =
        serde_json::from_str(&secret_str).map_err(|_| ConfigError::InvalidValue {
            variable: "NATS_SECRET_ID",
        })?;
    if payload.username.trim().is_empty() || payload.password.is_empty() {
        return Err(ConfigError::InvalidValue {
            variable: "NATS_SECRET_ID",
        });
    }
    Ok((payload.username, payload.password))
}

/// Builds a NATS URL from `NATS_HOST` and `NATS_PORT` without credentials.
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
) -> Result<String, ConfigError> {
    let mut parsed = url::Url::parse(&format!("postgres://{host}:{port}/{dbname}")).map_err(|_| {
        ConfigError::InvalidValue {
            variable: "POSTGRES_HOST",
        }
    })?;
    parsed
        .set_username(username)
        .map_err(|()| ConfigError::InvalidValue {
            variable: "POSTGRES_SECRET_ID",
        })?;
    parsed
        .set_password(Some(password))
        .map_err(|()| ConfigError::InvalidValue {
            variable: "POSTGRES_SECRET_ID",
        })?;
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

async fn fetch_secret_string(secret_id: &str, variable: &'static str) -> Result<String, ConfigError> {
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
                component = "platform_config",
                operation = "get_secret_value",
                dependency = "aws_secretsmanager",
                secret_id,
                error_code = "aws_secret_fetch_failed",
                error_category = "configuration",
                error_class = %error
            );
            ConfigError::InvalidValue { variable }
        })?;

    response
        .secret_string()
        .map(str::to_owned)
        .filter(|value| !value.is_empty())
        .ok_or(ConfigError::InvalidValue { variable })
}

fn non_empty_env(name: &str) -> Option<String> {
    env::var(name)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn parse_port_env(variable: &'static str) -> Result<Option<u16>, ConfigError> {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_postgres_url_with_mtls_and_special_password_chars() {
        let tls = TlsPaths {
            ca_bundle: "/etc/ensambria/credentials/app-principal/ca-bundle.crt".to_owned(),
            cert: "/etc/ensambria/credentials/app-principal/service.crt".to_owned(),
            key: "/etc/ensambria/credentials/app-principal/service.key".to_owned(),
        };
        let built = build_postgres_url(
            "postgres.tail4eafc5.ts.net",
            5432,
            "ruta_pay",
            "plataform_rt",
            "p@ss:/#?word!",
            Some(&tls),
        )
        .expect("url builds");

        let parsed = url::Url::parse(&built).expect("valid url");
        assert_eq!(parsed.host_str(), Some("postgres.tail4eafc5.ts.net"));
        assert_eq!(parsed.port(), Some(5432));
        assert_eq!(parsed.path(), "/ruta_pay");
        assert_eq!(parsed.username(), "plataform_rt");
        assert_eq!(parsed.password(), Some("p%40ss%3A%2F%23%3Fword!"));
        let params: Vec<_> = parsed.query_pairs().collect();
        assert!(params.iter().any(|(k, v)| k == "sslmode" && v == "verify-full"));
        assert!(params
            .iter()
            .any(|(k, v)| k == "sslrootcert"
                && v == "/etc/ensambria/credentials/app-principal/ca-bundle.crt"));
    }

    #[test]
    fn builds_nats_urls_for_tls_and_plain() {
        assert_eq!(
            build_nats_url("nats.tail4eafc5.ts.net", 4222, true),
            "tls://nats.tail4eafc5.ts.net:4222"
        );
        assert_eq!(
            build_nats_url("127.0.0.1", 4222, false),
            "nats://127.0.0.1:4222"
        );
    }
}
