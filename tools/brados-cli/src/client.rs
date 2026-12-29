use crate::error::CliError;
use crate::telemetry::contract::HttpMethod;
use crate::telemetry::{origin_of, HttpSpan, Telemetry};
use crate::types::{ApiErrorResponse, ApiSuccess};
use url::Url;

const MAX_REDIRECTS: usize = 10;

/// HTTP client for the BradOS API.
#[derive(Debug)]
pub struct ApiClient {
    base_url: String,
    base_origin: Option<String>,
    appcheck_token: String,
    telemetry: Telemetry,
}

impl ApiClient {
    /// Create a new client from environment variables.
    ///
    /// - `BRADOS_APPCHECK_TOKEN` (required) — Firebase App Check debug token
    /// - `BRADOS_API_URL` (optional) — overrides the base URL entirely
    /// - `dev` flag — when true and no `BRADOS_API_URL`, uses `/api/dev`
    pub fn from_env_with_telemetry(dev: bool, telemetry: Telemetry) -> Result<Self, CliError> {
        let appcheck_token = std::env::var("BRADOS_APPCHECK_TOKEN")
            .map_err(|_| CliError::MissingConfig("BRADOS_APPCHECK_TOKEN".to_string()))?;

        let base_url = match std::env::var("BRADOS_API_URL") {
            Ok(url) => url,
            Err(_) => {
                let env_path = if dev { "dev" } else { "prod" };
                format!("https://brad-os.web.app/api/{env_path}")
            }
        };

        let base_origin = origin_of(&base_url);
        Ok(Self {
            base_url,
            base_origin,
            appcheck_token,
            telemetry,
        })
    }

    /// Build the full URL for a given path.
    pub fn url_for(&self, path: &str) -> String {
        format!("{}{}", self.base_url, path)
    }

    #[cfg(test)]
    pub(crate) fn new_for_tests(base_url: &str, appcheck_token: &str) -> Self {
        Self {
            base_url: base_url.to_string(),
            base_origin: origin_of(base_url),
            appcheck_token: appcheck_token.to_string(),
            telemetry: Telemetry::disabled(),
        }
    }

    fn timezone_offset() -> String {
        time::UtcOffset::current_local_offset()
            .map(|offset| offset.whole_minutes())
            .unwrap_or(0)
            .to_string()
    }

    /// Perform a GET request.
    pub fn get(&self, path: &str) -> Result<serde_json::Value, CliError> {
        self.execute_request(HttpMethod::Get, path, RequestBody::None, false)
    }

    /// Perform a POST request with no body.
    pub fn post_empty(&self, path: &str) -> Result<serde_json::Value, CliError> {
        self.execute_request(HttpMethod::Post, path, RequestBody::EmptyJson, false)
    }

    /// Perform a POST request with a JSON body.
    pub fn post_json(
        &self,
        path: &str,
        json_body: &serde_json::Value,
    ) -> Result<serde_json::Value, CliError> {
        self.execute_request(HttpMethod::Post, path, RequestBody::Json(json_body), true)
    }

    /// Perform a PUT request with a JSON body.
    pub fn put_json(
        &self,
        path: &str,
        json_body: &serde_json::Value,
    ) -> Result<serde_json::Value, CliError> {
        self.execute_request(HttpMethod::Put, path, RequestBody::Json(json_body), true)
    }

    /// Perform a DELETE request.
    pub fn delete(&self, path: &str) -> Result<serde_json::Value, CliError> {
        self.execute_request(HttpMethod::Delete, path, RequestBody::None, true)
    }

    fn execute_request(
        &self,
        method: HttpMethod,
        path: &str,
        body: RequestBody<'_>,
        include_timezone: bool,
    ) -> Result<serde_json::Value, CliError> {
        let initial_url = self.url_for(path);
        let span = self.telemetry.begin_http(method, &initial_url);
        let (status, result) =
            self.execute_with_redirects(method, initial_url, body, include_timezone, &span);
        let error = result.as_ref().err().map(CliError::telemetry_category);
        span.finish(status, error);
        result
    }

