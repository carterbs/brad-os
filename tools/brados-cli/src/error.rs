use std::fmt;

/// All error types produced by the brados CLI.
#[derive(Debug)]
pub enum CliError {
    /// A required environment variable is missing.
    MissingConfig(String),
    /// An HTTP or network error occurred.
    Http(String),
    /// The API returned an error response.
    Api { code: String, message: String },
    /// Failed to parse JSON.
    Deserialize(String),
}

impl fmt::Display for CliError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CliError::MissingConfig(var) => {
                write!(f, "missing required environment variable: {var}")
            }
            CliError::Http(msg) => write!(f, "HTTP error: {msg}"),
            CliError::Api { code, message } => write!(f, "API error ({code}): {message}"),
            CliError::Deserialize(msg) => write!(f, "deserialization error: {msg}"),
        }
    }
}

impl CliError {
    pub fn telemetry_category(&self) -> crate::telemetry::contract::ErrorCategory {
        use crate::telemetry::contract::ErrorCategory as Category;
        match self {
            CliError::MissingConfig(_) => Category::Configuration,
            CliError::Http(message) => classify_http_error(message),
            CliError::Api { code, .. } => classify_api_code(code),
            CliError::Deserialize(_) => Category::Decoding,
        }
    }

    /// Return a JSON representation suitable for structured error output.
    pub fn to_json(&self) -> serde_json::Value {
        let (code, message) = match self {
            CliError::MissingConfig(var) => (
                "MISSING_CONFIG".to_string(),
                format!("missing required environment variable: {var}"),
            ),
            CliError::Http(msg) => ("HTTP_ERROR".to_string(), msg.clone()),
            CliError::Api { code, message } => (code.clone(), message.clone()),
            CliError::Deserialize(msg) => ("DESERIALIZE_ERROR".to_string(), msg.clone()),
        };
        serde_json::json!({
            "error": {
                "code": code,
                "message": message,
            }
        })
    }
}

fn classify_http_error(message: &str) -> crate::telemetry::contract::ErrorCategory {
    use crate::telemetry::contract::ErrorCategory as Category;
    let lower = message.to_ascii_lowercase();
    if lower.contains("timed out") || lower.contains("timeout") {
        return Category::Timeout;
    }
    if lower.contains("http status: 4") {
        return Category::Http4xx;
    }
    if lower.contains("http status: 5") {
        return Category::Http5xx;
    }
    if lower.contains("deserialize") || lower.contains("json") || lower.contains("decode") {
        return Category::Decoding;
    }
    Category::Network
}

fn classify_api_code(code: &str) -> crate::telemetry::contract::ErrorCategory {
    use crate::telemetry::contract::ErrorCategory as Category;
    let upper = code.to_ascii_uppercase();
    if upper.contains("AUTH") || upper.contains("FORBIDDEN") || upper.contains("UNAUTHORIZED") {
        return Category::Auth;
    }
    if upper.contains("NOT_FOUND") {
        return Category::NotFound;
    }
    if upper.contains("CONFLICT") {
        return Category::Conflict;
    }
    if upper.contains("VALID") || upper.contains("INVALID") || upper.contains("BAD_REQUEST") {
        return Category::Validation;
    }
    Category::Unknown
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_config_produces_valid_json() {
        let err = CliError::MissingConfig("BRADOS_APPCHECK_TOKEN".to_string());
        let json = err.to_json();
        let error_obj = json.get("error").expect("should have error key");
        assert_eq!(error_obj["code"], "MISSING_CONFIG");
        assert!(error_obj["message"]
            .as_str()
            .unwrap()
            .contains("BRADOS_APPCHECK_TOKEN"));
    }

    #[test]
    fn http_error_produces_valid_json() {
        let err = CliError::Http("connection refused".to_string());
        let json = err.to_json();
        let error_obj = json.get("error").expect("should have error key");
        assert_eq!(error_obj["code"], "HTTP_ERROR");
        assert_eq!(error_obj["message"], "connection refused");
    }

    #[test]
    fn api_error_produces_valid_json() {
        let err = CliError::Api {
            code: "NOT_FOUND".to_string(),
            message: "session not found".to_string(),
        };
        let json = err.to_json();
        let error_obj = json.get("error").expect("should have error key");
        assert_eq!(error_obj["code"], "NOT_FOUND");
        assert_eq!(error_obj["message"], "session not found");
    }

    #[test]
    fn deserialize_error_produces_valid_json() {
        let err = CliError::Deserialize("unexpected token".to_string());
        let json = err.to_json();
        let error_obj = json.get("error").expect("should have error key");
        assert_eq!(error_obj["code"], "DESERIALIZE_ERROR");
        assert_eq!(error_obj["message"], "unexpected token");
    }

    #[test]
    fn missing_config_display_includes_var_name() {
        let err = CliError::MissingConfig("MY_VAR".to_string());
        let msg = format!("{err}");
        assert!(msg.contains("MY_VAR"));
    }

    #[test]
    fn all_variants_produce_parseable_json() {
        let errors: Vec<CliError> = vec![
            CliError::MissingConfig("X".to_string()),
            CliError::Http("fail".to_string()),
            CliError::Api {
                code: "C".to_string(),
                message: "M".to_string(),
            },
            CliError::Deserialize("bad".to_string()),
        ];
        for err in &errors {
            let json = err.to_json();
            // Should be valid JSON — re-serialize to string and parse back
            let s = serde_json::to_string(&json).unwrap();
            let _parsed: serde_json::Value = serde_json::from_str(&s).unwrap();
        }
    }

    #[test]
    fn telemetry_categories_are_coarse_and_never_include_messages() {
        use crate::telemetry::contract::ErrorCategory as Category;
        assert_eq!(
            CliError::MissingConfig("X".into()).telemetry_category(),
            Category::Configuration
        );
        assert_eq!(
            CliError::Http("timed out".into()).telemetry_category(),
            Category::Timeout
        );
        assert_eq!(
            CliError::Http("http status: 404 Not Found".into()).telemetry_category(),
            Category::Http4xx
        );
        assert_eq!(
            CliError::Http("http status: 503 Service Unavailable".into()).telemetry_category(),
            Category::Http5xx
        );
        assert_eq!(
            CliError::Http("deserialize failed".into()).telemetry_category(),
            Category::Decoding
        );
        assert_eq!(
            CliError::Http("connection refused".into()).telemetry_category(),
            Category::Network
        );
        assert_eq!(
            CliError::Deserialize("bad json".into()).telemetry_category(),
            Category::Decoding
        );
        for (code, expected) in [
            ("UNAUTHORIZED", Category::Auth),
            ("FORBIDDEN", Category::Auth),
            ("NOT_FOUND", Category::NotFound),
            ("CONFLICT", Category::Conflict),
            ("INVALID_REQUEST", Category::Validation),
            ("UNKNOWN", Category::Unknown),
        ] {
            let error = CliError::Api {
                code: code.to_string(),
                message: "private message".to_string(),
            };
            assert_eq!(error.telemetry_category(), expected, "{code}");
        }
    }
}
