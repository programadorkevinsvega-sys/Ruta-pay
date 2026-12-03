use async_nats::jetstream;
use platform_runtime::event_topology::EventTopology;
use sqlx::PgPool;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

pub struct TenantOutboxRecoveryContext<'a> {
    pub migration_pool: &'a PgPool,
    pub runtime_pool: &'a PgPool,
    pub recovery_jetstream: &'a jetstream::Context,
    pub failed_topology: &'a EventTopology,
    pub recovery_topology: &'a EventTopology,
    pub created_tenant_id: Uuid,
    pub captured_events: &'a Arc<Mutex<Vec<HashMap<String, String>>>>,
}

pub async fn verify(context: TenantOutboxRecoveryContext<'_>) {
    let TenantOutboxRecoveryContext {
        migration_pool,
        runtime_pool,
        recovery_jetstream,
        failed_topology,
        recovery_topology,
        created_tenant_id,
        captured_events,
    } = context;
    let existing_event_schedules: Vec<(Uuid, String)> = sqlx::query_as(
        "SELECT event_id,available_at::text FROM tenant_registry.outbox_events WHERE published_at IS NULL",
    )
    .fetch_all(migration_pool)
    .await
    .expect("existing tenant Outbox event schedules are queryable");
    sqlx::query(
        "UPDATE tenant_registry.outbox_events SET available_at=now()+interval '1 hour' WHERE published_at IS NULL",
    )
    .execute(migration_pool)
    .await
    .expect("existing tenant Outbox events are deferred for isolated retry acceptance");
    let failed_event_id = Uuid::new_v4();
    let failed_aggregate_id = Uuid::new_v4();
    let failed_correlation_id = "corr_jetstream_publish_retry";
    let failed_payload = serde_json::json!({"tenant_id": created_tenant_id});
    sqlx::query(
        "INSERT INTO tenant_registry.outbox_events (event_id,aggregate_id,aggregate_version,event_type,schema_version,audience,payload,correlation_id) VALUES ($1,$2,1,'tenant.registered',1,'tenant_and_platform',$3,$4)",
    )
    .bind(failed_event_id)
    .bind(failed_aggregate_id)
    .bind(&failed_payload)
    .bind(failed_correlation_id)
    .execute(migration_pool)
    .await
    .expect("synthetic Outbox event is inserted for the failure relay");
    let failed_delivery = platform_tenant_registry::infrastructure::outbox_relay::relay_batch(
        runtime_pool,
        recovery_jetstream,
        &failed_topology.subject_prefix,
    )
    .await
    .expect("tenant relay classifies and reschedules the restricted JetStream publish failure");
    assert_eq!(failed_delivery, 0);
    let failure_diagnostics = captured_events
        .lock()
        .expect("event capture lock")
        .iter()
        .find(|event| {
            event.get("event.name").is_some_and(|name| name == "outbox.publish.failed")
                && event
                    .get("event_id")
                    .is_some_and(|event_id| event_id.contains(&failed_event_id.to_string()))
        })
        .cloned()
        .expect("JetStream failure diagnostic includes the failed event");
    let jetstream_error_code = failure_diagnostics
        .get("error_code")
        .map(String::as_str)
        .expect("JetStream failure diagnostic includes an error code");
    assert!(matches!(
        jetstream_error_code,
        "jetstream_publish_unavailable" | "jetstream_ack_unavailable"
    ));
    assert_eq!(
        failure_diagnostics
            .get("correlation_id")
            .map(String::as_str),
        Some(failed_correlation_id)
    );
    assert_eq!(
        failure_diagnostics
            .get("error_category")
            .map(String::as_str),
        Some("dependency")
    );
    assert_eq!(
        failure_diagnostics
            .get("retryable")
            .map(String::as_str),
        Some("true")
    );
    let detailed_failure_diagnostic = captured_events
        .lock()
        .expect("event capture lock")
        .iter()
        .find(|event| {
            event
                .get("event.name")
                .is_some_and(|name| name == "outbox.jetstream.publish.failed")
                && event
                    .get("event_id")
                    .is_some_and(|event_id| event_id.contains(&failed_event_id.to_string()))
        })
        .cloned()
        .expect("JetStream publish diagnostic includes the failed event");
    assert_eq!(
        detailed_failure_diagnostic
            .get("error_code")
            .map(String::as_str),
        Some(jetstream_error_code)
    );
    assert_eq!(
        detailed_failure_diagnostic
            .get("correlation_id")
            .map(String::as_str),
        Some(failed_correlation_id)
    );
    assert!(
        detailed_failure_diagnostic
            .get("error_kind")
            .is_some_and(|kind| !kind.is_empty())
    );
    assert!(
        detailed_failure_diagnostic
            .get("subject")
            .is_some_and(|subject| subject.contains(&failed_topology.subject_prefix))
    );
    let deferred_event_state: (Option<String>, bool) = sqlx::query_as(
        "SELECT last_error_code,published_at IS NULL FROM tenant_registry.outbox_events WHERE event_id=$1",
    )
    .bind(failed_event_id)
    .fetch_one(migration_pool)
    .await
    .expect("deferred JetStream event state is queryable");
    assert_eq!(
        deferred_event_state.0.as_deref(),
        Some(jetstream_error_code)
    );
    assert!(deferred_event_state.1);

    sqlx::query(
        "UPDATE tenant_registry.outbox_events SET available_at=now() WHERE event_id=$1 AND published_at IS NULL",
    )
    .bind(failed_event_id)
    .execute(migration_pool)
    .await
    .expect("deferred event becomes eligible after JetStream recovery");
    let retry_deliveries = platform_tenant_registry::infrastructure::outbox_relay::relay_batch(
        runtime_pool,
        recovery_jetstream,
        &recovery_topology.subject_prefix,
    )
    .await
    .expect("tenant relay retries the durable event after JetStream recovery");
    assert_eq!(retry_deliveries, 1);
    let retried_jetstream_state: (bool, Option<String>) = sqlx::query_as(
        "SELECT published_at IS NOT NULL,last_error_code FROM tenant_registry.outbox_events WHERE event_id=$1",
    )
    .bind(failed_event_id)
    .fetch_one(migration_pool)
    .await
    .expect("successful JetStream retry state is queryable");
    assert!(retried_jetstream_state.0);
    assert!(retried_jetstream_state.1.is_none());
    for (event_id, available_at) in existing_event_schedules {
        sqlx::query(
            "UPDATE tenant_registry.outbox_events SET available_at=$2::timestamptz WHERE event_id=$1",
        )
        .bind(event_id)
        .bind(available_at)
        .execute(migration_pool)
        .await
        .expect("existing tenant Outbox event schedule is restored");
    }
}
