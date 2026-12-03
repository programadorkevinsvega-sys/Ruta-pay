use payvia_platform_core::config::AppConfig;
use std::{env, fs, time::Duration};

pub struct DatabasePools {
    pub writer: sqlx::PgPool,
    pub reader: sqlx::PgPool,
}

pub async fn connect_databases(config: &AppConfig) -> Result<DatabasePools, sqlx::Error> {
    let (writer_min, writer_max) = configured_pool_limits(
        "PLATFORM_DATABASE_MIN_CONNECTIONS",
        "PLATFORM_DATABASE_MAX_CONNECTIONS",
    );
    let writer = connect_pool(&config.database_url, writer_min, writer_max, "writer").await?;
    let read_url = config
        .database_read_url
        .as_deref()
        .unwrap_or(config.database_url.as_str());
    let shares_writer = read_url == config.database_url;
    let reader = if shares_writer {
        let fallback_reason = if config.database_read_url.is_some() {
            "read_database_url_matches_writer"
        } else {
            "read_database_url_missing"
        };
        tracing::warn!(
            event.name = "service.configuration.fallback",
            component = "platform_runtime",
            operation = "configure_database_pools",
            dependency = "postgresql_reader",
            error_code = fallback_reason,
            fallback = "postgresql_writer",
            retryable = false
        );
        writer.clone()
    } else {
        let (reader_min, reader_max) = configured_pool_limits(
            "PLATFORM_DATABASE_READ_MIN_CONNECTIONS",
            "PLATFORM_DATABASE_READ_MAX_CONNECTIONS",
        );
        connect_pool(read_url, reader_min, reader_max, "reader").await?
    };
    verify_replica(config, &reader, shares_writer).await?;
    Ok(DatabasePools { writer, reader })
}

async fn connect_pool(
    url: &str,
    min_connections: u32,
    max_connections: u32,
    role: &'static str,
) -> Result<sqlx::PgPool, sqlx::Error> {
    tracing::info!(
        event.name = "service.dependency.pool.configured",
        component = "platform_runtime",
        dependency = "postgresql",
        role,
        min_connections,
        max_connections
    );
    sqlx::postgres::PgPoolOptions::new()
        .min_connections(min_connections)
        .max_connections(max_connections)
        .acquire_timeout(Duration::from_secs(3))
        .connect(url)
        .await
        .inspect_err(|error| {
            tracing::error!(
                event.name = "service.startup.dependency.failed",
                component = "platform_runtime",
                operation = "connect_database",
                dependency = "postgresql",
                role,
                error_code = error
                    .as_database_error()
                    .and_then(|database| database.code())
                    .as_deref()
                    .unwrap_or("connection_failed"),
                error_category = "connectivity",
                retryable = true
            );
        })
}

async fn verify_replica(
    config: &AppConfig,
    reader: &sqlx::PgPool,
    shares_writer: bool,
) -> Result<(), sqlx::Error> {
    if shares_writer {
        if config.environment == "production" {
            return Err(sqlx::Error::Configuration(
                "production requires a distinct PostgreSQL read replica URL".into(),
            ));
        }
        return Ok(());
    }
    let in_recovery = sqlx::query_scalar::<_, bool>("SELECT pg_is_in_recovery()")
        .fetch_one(reader)
        .await
        .inspect_err(|error| {
            tracing::error!(
                event.name = "service.startup.dependency.failed",
                component = "platform_runtime",
                operation = "verify_database_replica",
                dependency = "postgresql",
                role = "reader",
                error_code = error
                    .as_database_error()
                    .and_then(|database| database.code())
                    .as_deref()
                    .unwrap_or("replica_probe_failed"),
                error_category = "connectivity",
                retryable = true
            );
        })?;
    tracing::info!(
        event.name = "service.dependency.replica.verified",
        component = "platform_runtime",
        dependency = "postgresql",
        role = "reader",
        in_recovery
    );
    if config.environment == "production" && !in_recovery {
        return Err(sqlx::Error::Configuration(
            "configured PostgreSQL read database is not a streaming replica".into(),
        ));
    }
    Ok(())
}

