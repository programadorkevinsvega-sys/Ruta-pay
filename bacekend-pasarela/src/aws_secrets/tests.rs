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
fn parses_gateway_service_secrets_and_redacts_debug() {
    let parsed = parse_gateway_app_secrets(
        r#"{
            "event_signing_key": "  gw-sign-key  ",
            "event_signing_key_id": "gw-v1",
            "platform_request_verify_key": "plat-verify-key",
            "platform_request_verify_key_id": "plat-v1",
            "metrics_token": "tok-123456"
        }"#,
    )
    .expect("valid gateway service secrets");
    assert_eq!(parsed.event_signing_key, "gw-sign-key");
    assert_eq!(parsed.event_signing_key_id, "gw-v1");
    assert_eq!(parsed.platform_request_verify_key, "plat-verify-key");
    assert_eq!(parsed.platform_request_verify_key_id, "plat-v1");
    assert_eq!(parsed.metrics_token.as_deref(), Some("tok-123456"));

    let debug_text = format!("{parsed:?}");
    assert!(!debug_text.contains("gw-sign-key"));
    assert!(!debug_text.contains("plat-verify-key"));
    assert!(!debug_text.contains("tok-123456"));
    assert!(debug_text.contains("[REDACTED]"));
    assert!(debug_text.contains("gw-v1"));
}

#[test]
fn rejects_gateway_service_secrets_with_missing_keys() {
    let error = parse_gateway_app_secrets(
        r#"{
            "event_signing_key": "",
            "event_signing_key_id": "id",
            "platform_request_verify_key": "k2",
            "platform_request_verify_key_id": "id2"
        }"#,
    )
    .expect_err("missing service signing key must fail");
    assert!(error.to_string().contains("HMAC keys"));

    let error = parse_gateway_app_secrets(
        r#"{
            "wompi_accounts": [],
            "event_signing_key": "k",
            "event_signing_key_id": "id",
            "platform_request_verify_key": "k2",
            "platform_request_verify_key_id": "id2"
        }"#,
    )
    .expect_err("tenant account records are not accepted in service secrets");
    assert!(error.to_string().contains("unknown field"));
}