    fn execute_with_redirects(
        &self,
        mut method: HttpMethod,
        mut url: String,
        mut body: RequestBody<'_>,
        include_timezone: bool,
        span: &HttpSpan,
    ) -> (Option<u16>, Result<serde_json::Value, CliError>) {
        let mut redirect_count = 0_usize;
        loop {
            let mut headers: Vec<(&str, String)> = Vec::new();
            if include_timezone && method != HttpMethod::Get {
                headers.push(("x-timezone-offset", Self::timezone_offset()));
            }
            let same_origin = self
                .base_origin
                .as_deref()
                .is_some_and(|origin| origin_of(&url).as_deref() == Some(origin));
            if same_origin {
                headers.push(("x-firebase-appcheck", self.appcheck_token.clone()));
                if let Some(traceparent) = span.traceparent() {
                    headers.push(("traceparent", traceparent));
                }
                if let Some(tracestate) = span.tracestate() {
                    headers.push(("tracestate", tracestate));
                }
            }

            let response = match send_once(method, &url, &body, &headers) {
                Ok(response) => response,
                Err(error) => return (None, Err(CliError::Http(error.to_string()))),
            };
            let status = response.status();
            if matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308) {
                if redirect_count == MAX_REDIRECTS {
                    return (
                        Some(status.as_u16()),
                        Err(CliError::Http("too many redirects".to_string())),
                    );
                }
                redirect_count += 1;
                let location = response
                    .headers()
                    .get("location")
                    .and_then(|value| value.to_str().ok());
                let Some(location) = location else {
                    return (
                        Some(status.as_u16()),
                        Err(CliError::Http("no location header".to_string())),
                    );
                };
                let next_url = match Url::parse(&url).and_then(|base| base.join(location)) {
                    Ok(next_url) => next_url,
                    Err(_) => {
                        return (
                            Some(status.as_u16()),
                            Err(CliError::Http("invalid redirect location".to_string())),
                        );
                    }
                };
                if matches!(status.as_u16(), 307 | 308)
                    && matches!(body, RequestBody::Json(_) | RequestBody::EmptyJson)
                {
                    return (
                        Some(status.as_u16()),
                        Err(CliError::Http("redirect failed".to_string())),
                    );
                }
                if !matches!(status.as_u16(), 307 | 308) {
                    method = HttpMethod::Get;
                    body = RequestBody::None;
                }
                url = next_url.to_string();
                continue;
            }
            let result = decode_response(response);
            return (Some(status.as_u16()), result);
        }
    }
}

enum RequestBody<'a> {
    None,
    EmptyJson,
    Json(&'a serde_json::Value),
}

fn apply_headers<B>(
    mut builder: ureq::RequestBuilder<B>,
    headers: &[(&str, String)],
) -> ureq::RequestBuilder<B> {
    for (key, value) in headers {
        builder = builder.header(*key, value.as_str());
    }
    builder
}

fn send_once(
    method: HttpMethod,
    url: &str,
    body: &RequestBody<'_>,
    headers: &[(&str, String)],
) -> Result<ureq::http::Response<ureq::Body>, ureq::Error> {
    match method {
        HttpMethod::Get => apply_headers(no_redirect_builder(ureq::get(url)), headers).call(),
        HttpMethod::Delete => apply_headers(no_redirect_builder(ureq::delete(url)), headers).call(),
        HttpMethod::Post | HttpMethod::Put => {
            let raw = if method == HttpMethod::Post {
                ureq::post(url)
            } else {
                ureq::put(url)
            };
            let builder = apply_headers(no_redirect_builder(raw), headers);
            match body {
                RequestBody::Json(value) => {
                    builder.content_type("application/json").send_json(*value)
                }
                RequestBody::EmptyJson => builder.content_type("application/json").send_empty(),
                _ => builder.send_empty(),
            }
        }
    }
}

fn no_redirect_builder<B>(builder: ureq::RequestBuilder<B>) -> ureq::RequestBuilder<B> {
    builder
        .config()
        .http_status_as_error(false)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .build()
}

/// Preserve the API's actionable error, including when HTTP status is non-success.
fn decode_response(
    response: ureq::http::Response<ureq::Body>,
) -> Result<serde_json::Value, CliError> {
    let status = response.status();
    if status == ureq::http::StatusCode::NO_CONTENT {
        return Ok(serde_json::json!({"success": true, "data": null}));
    }
    let body = response
        .into_body()
        .read_json::<serde_json::Value>()
        .map_err(|error| {
            if status.is_success() {
                CliError::Deserialize(error.to_string())
            } else {
                CliError::Http(format!("http status: {status}"))
            }
        })?;
    check_api_error(&body)?;
    if !status.is_success() {
        return Err(CliError::Http(format!("http status: {status}")));
    }
    Ok(body)
}