fn configured_pool_limits(min_variable: &str, max_variable: &str) -> (u32, u32) {
    let max = configured_connection_limit(max_variable, 8, 2, 64);
    let min = configured_connection_limit(min_variable, 2, 0, max);
    (min, max)
}

fn configured_connection_limit(name: &str, default: u32, minimum: u32, maximum: u32) -> u32 {
    match env::var(name) {
        Ok(value) => match value.parse::<u32>() {
            Ok(value) if (minimum..=maximum).contains(&value) => value,
            _ => {
                tracing::warn!(
                    event.name = "service.configuration.invalid",
                    component = "platform_runtime",
                    operation = "configure_database_pool",
                    error_code = "database_pool_connection_limit_invalid",
                    setting = name,
                    fallback = default.min(maximum).max(minimum)
                );
                default.min(maximum).max(minimum)
            }
        },
        Err(_) => default.min(maximum).max(minimum),
    }
}

pub async fn connect_redis(
    config: &AppConfig,
) -> Result<(redis::Client, redis::aio::ConnectionManager), Box<dyn std::error::Error>> {
    let redis_client = match (
        &config.redis_tls_root_ca,
        &config.redis_tls_client_cert,
        &config.redis_tls_client_key,
    ) {
        (Some(root_ca), Some(client_cert), Some(client_key)) => {
            let tls_certificates = redis::TlsCertificates {
                client_tls: Some(redis::ClientTlsConfig {
                    client_cert: read_redis_tls_file(
                        client_cert,
                        "PLATFORM_REDIS_TLS_CLIENT_CERT",
                    )?,
                    client_key: read_redis_tls_file(client_key, "PLATFORM_REDIS_TLS_CLIENT_KEY")?,
                }),
                root_cert: Some(read_redis_tls_file(root_ca, "PLATFORM_REDIS_TLS_ROOT_CA")?),
            };
            redis::Client::build_with_tls(config.redis_url.as_str(), tls_certificates).inspect_err(
                |error| {
                    tracing::error!(
                        event.name = "service.configuration.invalid",
                        component = "platform_runtime",
                        operation = "configure_redis_mtls",
                        dependency = "redis",
                        error_code = "redis_tls_identity_invalid",
                        error_category = "configuration",
                        error_class = ?error.kind(),
                        retryable = false
                    );
                },
            )?
        }
        (None, None, None) if config.environment != "production" && !config.require_mtls => {
            redis::Client::open(config.redis_url.as_str())?
        }
        _ => {
            return Err(
                std::io::Error::other("platform Redis mTLS configuration is incomplete").into(),
            );
        }
    };
    let redis_config = redis::aio::ConnectionManagerConfig::new()
        .set_min_delay(Duration::from_millis(100))
        .set_max_delay(Duration::from_secs(2))
        .set_number_of_retries(10)
        .set_connection_timeout(Some(Duration::from_secs(2)))
        .set_response_timeout(Some(Duration::from_secs(2)));
    let redis_manager =
        redis::aio::ConnectionManager::new_with_config(redis_client.clone(), redis_config)
            .await
            .inspect_err(|error| {
                tracing::error!(
                    event.name = "service.startup.dependency.failed",
                    component = "platform_runtime",
                    operation = "connect_redis",
                    dependency = "redis",
                    error_code = "redis_connect_failed",
                    error_category = "connectivity",
                    retryable = true,
                    error_class = ?error.kind()
                );
            })?;
    Ok((redis_client, redis_manager))
}

fn read_redis_tls_file(
    path: &std::path::Path,
    variable: &'static str,
) -> Result<Vec<u8>, std::io::Error> {
    fs::read(path).inspect_err(|error| {
        tracing::error!(
            event.name = "service.configuration.invalid",
            component = "platform_runtime",
            operation = "load_redis_mtls_identity",
            dependency = "redis",
            error_code = "redis_tls_file_unavailable",
            error_category = "configuration",
            variable,
            error_class = %error.kind(),
            retryable = false
        );
    })
}
