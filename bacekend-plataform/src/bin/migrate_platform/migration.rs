use super::{
    privileges::grant_runtime_privileges,
    validation::{configure_database_tls_mode, validate_database_targets},
};
use sqlx::postgres::PgPoolOptions;
use std::{env, time::Duration};

pub(super) async fn migrate() -> Result<(), &'static str> {
    let database_url = match env::var("PLATFORM_MIGRATION_DATABASE_URL")
        .ok()
        .filter(|value| !value.trim().is_empty())
    {
        Some(url) => url,
        None => match env::var("PLATFORM_MIGRATION_SECRET_ID")
            .ok()
            .filter(|value| !value.trim().is_empty())
        {
            Some(secret_id) => {
                payvia_platform_core::config::aws_secrets::load_migration_database_url(&secret_id)
                    .await
                    .map_err(|_| "platform_migration_database_url_missing")?
            }
            None => return Err("platform_migration_database_url_missing"),
        },
    };
    let runtime_database_url = match env::var("PLATFORM_DATABASE_URL")
        .ok()
        .filter(|value| !value.trim().is_empty())
    {
        Some(url) => url,
        None => match env::var("POSTGRES_SECRET_ID")
            .ok()
            .filter(|value| !value.trim().is_empty())
        {
            Some(secret_id) => {
                let (writer_url, _) =
                    payvia_platform_core::config::aws_secrets::load_postgres_urls(&secret_id)
                        .await
                        .map_err(|_| "platform_database_url_missing")?;
                writer_url
            }
            None => return Err("platform_database_url_missing"),
        },
    };
    let runtime_role = env::var("PLATFORM_RUNTIME_DB_ROLE")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .ok_or("platform_runtime_db_role_missing")?;
    let environment = env::var("APP_ENV")
        .unwrap_or_else(|_| "development".to_owned())
        .to_ascii_lowercase();
    if !["development", "test", "staging", "production"].contains(&environment.as_str()) {
        return Err("platform_migration_app_environment_invalid");
    }
    let require_mtls = match env::var("PAYVIA_REQUIRE_MTLS") {
        Ok(value) if value.eq_ignore_ascii_case("true") => true,
        Ok(value) if value.eq_ignore_ascii_case("false") => false,
        Ok(_) => return Err("platform_migration_mtls_flag_invalid"),
        Err(_) => false,
    };
    if matches!(environment.as_str(), "staging" | "production") && !require_mtls {
        return Err("platform_migration_mtls_required_for_environment");
    }
    let database_url = configure_database_tls_mode(&database_url, require_mtls)?;
    let runtime_database_url = configure_database_tls_mode(&runtime_database_url, require_mtls)?;
    validate_database_targets(&database_url, &runtime_database_url, &runtime_role)?;
    let pool = PgPoolOptions::new()
        .max_connections(2)
        .acquire_timeout(Duration::from_secs(5))
        .connect(&database_url)
        .await
        .map_err(|error| {
            tracing::error!(
                event.name = "database.migration.connection.failed",
                component = "platform_migrations",
                operation = "connect_database",
                dependency = "postgresql",
                sqlstate = error
                    .as_database_error()
                    .and_then(|database| database.code())
                    .as_deref()
                    .unwrap_or("connection_failed"),
                error_category = "connectivity",
                retryable = true
            );
            "postgresql_connection_failed"
        })?;
    platform_identity_access::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(
                event.name = "database.module_migration.failed",
                component = "identity_access",
                operation = "apply_migrations",
                dependency = "postgresql",
                error_class = %error,
                error_category = "persistence",
                retryable = false
            );
            "identity_access_migration_failed"
        })?;
    platform_tenant_registry::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(
                event.name = "database.module_migration.failed",
                component = "tenant_registry",
                operation = "apply_migrations",
                dependency = "postgresql",
                error_class = %error,
                error_category = "persistence",
                retryable = false
            );
            "tenant_registry_migration_failed"
        })?;
    platform_realtime::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(
                event.name = "database.module_migration.failed",
                component = "realtime",
                operation = "apply_migrations",
                dependency = "postgresql",
                error_class = %error,
                error_category = "persistence",
                retryable = false
            );
            "realtime_migration_failed"
        })?;
    platform_catalog_pricing::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(event.name="database.module_migration.failed", component="catalog_pricing", operation="apply_migrations", dependency="postgresql", error_class=%error, error_category="persistence", retryable=false);
            "catalog_pricing_migration_failed"
        })?;
    platform_entitlements_quotas::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(event.name="database.module_migration.failed", component="entitlements_quotas", operation="apply_migrations", dependency="postgresql", error_class=%error, error_category="persistence", retryable=false);
            "entitlements_quotas_migration_failed"
        })?;
    platform_payments::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(event.name="database.module_migration.failed", component="payments", operation="apply_migrations", dependency="postgresql", error_class=%error, error_category="persistence", retryable=false);
            "payments_migration_failed"
        })?;
    platform_billing::infrastructure::persistence::MIGRATOR
        .run(&pool)
        .await
        .map_err(|error| {
            tracing::error!(event.name="database.module_migration.failed", component="platform_billing", operation="apply_migrations", dependency="postgresql", error_class=%error, error_category="persistence", retryable=false);
            "platform_billing_migration_failed"
        })?;
    grant_runtime_privileges(&pool, &runtime_role).await?;
    pool.close().await;
    tracing::info!(
        event.name = "database.migrations.applied",
        component = "platform_migrations",
        operation = "apply_coordinated_migrations",
        result = "success"
    );
    Ok(())
}
