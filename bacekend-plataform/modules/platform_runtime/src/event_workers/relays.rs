use async_nats::jetstream;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use sqlx::PgPool;
use std::time::Duration;
use tokio::{sync::watch, time};

use platform_billing::infrastructure::outbox_relay as billing_outbox;
use platform_catalog_pricing::infrastructure::outbox_relay as catalog_outbox;
use platform_entitlements_quotas::infrastructure::outbox_relay as entitlements_outbox;
use platform_identity_access::infrastructure::outbox_relay as identity_outbox;
use platform_payments::infrastructure::outbox_relay::{
    self as payments_outbox, GatewayRequestSigningConfig,
};
use platform_tenant_registry::infrastructure::outbox_relay as tenant_outbox;

pub(super) async fn run_relays(
    pool: PgPool,
    jetstream: jetstream::Context,
    subject_prefix: String,
    gateway_request_signing_key: Option<String>,
    gateway_request_signing_key_id: Option<String>,
    mut shutdown: watch::Receiver<bool>,
) {
    let explicit_signing = build_explicit_signing_config(
        gateway_request_signing_key.as_deref(),
        gateway_request_signing_key_id.as_deref(),
    );
    let mut interval = time::interval(Duration::from_millis(500));
    loop {
        tokio::select! {
            _ = interval.tick() => {
                if let Err(error) = identity_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await {
                    tracing::error!(event.name = "outbox.relay.failed", component = "identity_access", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
                if let Err(error) = tenant_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await {
                    tracing::error!(event.name = "outbox.relay.failed", component = "tenant_registry", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
                if let Err(error) = catalog_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await {
                    tracing::error!(event.name = "outbox.relay.failed", component = "catalog_pricing", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
                if let Err(error) = entitlements_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await {
                    tracing::error!(event.name = "outbox.relay.failed", component = "entitlements_quotas", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
                if let Err(error) = billing_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await {
                    tracing::error!(event.name = "outbox.relay.failed", component = "platform_billing", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
                let payments_result = match &explicit_signing {
                    Some(config_result) => {
                        payments_outbox::relay_batch_with_signing_config(
                            &pool,
                            &jetstream,
                            &subject_prefix,
                            config_result,
                        )
                        .await
                    }
                    None => payments_outbox::relay_batch(&pool, &jetstream, &subject_prefix).await,
                };
                if let Err(error) = payments_result {
                    tracing::error!(event.name = "outbox.relay.failed", component = "payments", operation = "claim_or_mark_outbox", dependency = "postgresql", error_code = error.as_database_error().and_then(|cause| cause.code()).as_deref().unwrap_or("database_error"), error_category = "persistence", correlation_id = "unavailable", retryable = true);
                }
            }
            result = shutdown.changed() => if result.is_err() || *shutdown.borrow() { return; }
        }
    }
}

fn build_explicit_signing_config(
    encoded_key: Option<&str>,
    key_id: Option<&str>,
) -> Option<Result<GatewayRequestSigningConfig, &'static str>> {
    match (encoded_key, key_id) {
        (Some(encoded), Some(id)) => {
            let decoded = match STANDARD.decode(encoded.trim()) {
                Ok(bytes) => bytes,
                Err(_) => return Some(Err("gateway_request_signing_key_invalid")),
            };
            Some(GatewayRequestSigningConfig::new(decoded, id.to_owned()))
        }
        (Some(_), None) => Some(Err("gateway_request_signing_key_id_missing")),
        (None, Some(_)) => Some(Err("gateway_request_signing_key_missing")),
        (None, None) => None,
    }
}