/// Check if the API response indicates an error and return `CliError::Api` if so.
fn check_api_error(body: &serde_json::Value) -> Result<(), CliError> {
    if let Some(success) = body.get("success").and_then(|v| v.as_bool()) {
        if !success {
            if let Ok(err_resp) = serde_json::from_value::<ApiErrorResponse>(body.clone()) {
                return Err(CliError::Api {
                    code: err_resp.error.code,
                    message: err_resp.error.message,
                });
            }
        }
    }
    Ok(())
}

/// Helper to extract the `data` field from an `ApiSuccess` envelope.
pub fn extract_data<T: serde::de::DeserializeOwned>(
    body: serde_json::Value,
) -> Result<T, CliError> {
    let envelope: ApiSuccess<T> =
        serde_json::from_value(body).map_err(|e| CliError::Deserialize(e.to_string()))?;
    Ok(envelope.data)
}

#[cfg(test)]
mod tests {
    use super::*;

    static ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn every_http_method_preserves_api_errors_on_non_success_status() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        for method in ["GET", "POST_EMPTY", "POST", "PUT", "DELETE"] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let client = make_client(&format!("http://{}", listener.local_addr().unwrap()));
            let handle = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                // Drain headers and body before closing the TCP connection.
                use std::io::{BufRead, BufReader};
                let mut reader = BufReader::new(&stream);
                let mut content_length = 0;
                loop {
                    let mut line = String::new();
                    assert!(reader.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" {
                        break;
                    }
                    if let Some((name, value)) = line.split_once(':') {
                        if name.eq_ignore_ascii_case("content-length") {
                            content_length = value.trim().parse().unwrap();
                        }
                    }
                }
                reader.read_exact(&mut vec![0; content_length]).unwrap();
                let body = r#"{"success":false,"error":{"code":"INVALID_REQUEST","message":"Unsupported context field"}}"#;
                write!(
                    stream,
                    "HTTP/1.1 400 Bad Request\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                )
                .unwrap();
            });
            let error = match method {
                "GET" => client.get("/test"),
                "POST_EMPTY" => client.post_empty("/test"),
                "POST" => client.post_json("/test", &serde_json::json!({})),
                "PUT" => client.put_json("/test", &serde_json::json!({})),
                _ => client.delete("/test"),
            }
            .unwrap_err();
            handle.join().unwrap();
            assert!(
                matches!(error, CliError::Api { ref code, ref message }
                if code == "INVALID_REQUEST" && message == "Unsupported context field"),
                "{method}: {error}"
            );
        }
    }

    #[test]
    fn response_status_and_invalid_body_remain_errors() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        for (status, body, expected) in [
            (
                "409 Conflict",
                r#"{"success":false,"error":{"code":"CONFLICT","message":"Plan changed"}}"#,
                "API error",
            ),
            (
                "502 Bad Gateway",
                "<html>private upstream details</html>",
                "HTTP error: http status: 502",
            ),
            (
                "503 Unavailable",
                r#"{"message":"unavailable"}"#,
                "HTTP error: http status: 503",
            ),
            ("200 OK", "not json", "deserialization error"),
            (
                "200 OK",
                r#"{"success":true,"data":{"saved":true}}"#,
                "success",
            ),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let client = make_client(&format!("http://{}", listener.local_addr().unwrap()));
            let handle = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                let mut request = [0; 4096];
                stream.read(&mut request).unwrap();
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .unwrap();
            });
            let result = client.get("/test");
            handle.join().unwrap();
            if expected == "success" {
                assert_eq!(result.unwrap()["data"]["saved"], true);
            } else {
                let error = result.unwrap_err().to_string();
                assert!(error.contains(expected), "{error}");
                assert!(!error.contains("private upstream"));
            }
        }
    }

    /// Helper: create client with known values for URL testing.
    fn make_client(base_url: &str) -> ApiClient {
        ApiClient {
            base_url: base_url.to_string(),
            base_origin: origin_of(base_url),
            appcheck_token: "test-token".to_string(),
            telemetry: Telemetry::disabled(),
        }
    }

    #[test]
    fn url_for_builds_correct_path() {
        let client = make_client("https://brad-os.web.app/api/prod");
        assert_eq!(
            client.url_for("/mealplans/generate"),
            "https://brad-os.web.app/api/prod/mealplans/generate"
        );
    }

    #[test]
    fn dev_flag_produces_dev_url() {
        let _lock = ENV_LOCK.lock().unwrap();
        // Temporarily set the env var for the token
        std::env::set_var("BRADOS_APPCHECK_TOKEN", "test");
        std::env::remove_var("BRADOS_API_URL");
        let client = ApiClient::from_env_with_telemetry(true, Telemetry::disabled()).unwrap();
        assert!(client.base_url.ends_with("/api/dev"));
        std::env::remove_var("BRADOS_APPCHECK_TOKEN");
    }

    #[test]
    fn default_produces_prod_url() {
        let _lock = ENV_LOCK.lock().unwrap();
        std::env::set_var("BRADOS_APPCHECK_TOKEN", "test");
        std::env::remove_var("BRADOS_API_URL");
        let client = ApiClient::from_env_with_telemetry(false, Telemetry::disabled()).unwrap();
        assert!(client.base_url.ends_with("/api/prod"));
        std::env::remove_var("BRADOS_APPCHECK_TOKEN");
    }

    #[test]
    fn env_var_overrides_url() {
        let _lock = ENV_LOCK.lock().unwrap();
        std::env::set_var("BRADOS_APPCHECK_TOKEN", "test");
        std::env::set_var("BRADOS_API_URL", "http://localhost:5001/api");
        let client = ApiClient::from_env_with_telemetry(true, Telemetry::disabled()).unwrap();
        assert_eq!(client.base_url, "http://localhost:5001/api");
        std::env::remove_var("BRADOS_API_URL");
        std::env::remove_var("BRADOS_APPCHECK_TOKEN");
    }

    #[test]
    fn missing_token_returns_error() {
        let _lock = ENV_LOCK.lock().unwrap();
        std::env::remove_var("BRADOS_APPCHECK_TOKEN");
        let result = ApiClient::from_env_with_telemetry(false, Telemetry::disabled());
        assert!(result.is_err());
        match result.unwrap_err() {
            CliError::MissingConfig(var) => assert_eq!(var, "BRADOS_APPCHECK_TOKEN"),
            other => panic!("expected MissingConfig, got: {other}"),
        }
    }

    #[test]
    fn check_api_error_passes_success() {
        let body = serde_json::json!({"success": true, "data": {}});
        assert!(check_api_error(&body).is_ok());
    }

    #[test]
    fn check_api_error_catches_failure() {
        let body = serde_json::json!({
            "success": false,
            "error": {
                "code": "NOT_FOUND",
                "message": "not found"
            }
        });
        let err = check_api_error(&body).unwrap_err();
        match err {
            CliError::Api { code, message } => {
                assert_eq!(code, "NOT_FOUND");
                assert_eq!(message, "not found");
            }
            other => panic!("expected Api error, got: {other}"),
        }
    }

    #[test]
    fn extract_data_works() {
        let body = serde_json::json!({"success": true, "data": {"finalized": true}});
        let result: crate::types::FinalizeResult = extract_data(body).unwrap();
        assert!(result.finalized);
    }

    fn read_request(
        stream: &mut std::net::TcpStream,
    ) -> (String, String, std::collections::HashMap<String, String>) {
        use std::io::{BufRead, BufReader, Read};
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut request_line = String::new();
        reader.read_line(&mut request_line).unwrap();
        let mut parts = request_line.split_whitespace();
        let method = parts.next().unwrap_or_default().to_string();
        let path = parts.next().unwrap_or_default().to_string();
        let mut headers = std::collections::HashMap::new();
        let mut content_length = 0_usize;
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                let name = name.trim().to_ascii_lowercase();
                let value = value.trim().to_string();
                if name == "content-length" {
                    content_length = value.parse().unwrap_or(0);
                }
                headers.insert(name, value);
            }
        }
        if content_length > 0 {
            let mut body = vec![0_u8; content_length];
            reader.read_exact(&mut body).unwrap();
        }
        (method, path, headers)
    }

    fn spawn_responses(
        responses: Vec<(u16, Vec<(&'static str, &'static str)>, &'static str)>,
    ) -> (
        String,
        std::thread::JoinHandle<Vec<(String, String, std::collections::HashMap<String, String>)>>,
    ) {
        use std::io::Write;
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let handle = std::thread::spawn(move || {
            let mut requests = Vec::new();
            for (status, headers, body) in responses {
                let (mut stream, _) = listener.accept().unwrap();
                requests.push(read_request(&mut stream));
                let reason = match status {
                    200 => "OK",
                    302 => "Found",
                    303 => "See Other",
                    307 => "Temporary Redirect",
                    _ => "Status",
                };
                let mut response = format!(
                    "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n",
                    body.len()
                );
                for (name, value) in headers {
                    response.push_str(&format!("{name}: {value}\r\n"));
                }
                response.push_str("\r\n");
                response.push_str(body);
                stream.write_all(response.as_bytes()).unwrap();
            }
            requests
        });
        (format!("http://{address}"), handle)
    }

    #[test]
    fn redirects_are_bounded_validated_and_scoped_to_origin() {
        let (url, handle) = spawn_responses(vec![
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
            (302, vec![("Location", "/loop")], ""),
        ]);
        let client = make_client(&url);
        assert!(client
            .get("/loop")
            .unwrap_err()
            .to_string()
            .contains("too many redirects"));
        assert_eq!(handle.join().unwrap().len(), 11);

        let (url, handle) = spawn_responses(vec![(302, vec![], "")]);
        assert!(make_client(&url)
            .get("/x")
            .unwrap_err()
            .to_string()
            .contains("no location header"));
        handle.join().unwrap();

        let (url, handle) = spawn_responses(vec![(302, vec![("Location", "http://[bad")], "")]);
        assert!(make_client(&url)
            .get("/x")
            .unwrap_err()
            .to_string()
            .contains("invalid redirect location"));
        handle.join().unwrap();

        let (url, handle) = spawn_responses(vec![(307, vec![("Location", "/x")], "")]);
        assert!(make_client(&url)
            .post_json("/x", &serde_json::json!({}))
            .unwrap_err()
            .to_string()
            .contains("redirect failed"));
        handle.join().unwrap();
    }

    #[test]
    fn redirects_preserve_first_party_headers_and_convert_body_methods() {
        let config = crate::telemetry::config_from_lookup(false, |key| match key {
            "BRADOS_TELEMETRY_ENABLED" => Some("1".to_string()),
            "BRADOS_OTEL_BASE_URL" => Some("http://127.0.0.1:9".to_string()),
            "BRADOS_TELEMETRY_TRACESTATE" => Some("brados=qa-1,vendor=evil".to_string()),
            _ => None,
        })
        .unwrap();
        let telemetry = Telemetry::configured(config);
        let (url, handle) = spawn_responses(vec![
            (302, vec![("Location", "/final")], ""),
            (200, vec![], r#"{"success":true,"data":{"ok":true}}"#),
        ]);
        let client = ApiClient {
            base_url: url.clone(),
            base_origin: origin_of(&url),
            appcheck_token: "test-token".to_string(),
            telemetry: telemetry.clone(),
        };
        assert_eq!(client.get("/start").unwrap()["data"]["ok"], true);
        let requests = handle.join().unwrap();
        assert_eq!(requests.len(), 2);
        for (_, _, headers) in &requests {
            assert_eq!(
                headers.get("x-firebase-appcheck").map(String::as_str),
                Some("test-token")
            );
            assert_eq!(
                headers.get("tracestate").map(String::as_str),
                Some("brados=qa-1")
            );
        }
        assert_eq!(
            requests[0].2.get("traceparent"),
            requests[1].2.get("traceparent")
        );
        telemetry.finish();

        let (url, handle) = spawn_responses(vec![
            (303, vec![("Location", "/final")], ""),
            (200, vec![], r#"{"success":true,"data":{}}"#),
        ]);
        let client = make_client(&url);
        client
            .post_json("/start", &serde_json::json!({"name":"food"}))
            .unwrap();
        let requests = handle.join().unwrap();
        assert_eq!(requests[0].0, "POST");
        assert_eq!(requests[1].0, "GET");
    }

    #[test]
    fn network_failures_are_reported_as_http_errors() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        drop(listener);
        let error = make_client(&url).get("/test").unwrap_err();
        assert!(matches!(error, CliError::Http(_)));
        assert!(matches!(
            error.telemetry_category(),
            crate::telemetry::contract::ErrorCategory::Network
                | crate::telemetry::contract::ErrorCategory::Timeout
        ));
    }
}
