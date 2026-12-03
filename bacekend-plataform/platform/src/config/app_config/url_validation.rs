use super::ConfigError;

pub(super) fn validate_database_url(value: &str) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        url.scheme() == "postgres"
            && url.host_str().is_some()
            && !url.username().is_empty()
            && url.password().is_some()
            && url.query_pairs().all(|(key, value)| {
                !matches!(key.as_ref(), "password" | "sslpassword")
                    && if matches!(key.as_ref(), "sslrootcert" | "sslcert" | "sslkey") {
                        value.len() <= 512
                    } else {
                        value.len() <= 32
                    }
            })
    })
}

pub(super) fn validate_production_database_url(value: &str) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        let parameters = url.query_pairs().collect::<Vec<_>>();
        ["sslmode", "sslrootcert", "sslcert", "sslkey"]
            .iter()
            .all(|required| {
                parameters
                    .iter()
                    .any(|(key, value)| key == required && !value.is_empty())
            })
            && parameters
                .iter()
                .any(|(key, value)| key == "sslmode" && value == "verify-full")
    })
}

pub(super) fn plaintext_database_url(value: &str) -> Result<String, ConfigError> {
    let mut url = url::Url::parse(value).map_err(|_| ConfigError::InvalidValue {
        variable: "PLATFORM_DATABASE_URL",
    })?;
    let parameters = url
        .query_pairs()
        .filter(|(key, _)| {
            !matches!(
                key.as_ref(),
                "sslmode" | "sslrootcert" | "sslcert" | "sslkey"
            )
        })
        .map(|(key, value)| (key.into_owned(), value.into_owned()))
        .collect::<Vec<_>>();
    url.set_query(None);
    {
        let mut query = url.query_pairs_mut();
        for (key, value) in parameters {
            query.append_pair(&key, &value);
        }
        query.append_pair("sslmode", "disable");
    }
    Ok(url.into())
}

pub(super) fn plaintext_service_url(
    value: &str,
    secure_scheme: &str,
    plaintext_scheme: &str,
    variable: &'static str,
) -> Result<String, ConfigError> {
    let mut url = url::Url::parse(value).map_err(|_| ConfigError::InvalidValue { variable })?;
    if url.scheme() == secure_scheme {
        url.set_scheme(plaintext_scheme)
            .map_err(|_| ConfigError::InvalidValue { variable })?;
    }
    Ok(url.into())
}

pub(super) fn validate_redis_url(value: &str) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        ["redis", "rediss"].contains(&url.scheme())
            && url.host_str().is_some()
            && url.password().is_some()
            && url.query().is_none()
            && url.fragment().is_none()
    })
}

pub(super) fn validate_nats_url(value: &str) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        ["nats", "tls"].contains(&url.scheme())
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none()
    })
}

pub(super) fn validate_otlp_endpoint(value: &str) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        ["http", "https"].contains(&url.scheme())
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none()
    })
}
