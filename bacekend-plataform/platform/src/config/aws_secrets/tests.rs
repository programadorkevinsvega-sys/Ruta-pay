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
    assert!(
        params
            .iter()
            .any(|(k, v)| k == "sslmode" && v == "verify-full")
    );
    assert!(params.iter().any(|(k, v)| k == "sslrootcert"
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

#[test]
fn parses_platform_app_secrets_and_redacts_debug() {
    let parsed = parse_platform_app_secrets(
        r#"{
            "gateway_request_signing_key": "  secret-signing-key-material  ",
            "gateway_request_signing_key_id": "plat-v1",
            "metrics_bearer_token": "tok-1234567890"
        }"#,
    )
    .expect("valid app secrets");
    assert_eq!(
        parsed.gateway_request_signing_key,
        "secret-signing-key-material"
    );
    assert_eq!(parsed.gateway_request_signing_key_id, "plat-v1");
    assert_eq!(
        parsed.metrics_bearer_token.as_deref(),
        Some("tok-1234567890")
    );
    let debug_text = format!("{parsed:?}");
    assert!(!debug_text.contains("secret-signing-key-material"));
    assert!(!debug_text.contains("tok-1234567890"));
    assert!(debug_text.contains("[REDACTED]"));
    assert!(debug_text.contains("plat-v1"));
}

#[test]
fn rejects_platform_app_secrets_with_missing_signing_key() {
    let error = parse_platform_app_secrets(
        r#"{"gateway_request_signing_key": "  ", "gateway_request_signing_key_id": "plat-v1"}"#,
    )
    .expect_err("blank signing key must fail");
    assert_eq!(
        error,
        ConfigError::InvalidValue {
            variable: "PLATFORM_APP_SECRET_ID"
        }
    );
}
