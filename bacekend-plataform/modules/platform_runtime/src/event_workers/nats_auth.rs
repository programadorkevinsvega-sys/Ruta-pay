use std::{env, path::PathBuf};

use async_nats::ConnectOptions;

use super::NatsAuthentication;

pub(super) fn build_nats_options(
    authentication: NatsAuthentication,
) -> Result<ConnectOptions, &'static str> {
    let certificate_mapped = matches!(&authentication, NatsAuthentication::CertificateMapped);
    let environment = env::var("APP_ENV").unwrap_or_else(|_| "development".to_owned());
    let secure_environment = matches!(
        environment.to_ascii_lowercase().as_str(),
        "staging" | "production"
    );
    let mtls_required =
        env::var("PAYVIA_REQUIRE_MTLS").is_ok_and(|value| value.eq_ignore_ascii_case("true"));
    if secure_environment && !mtls_required {
        return Err("platform_nats_mtls_required_for_environment");
    }
    if environment.eq_ignore_ascii_case("production") && !certificate_mapped {
        return Err("platform_nats_certificate_identity_required");
    }
    let tls_enabled = mtls_required || certificate_mapped;
    let root = tls_enabled
        .then(|| env::var_os("NATS_TLS_ROOT_CA").or_else(|| env::var_os("TLS_CA_BUNDLE")))
        .flatten()
        .filter(|value| !value.is_empty());
    let certificate = tls_enabled
        .then(|| env::var_os("NATS_TLS_CLIENT_CERT").or_else(|| env::var_os("TLS_CERT")))
        .flatten()
        .filter(|value| !value.is_empty());
    let private_key = tls_enabled
        .then(|| env::var_os("NATS_TLS_CLIENT_KEY").or_else(|| env::var_os("TLS_KEY")))
        .flatten()
        .filter(|value| !value.is_empty());
    match (root, certificate, private_key, authentication) {
        (
            Some(root),
            Some(certificate),
            Some(private_key),
            NatsAuthentication::CertificateMapped,
        ) => Ok(ConnectOptions::new()
            .add_root_certificates(PathBuf::from(root))
            .add_client_certificate(PathBuf::from(certificate), PathBuf::from(private_key))
            .require_tls(true)),
        (
            Some(root),
            Some(certificate),
            Some(private_key),
            NatsAuthentication::UserPassword { username, password },
        ) => Ok(ConnectOptions::with_user_and_password(username, password)
            .add_root_certificates(PathBuf::from(root))
            .add_client_certificate(PathBuf::from(certificate), PathBuf::from(private_key))
            .require_tls(true)),
        (None, None, None, NatsAuthentication::UserPassword { username, password })
            if !tls_enabled =>
        {
            Ok(ConnectOptions::with_user_and_password(username, password))
        }
        (None, None, None, _) => Err("platform_nats_mtls_required"),
        _ => Err("platform_nats_mtls_configuration_incomplete"),
    }
}

pub(super) fn uses_certificate_identity(
    mapped_identity: bool,
    required: bool,
    username: &str,
    password: &str,
) -> bool {
    mapped_identity || (required && username.trim().is_empty() && password.is_empty())
}

#[cfg(test)]
mod tests {
    use super::uses_certificate_identity;

    #[test]
    fn certificate_identity_mode_respects_environment_and_credentials() {
        assert!(uses_certificate_identity(false, true, "", ""));
        assert!(uses_certificate_identity(false, true, "   ", ""));
        assert!(uses_certificate_identity(
            true,
            true,
            "production-user",
            "password"
        ));
        assert!(!uses_certificate_identity(
            false,
            true,
            "staging-user",
            "password"
        ));
        assert!(!uses_certificate_identity(
            false,
            false,
            "development-user",
            "password"
        ));
    }
}
