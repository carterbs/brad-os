use super::{BuildLookup, GroupLookup, TestFlightProvider, WriteOutcome, WriteState};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const API: &str = "https://api.appstoreconnect.apple.com";

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TestFlightConfig {
    pub bundle_id: String,
    pub version: String,
    pub initial_build_number: u64,
    pub internal_group: String,
    pub app_id: String,
    pub group_id: String,
    pub tester_id: String,
    pub key_id: String,
    pub issuer_id: String,
    pub private_key_path: PathBuf,
}

impl TestFlightConfig {
    pub fn validate(&self) -> Result<(), String> {
        let expected_key_file = format!("AuthKey_{}.p8", self.key_id);
        if !self
            .bundle_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-')
            || self.bundle_id.is_empty()
            || !self
                .version
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.')
            || self.version.is_empty()
            || self.initial_build_number == 0
            || [&self.app_id, &self.group_id, &self.tester_id]
                .iter()
                .any(|id| {
                    id.is_empty() || !id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
                })
            || self.internal_group.trim().is_empty()
            || self.internal_group.chars().any(char::is_control)
            || self.key_id.is_empty()
            || !self.key_id.bytes().all(|byte| byte.is_ascii_alphanumeric())
            || self.issuer_id.is_empty()
            || self.key_id.chars().any(char::is_control)
            || self.issuer_id.chars().any(char::is_control)
            || !self.private_key_path.is_file()
            || self
                .private_key_path
                .file_name()
                .and_then(|name| name.to_str())
                != Some(expected_key_file.as_str())
            || self
                .private_key_path
                .parent()
                .and_then(|path| path.to_str())
                .is_none()
        {
            return Err("TestFlight requires a local App Store Connect key, app and existing internal group".into());
        }
        Ok(())
    }
}

trait AscTransport {
    fn token(&self, config: &TestFlightConfig) -> Result<String, String>;
    fn request(
        &self,
        token: &str,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> Result<(u16, Value), String>;
    fn upload(&self, config: &TestFlightConfig, ipa_path: &Path) -> WriteOutcome<()>;
}

struct SystemTransport {
    openssl: PathBuf,
    curl: PathBuf,
    xcrun: PathBuf,
    upload_timeout: Duration,
}

impl Default for SystemTransport {
    fn default() -> Self {
        Self {
            openssl: "openssl".into(),
            curl: "curl".into(),
            xcrun: "xcrun".into(),
            upload_timeout: Duration::from_secs(900),
        }
    }
}

impl AscTransport for SystemTransport {
    fn token(&self, config: &TestFlightConfig) -> Result<String, String> {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "local clock is invalid".to_owned())?
            .as_secs();
        let header = URL_SAFE_NO_PAD.encode(
            serde_json::to_vec(&json!({"alg":"ES256", "kid":config.key_id, "typ":"JWT"}))
                .map_err(|_| "could not encode App Store Connect token".to_owned())?,
        );
        let payload = URL_SAFE_NO_PAD.encode(
            serde_json::to_vec(&json!({
                "iss": config.issuer_id,
                "iat": now,
                "exp": now + 900,
                "aud": "appstoreconnect-v1"
            }))
            .map_err(|_| "could not encode App Store Connect token".to_owned())?,
        );
        let unsigned = format!("{header}.{payload}");
        let mut child = Command::new(&self.openssl)
            .args([
                "dgst",
                "-sha256",
                "-sign",
                config.private_key_path.to_str().ok_or("invalid key path")?,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| {
                "OpenSSL is required for local App Store Connect authentication".to_owned()
            })?;
        use std::io::Write;
        child
            .stdin
            .take()
            .ok_or("could not sign App Store Connect token")?
            .write_all(unsigned.as_bytes())
            .map_err(|_| "could not sign App Store Connect token")?;
        let output = child
            .wait_with_output()
            .map_err(|_| "could not sign App Store Connect token")?;
        if !output.status.success() {
            return Err("local App Store Connect key could not sign a token".into());
        }
        let signature = der_ecdsa_to_jose(&output.stdout)?;
        Ok(format!("{unsigned}.{}", URL_SAFE_NO_PAD.encode(signature)))
    }

    fn request(
        &self,
        token: &str,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> Result<(u16, Value), String> {
        let auth_line = serde_json::to_string(&format!("Authorization: Bearer {token}"))
            .map_err(|_| "could not encode App Store Connect authorization".to_owned())?;
        let config = format!(
            "url = \"{API}{path}\"\nrequest = \"{method}\"\nheader = {auth_line}\nheader = \"Accept: application/json\"\n"
        );
        let mut command = Command::new(&self.curl);
        command
            .args([
                "--disable",
                "--silent",
                "--show-error",
                "--max-time",
                "45",
                "--proto",
                "=https",
                "--tlsv1.2",
                "--config",
                "-",
                "--write-out",
                "\n%{http_code}",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(body) = body {
            let body = serde_json::to_string(body)
                .map_err(|_| "could not encode App Store Connect request".to_owned())?;
            command.args([
                "--header",
                "Content-Type: application/json",
                "--data-binary",
                &body,
            ]);
        }
        let mut child = command
            .spawn()
            .map_err(|_| "curl is required for App Store Connect requests".to_owned())?;
        use std::io::Write;
        child
            .stdin
            .take()
            .ok_or("could not authenticate App Store Connect request")?
            .write_all(config.as_bytes())
            .map_err(|_| "could not authenticate App Store Connect request")?;
        let output = child
            .wait_with_output()
            .map_err(|_| "App Store Connect request failed")?;
        if !output.status.success() {
            return Err("App Store Connect request failed".into());
        }
        let text = std::str::from_utf8(&output.stdout)
            .map_err(|_| "App Store Connect returned invalid data".to_owned())?;
        let (payload, status) = text
            .rsplit_once('\n')
            .ok_or("App Store Connect omitted its response status")?;
        let status = status
            .parse::<u16>()
            .map_err(|_| "App Store Connect returned an invalid status")?;
        let value = if payload.is_empty() {
            Value::Null
        } else {
            serde_json::from_str(payload)
                .map_err(|_| "App Store Connect returned invalid JSON".to_owned())?
        };
        Ok((status, value))
    }

    fn upload(&self, config: &TestFlightConfig, ipa_path: &Path) -> WriteOutcome<()> {
        let api_key = config.key_id.as_str();
        let issuer = config.issuer_id.as_str();
        let file = match ipa_path.to_str() {
            Some(path) => path,
            None => return WriteOutcome::NotSent,
        };
        let Some(key) = config.private_key_path.to_str() else {
            return WriteOutcome::NotSent;
        };
        let mut child = match Command::new(&self.xcrun)
            .args([
                "altool",
                "--upload-app",
                "-f",
                file,
                "--api-key",
                api_key,
                "--api-issuer",
                issuer,
                "--p8-file-path",
                key,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(_) => return WriteOutcome::NotSent,
        };
        let deadline = std::time::Instant::now() + self.upload_timeout;
        loop {
            match child.try_wait() {
                Ok(Some(status)) if status.success() => return WriteOutcome::Accepted(()),
                Ok(Some(_)) => return WriteOutcome::Uncertain,
                Ok(None) if std::time::Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(100));
                }
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return WriteOutcome::Uncertain;
                }
            }
        }
    }
}

struct AppStoreConnect {
    config: TestFlightConfig,
    transport: Box<dyn AscTransport>,
}

impl AppStoreConnect {
    fn new(config: TestFlightConfig) -> Self {
        Self {
            config,
            transport: Box::new(SystemTransport::default()),
        }
    }

    #[cfg(test)]
    fn with_transport(config: TestFlightConfig, transport: impl AscTransport + 'static) -> Self {
        Self {
            config,
            transport: Box::new(transport),
        }
    }

    fn request(
        &self,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> Result<(u16, Value), String> {
        if !matches!(method, "GET" | "POST")
            || !path.starts_with("/v1/")
            || path.contains("..")
            || path.chars().any(char::is_control)
        {
            return Err("invalid App Store Connect request".into());
        }
        let token = self.transport.token(&self.config)?;
        self.transport.request(&token, method, path, body)
    }

    fn pages(&self, first: &str) -> Result<Vec<Value>, String> {
        let mut path = first.to_owned();
        let mut rows = Vec::new();
        for _ in 0..10 {
            let (status, page) = self.request("GET", &path, None)?;
            if !(200..300).contains(&status) {
                return Err("App Store Connect list evidence is unavailable".into());
            }
            let current = page["data"]
                .as_array()
                .ok_or("App Store Connect list is incomplete")?;
            rows.extend(current.iter().cloned());
            match page.pointer("/links/next").and_then(Value::as_str) {
                Some(next) => {
                    let prefix = format!("{API}/");
                    let Some(next_path) = next.strip_prefix(&prefix) else {
                        return Err("App Store Connect returned an untrusted pagination URL".into());
                    };
                    path = format!("/{next_path}");
                }
                None => return Ok(rows),
            }
        }
        Err("App Store Connect pagination exceeded the safety bound".into())
    }

    fn app_id(&self) -> Result<String, String> {
        let rows = self.pages(&format!(
            "/v1/apps?filter%5BbundleId%5D={}&limit=200&fields%5Bapps%5D=bundleId",
            encode(&self.config.bundle_id)
        ))?;
        let matches = rows
            .iter()
            .filter(|row| {
                row.pointer("/attributes/bundleId").and_then(Value::as_str)
                    == Some(&self.config.bundle_id)
            })
            .collect::<Vec<_>>();
        if matches.len() != 1 {
            return Err("App Store Connect app identity is missing or ambiguous".into());
        }
        let id = data_id(matches[0], "apps")?;
        if id != self.config.app_id {
            return Err("App Store Connect app ID changed".into());
        }
        Ok(id)
    }

    fn internal_group_id(&self, app: &str, group_name: &str) -> Result<String, String> {
        let rows = self.pages(&format!(
            "/v1/apps/{app}/betaGroups?limit=200&fields%5BbetaGroups%5D=name,isInternalGroup,publicLinkEnabled,publicLinkId,publicLink,hasAccessToAllBuilds"
        ))?;
        let matches = rows
            .iter()
            .filter(|row| {
                row.pointer("/attributes/name").and_then(Value::as_str) == Some(group_name)
            })
            .collect::<Vec<_>>();
        let [group] = matches.as_slice() else {
            return Err("missing or ambiguous TestFlight group".into());
        };
        let id = data_id(group, "betaGroups")?;
        let a = &group["attributes"];
        // Apple returns explicit nulls for unused public links on internal groups.
        // A missing attribute is not evidence. Require all three link fields,
        // the immutable destination IDs, explicit assignment and exact membership.
        if id != self.config.group_id
            || group_name != self.config.internal_group
            || a["isInternalGroup"] != true
            || a["hasAccessToAllBuilds"] != false
            || !matches!(
                a.get("publicLinkEnabled"),
                Some(Value::Bool(false) | Value::Null)
            )
            || a.get("publicLinkId") != Some(&Value::Null)
            || a.get("publicLink") != Some(&Value::Null)
            || rows
                .iter()
                .any(|row| row["attributes"]["hasAccessToAllBuilds"] != false)
        {
            return Err(
                "expected the pinned private internal group with explicit distribution".into(),
            );
        }
        let testers = self.pages(&format!(
            "/v1/betaGroups/{id}/relationships/betaTesters?limit=200"
        ))?;
        if testers.len() != 1 || data_id(&testers[0], "betaTesters")? != self.config.tester_id {
            return Err("internal TestFlight tester membership changed".into());
        }
        Ok(id)
    }

    fn version_id(&self, app: &str) -> Result<Option<String>, String> {
        let rows = self.pages(&format!(
            "/v1/apps/{app}/preReleaseVersions?limit=200&fields%5BpreReleaseVersions%5D=version,platform"
        ))?;
        let matches = rows
            .iter()
            .filter(|row| {
                row.pointer("/attributes/version").and_then(Value::as_str)
                    == Some(&self.config.version)
                    && row.pointer("/attributes/platform").and_then(Value::as_str) == Some("IOS")
            })
            .collect::<Vec<_>>();
        if matches.len() > 1 {
            return Err("App Store Connect pre-release version is ambiguous".into());
        }
        matches
            .first()
            .map(|row| data_id(row, "preReleaseVersions"))
            .transpose()
    }

    fn builds(&self, version_id: &str) -> Result<Vec<Value>, String> {
        self.pages(&format!(
            "/v1/preReleaseVersions/{version_id}/builds?limit=200&fields%5Bbuilds%5D=version,processingState,expired,betaGroups"
        ))
    }

    fn find_build_row(&self, version: &str, number: &str) -> Result<Option<Value>, String> {
        let app = self.app_id()?;
        let Some(version_id) = self.version_id(&app)? else {
            return Ok(None);
        };
        let rows = self.builds(&version_id)?;
        let matches = rows
            .into_iter()
            .filter(|row| {
                row.pointer("/attributes/version").and_then(Value::as_str) == Some(number)
            })
            .collect::<Vec<_>>();
        if matches.len() > 1 {
            return Err("App Store Connect returned duplicate build identities".into());
        }
        let _ = version;
        Ok(matches.into_iter().next())
    }

    fn testing(&self, build: &str) -> Result<bool, String> {
        let (status,body)=self.request("GET",&format!("/v1/builds/{build}/buildBetaDetail?fields%5BbuildBetaDetails%5D=internalBuildState"),None)?;
        if status != 200 || body["data"]["type"] != "buildBetaDetails" {
            return Err("missing internal TestFlight status".into());
        }
        match body["data"]["attributes"]["internalBuildState"].as_str() {
            Some("IN_BETA_TESTING") => Ok(true),
            Some("READY_FOR_BETA_TESTING" | "PROCESSING" | "IN_EXPORT_COMPLIANCE_REVIEW") => {
                Ok(false)
            }
            Some("MISSING_EXPORT_COMPLIANCE") => {
                Err("Apple requires export compliance before internal testing".into())
            }
            _ => Err("Apple has not confirmed availability for internal testing".into()),
        }
    }

    fn group_contains(&self, group_id: &str, build_id: &str) -> Result<bool, String> {
        let rows = self.pages(&format!(
            "/v1/betaGroups/{group_id}/relationships/builds?limit=200"
        ))?;
        Ok(rows
            .iter()
            .any(|row| row["type"] == "builds" && row["id"].as_str() == Some(build_id)))
    }
}

fn data_id(value: &Value, expected_type: &str) -> Result<String, String> {
    if value["type"] != expected_type {
        return Err("App Store Connect returned an unexpected resource type".into());
    }
    value["id"]
        .as_str()
        .filter(|id| !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'))
        .map(str::to_owned)
        .ok_or("App Store Connect returned an invalid resource ID".into())
}

fn encode(value: &str) -> String {
    let mut result = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            result.push(char::from(byte));
        } else {
            result.push_str(&format!("%{byte:02X}"));
        }
    }
    result
}

fn der_ecdsa_to_jose(der: &[u8]) -> Result<[u8; 64], String> {
    if der.len() < 8 || der[0] != 0x30 || der[1] as usize != der.len() - 2 {
        return Err("OpenSSL returned an invalid ES256 signature".into());
    }
    let mut offset = 2;
    let r = der_integer(der, &mut offset)?;
    let s = der_integer(der, &mut offset)?;
    if offset != der.len() || r.len() > 32 || s.len() > 32 {
        return Err("OpenSSL returned an invalid ES256 signature".into());
    }
    let mut raw = [0_u8; 64];
    raw[32 - r.len()..32].copy_from_slice(r);
    raw[64 - s.len()..64].copy_from_slice(s);
    Ok(raw)
}

fn der_integer<'a>(der: &'a [u8], offset: &mut usize) -> Result<&'a [u8], String> {
    if der.get(*offset) != Some(&0x02) {
        return Err("OpenSSL returned an invalid ES256 signature".into());
    }
    let len = *der
        .get(*offset + 1)
        .ok_or("OpenSSL returned an invalid ES256 signature")? as usize;
    let start = *offset + 2;
    let end = start
        .checked_add(len)
        .filter(|end| *end <= der.len())
        .ok_or("OpenSSL returned an invalid ES256 signature")?;
    *offset = end;
    let value = &der[start..end];
    let value = value.strip_prefix(&[0]).unwrap_or(value);
    if value.is_empty() {
        return Err("OpenSSL returned an invalid ES256 signature".into());
    }
    Ok(value)
}

fn parse_build_row(value: &Value, group_assigned: bool) -> Result<BuildLookup, String> {
    let id = data_id(value, "builds")?;
    let state = value
        .pointer("/attributes/processingState")
        .and_then(Value::as_str)
        .ok_or("App Store Connect omitted build processing state")?;
    match state {
        "PROCESSING" => Ok(BuildLookup::Processing { id }),
        "VALID" if value.pointer("/attributes/expired") == Some(&Value::Bool(false)) => {
            Ok(BuildLookup::Valid { id, group_assigned })
        }
        "FAILED" | "INVALID" => Ok(BuildLookup::Failed { id }),
        _ => Err("App Store Connect build state is unknown or expired".into()),
    }
}

pub struct LiveTestFlight {
    api: AppStoreConnect,
}

impl LiveTestFlight {
    pub fn new(config: TestFlightConfig) -> Result<Self, String> {
        config.validate()?;
        Ok(Self {
            api: AppStoreConnect::new(config),
        })
    }

    #[cfg(test)]
    fn with_transport(config: TestFlightConfig, transport: impl AscTransport + 'static) -> Self {
        Self {
            api: AppStoreConnect::with_transport(config, transport),
        }
    }

    fn exact_group_and_build(
        &self,
        build_id: &str,
        group: &str,
    ) -> Result<(String, String), String> {
        let app = self.api.app_id()?;
        let group_id = self.api.internal_group_id(&app, group)?;
        if !build_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-')
        {
            return Err("invalid App Store Connect build identity".into());
        }
        Ok((group_id, app))
    }
}

impl TestFlightProvider for LiveTestFlight {
    fn next_build_number(&mut self, version: &str) -> Result<String, String> {
        if version != self.api.config.version {
            return Err("build version differs from the trusted TestFlight configuration".into());
        }
        let app = self.api.app_id()?;
        let Some(version_id) = self.api.version_id(&app)? else {
            return Ok(self.api.config.initial_build_number.to_string());
        };
        let max = self
            .api
            .builds(&version_id)?
            .iter()
            .filter_map(|row| row.pointer("/attributes/version").and_then(Value::as_str))
            .filter_map(|value| value.parse::<u64>().ok())
            .max()
            .unwrap_or(self.api.config.initial_build_number.saturating_sub(1));
        max.checked_add(1)
            .filter(|value| *value > 0)
            .map(|value| value.to_string())
            .ok_or("TestFlight build number overflow".into())
    }

    fn verify_internal_destination(&mut self, group: &str) -> Result<(), String> {
        if group != self.api.config.internal_group {
            return Err("delivery group differs from the trusted TestFlight configuration".into());
        }
        let app = self.api.app_id()?;
        self.api.internal_group_id(&app, group)?;
        Ok(())
    }

    fn find_build(&mut self, version: &str, build_number: &str) -> Result<BuildLookup, String> {
        if version != self.api.config.version
            || build_number.parse::<u64>().is_err()
            || build_number.starts_with('0')
        {
            return Err("invalid TestFlight build identity".into());
        }
        let Some(row) = self.api.find_build_row(version, build_number)? else {
            return Ok(BuildLookup::Absent);
        };
        let id = data_id(&row, "builds")?;
        let group = self
            .api
            .internal_group_id(&self.api.app_id()?, &self.api.config.internal_group)?;
        let assigned = self.api.group_contains(&group, &id)?;
        let status = parse_build_row(&row, assigned)?;
        if matches!(
            status,
            BuildLookup::Valid {
                group_assigned: true,
                ..
            }
        ) && !self.api.testing(&id)?
        {
            return Ok(BuildLookup::Processing { id });
        }
        Ok(status)
    }

    fn upload(&mut self, ipa_path: &Path, build_number: &str) -> WriteOutcome<()> {
        if !ipa_path.is_file() || build_number.parse::<u64>().is_err() {
            return WriteOutcome::NotSent;
        }
        self.api.transport.upload(&self.api.config, ipa_path)
    }

    fn confirm_internal_group(
        &mut self,
        build_id: &str,
        group: &str,
        _prior_assignment: &WriteState,
    ) -> Result<GroupLookup, String> {
        let (group_id, _) = self.exact_group_and_build(build_id, group)?;
        if self.api.group_contains(&group_id, build_id)? {
            if !self.api.testing(build_id)? {
                return Ok(GroupLookup::Pending);
            }
            return Ok(GroupLookup::Confirmed(format!(
                "TestFlight build {build_id} is assigned to existing internal group {group_id}"
            )));
        }
        Ok(GroupLookup::Missing)
    }

    fn assign_internal_group(&mut self, build_id: &str, group: &str) -> WriteOutcome<String> {
        let (group_id, _) = match self.exact_group_and_build(build_id, group) {
            Ok(ids) => ids,
            Err(_) => return WriteOutcome::NotSent,
        };
        let body = json!({"data":[{"type":"builds","id":build_id}]});
        let body = match self.api.request(
            "POST",
            &format!("/v1/betaGroups/{group_id}/relationships/builds"),
            Some(&body),
        ) {
            Ok((status, _)) if (200..300).contains(&status) => WriteOutcome::Accepted(format!(
                "TestFlight build {build_id} was added to internal group {group_id}"
            )),
            Ok((404, _)) => WriteOutcome::NotSent,
            _ => WriteOutcome::Uncertain,
        };
        body
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

    #[derive(Default)]
    struct Script {
        responses: BTreeMap<(String, String), Result<(u16, Value), String>>,
        requests: Vec<(String, String, Option<Value>)>,
        uploads: Vec<PathBuf>,
        upload_result: Option<WriteOutcome<()>>,
    }

    #[derive(Clone, Default)]
    struct MockTransport(Rc<RefCell<Script>>);

    impl MockTransport {
        fn response(&self, method: &str, path: &str, status: u16, value: Value) {
            self.0
                .borrow_mut()
                .responses
                .insert((method.into(), path.into()), Ok((status, value)));
        }

        fn failure(&self, method: &str, path: &str, reason: &str) {
            self.0
                .borrow_mut()
                .responses
                .insert((method.into(), path.into()), Err(reason.into()));
        }
    }

    impl AscTransport for MockTransport {
        fn token(&self, config: &TestFlightConfig) -> Result<String, String> {
            if config.key_id == "KEY123" {
                Ok("mock-jwt".into())
            } else {
                Err("invalid mock key".into())
            }
        }

        fn request(
            &self,
            token: &str,
            method: &str,
            path: &str,
            body: Option<&Value>,
        ) -> Result<(u16, Value), String> {
            if token != "mock-jwt" {
                return Err("mock token mismatch".into());
            }
            let mut script = self.0.borrow_mut();
            script
                .requests
                .push((method.into(), path.into(), body.cloned()));
            script
                .responses
                .get(&(method.into(), path.into()))
                .cloned()
                .ok_or_else(|| "mock App Store Connect response is missing".to_owned())?
        }

        fn upload(&self, _config: &TestFlightConfig, ipa_path: &Path) -> WriteOutcome<()> {
            let mut script = self.0.borrow_mut();
            script.uploads.push(ipa_path.to_owned());
            script
                .upload_result
                .clone()
                .unwrap_or(WriteOutcome::Uncertain)
        }
    }

    fn test_config(directory: &Path) -> TestFlightConfig {
        let key = directory.join("AuthKey_KEY123.p8");
        std::fs::write(&key, b"synthetic key fixture").unwrap();
        TestFlightConfig {
            bundle_id: "com.example.app".into(),
            version: "1.0.0".into(),
            initial_build_number: 42,
            internal_group: "Internal".into(),
            app_id: "app-1".into(),
            group_id: "group-1".into(),
            tester_id: "tester-1".into(),
            key_id: "KEY123".into(),
            issuer_id: "ISSUER123".into(),
            private_key_path: key,
        }
    }

    fn test_app() -> Value {
        json!({"data":[{"type":"apps","id":"app-1","attributes":{"bundleId":"com.example.app"}}]})
    }

    fn test_group() -> Value {
        json!({"data":[{"type":"betaGroups","id":"group-1","attributes":{"name":"Internal","isInternalGroup":true,"publicLinkEnabled":null,"publicLink":null,"publicLinkId":null,"hasAccessToAllBuilds":false}}]})
    }

    fn test_version() -> Value {
        json!({"data":[{"type":"preReleaseVersions","id":"version-1","attributes":{"version":"1.0.0","platform":"IOS"}}]})
    }

    fn app_path() -> String {
        "/v1/apps?filter%5BbundleId%5D=com.example.app&limit=200&fields%5Bapps%5D=bundleId".into()
    }

    fn group_path() -> String {
        "/v1/apps/app-1/betaGroups?limit=200&fields%5BbetaGroups%5D=name,isInternalGroup,publicLinkEnabled,publicLinkId,publicLink,hasAccessToAllBuilds".into()
    }

    fn version_path() -> String {
        "/v1/apps/app-1/preReleaseVersions?limit=200&fields%5BpreReleaseVersions%5D=version,platform".into()
    }

    fn builds_path() -> String {
        "/v1/preReleaseVersions/version-1/builds?limit=200&fields%5Bbuilds%5D=version,processingState,expired,betaGroups".into()
    }

    fn set_catalog(mock: &MockTransport) {
        mock.response("GET", &app_path(), 200, test_app());
        mock.response("GET", &group_path(), 200, test_group());
        mock.response(
            "GET",
            "/v1/betaGroups/group-1/relationships/betaTesters?limit=200",
            200,
            json!({"data":[{"id":"tester-1","type":"betaTesters"}]}),
        );
        mock.response("GET", &version_path(), 200, test_version());
    }

    #[test]
    fn encodes_query_values_and_converts_der_ecdsa_signature() {
        assert_eq!(encode("Brad OS / Internal"), "Brad%20OS%20%2F%20Internal");
        let der = [0x30, 0x06, 0x02, 0x01, 0x05, 0x02, 0x01, 0x07];
        let raw = der_ecdsa_to_jose(&der).unwrap();
        assert_eq!(raw[31], 5);
        assert_eq!(raw[63], 7);
        assert!(der_ecdsa_to_jose(&[0x30, 0x00]).is_err());
        assert!(der_ecdsa_to_jose(&[0x30, 0x06, 0x02, 0x01, 0x05]).is_err());
    }

    #[test]
    fn configuration_and_build_state_validation_fail_closed() {
        let directory = tempfile::tempdir().unwrap();
        let key = directory.path().join("AuthKey_KEY123.p8");
        std::fs::write(&key, "test-only").unwrap();
        let config = TestFlightConfig {
            bundle_id: "com.example.app".into(),
            version: "1.0.0".into(),
            initial_build_number: 1,
            internal_group: "Internal".into(),
            app_id: "app-1".into(),
            group_id: "group-1".into(),
            tester_id: "tester-1".into(),
            key_id: "KEY123".into(),
            issuer_id: "ISSUER123".into(),
            private_key_path: key,
        };
        assert!(config.validate().is_ok());
        let mut invalid = config.clone();
        invalid.bundle_id = "../other".into();
        assert!(invalid.validate().is_err());
        invalid = config.clone();
        invalid.key_id = "bad/id".into();
        assert!(invalid.validate().is_err());
        let row =
            json!({"type":"builds","id":"build-1","attributes":{"processingState":"PROCESSING"}});
        assert_eq!(
            parse_build_row(&row, false),
            Ok(BuildLookup::Processing {
                id: "build-1".into()
            })
        );
        let row = json!({"type":"builds","id":"build-1","attributes":{"processingState":"VALID","expired":false}});
        assert_eq!(
            parse_build_row(&row, true),
            Ok(BuildLookup::Valid {
                id: "build-1".into(),
                group_assigned: true
            })
        );
        let row = json!({"type":"builds","id":"build-1","attributes":{"processingState":"FAILED"}});
        assert_eq!(
            parse_build_row(&row, false),
            Ok(BuildLookup::Failed {
                id: "build-1".into()
            })
        );
        assert!(parse_build_row(&json!({"type":"bad"}), false).is_err());
        assert!(parse_build_row(
            &json!({"type":"builds","id":"build-1","attributes":{"processingState":"WEIRD"}}),
            false
        )
        .is_err());
    }

    #[test]
    fn provider_allocates_build_numbers_and_confirms_exact_internal_membership() {
        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let mock = MockTransport::default();
        set_catalog(&mock);
        mock.response(
            "GET",
            &builds_path(),
            200,
            json!({"data":[
                {"type":"builds","id":"build-7","attributes":{"version":"7","processingState":"VALID","expired":false}},
                {"type":"builds","id":"build-9","attributes":{"version":"9","processingState":"VALID","expired":false}}
            ]}),
        );
        mock.response(
            "GET",
            "/v1/betaGroups/group-1/relationships/builds?limit=200",
            200,
            json!({"data":[{"type":"builds","id":"build-9"}]}),
        );
        let mut provider = LiveTestFlight::with_transport(config, mock.clone());
        let beta = |state: &str| {
            mock.response("GET","/v1/builds/build-9/buildBetaDetail?fields%5BbuildBetaDetails%5D=internalBuildState",200,json!({"data":{"type":"buildBetaDetails","id":"detail","attributes":{"internalBuildState":state}}}))
        };
        beta("IN_BETA_TESTING");
        assert_eq!(provider.next_build_number("1.0.0").unwrap(), "10");
        assert!(provider.next_build_number("2.0.0").is_err());
        assert_eq!(
            provider.find_build("1.0.0", "9").unwrap(),
            BuildLookup::Valid {
                id: "build-9".into(),
                group_assigned: true
            }
        );
        assert!(provider.find_build("2.0.0", "9").is_err());
        assert!(provider.find_build("1.0.0", "09").is_err());
        assert_eq!(mock.0.borrow().requests.len(), 11);
        let confirm = |p: &mut LiveTestFlight| {
            p.confirm_internal_group("build-9", "Internal", &WriteState::Confirmed)
        };
        assert!(matches!(
            confirm(&mut provider),
            Ok(GroupLookup::Confirmed(_))
        ));
        for state in [
            "MISSING_EXPORT_COMPLIANCE",
            "EXPIRED",
            "PROCESSING_EXCEPTION",
            "unexpected",
        ] {
            beta(state);
            assert!(provider.find_build("1.0.0", "9").is_err());
            assert!(confirm(&mut provider).is_err());
        }
        for state in [
            "READY_FOR_BETA_TESTING",
            "PROCESSING",
            "IN_EXPORT_COMPLIANCE_REVIEW",
        ] {
            beta(state);
            assert!(matches!(
                provider.find_build("1.0.0", "9"),
                Ok(BuildLookup::Processing { .. })
            ));
            assert_eq!(confirm(&mut provider).unwrap(), GroupLookup::Pending);
        }
    }

    #[test]
    fn provider_rejects_ambiguous_app_and_public_group_evidence() {
        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let mock = MockTransport::default();
        mock.response(
            "GET",
            &app_path(),
            200,
            json!({"data":[
                {"type":"apps","id":"app-1","attributes":{"bundleId":"com.example.app"}},
                {"type":"apps","id":"app-2","attributes":{"bundleId":"com.example.app"}}
            ]}),
        );
        let mut provider = LiveTestFlight::with_transport(config.clone(), mock.clone());
        assert!(provider.next_build_number("1.0.0").is_err());

        mock.response("GET", &app_path(), 200, test_app());
        mock.response(
            "GET",
            &group_path(),
            200,
            json!({"data":[{"type":"betaGroups","id":"group-1","attributes":{"name":"Internal","isInternalGroup":true,"publicLinkEnabled":true}}]}),
        );
        let mut provider = LiveTestFlight::with_transport(config, mock);
        assert!(provider.find_build("1.0.0", "42").is_err());

        let config = test_config(directory.path());
        let unavailable = MockTransport::default();
        unavailable.failure("GET", &app_path(), "unavailable");
        let mut provider = LiveTestFlight::with_transport(config, unavailable);
        assert!(provider.next_build_number("1.0.0").is_err());
    }

    #[test]
    fn apple_internal_only_group_requires_pinned_membership_and_no_link() {
        let d = tempfile::tempdir().unwrap();
        let mock = MockTransport::default();
        set_catalog(&mock);
        let mut provider = LiveTestFlight::with_transport(test_config(d.path()), mock.clone());
        let verify = |p: &mut LiveTestFlight| p.verify_internal_destination("Internal");
        verify(&mut provider).unwrap();
        for (key, bad) in [
            ("publicLinkEnabled", json!(true)),
            ("publicLinkEnabled", json!("false")),
            ("publicLink", json!("url")),
            ("publicLinkId", json!("id")),
            ("isInternalGroup", json!(false)),
            ("hasAccessToAllBuilds", json!(true)),
        ] {
            let mut g = test_group();
            let a = &mut g["data"][0]["attributes"];
            a[key] = bad;
            mock.response("GET", &group_path(), 200, g.clone());
            assert!(verify(&mut provider).is_err(), "{key}");
            g["data"][0]["attributes"]
                .as_object_mut()
                .unwrap()
                .remove(key);
            mock.response("GET", &group_path(), 200, g);
            assert!(verify(&mut provider).is_err(), "{key}");
        }
        let mut g = test_group();
        g["data"][0]["attributes"]["publicLinkEnabled"] = json!(false);
        mock.response("GET", &group_path(), 200, g.clone());
        verify(&mut provider).unwrap();
        g["data"][0]["id"] = json!("other");
        mock.response("GET", &group_path(), 200, g);
        assert!(verify(&mut provider).is_err());
        set_catalog(&mock);
        for members in [
            json!([]),
            json!([{"type":"betaTesters","id":"other"}]),
            json!([{"type":"betaTesters","id":"tester-1"},{"type":"betaTesters","id":"other"}]),
        ] {
            mock.response(
                "GET",
                "/v1/betaGroups/group-1/relationships/betaTesters?limit=200",
                200,
                json!({"data":members}),
            );
            assert!(verify(&mut provider).is_err());
        }
        assert!(mock.0.borrow().requests.iter().all(|r| r.0 == "GET"));
    }

    #[test]
    fn versions_are_filtered_locally_for_the_first_ios_build() {
        let d = tempfile::tempdir().unwrap();
        let mock = MockTransport::default();
        set_catalog(&mock);
        mock.response("GET",&version_path(),200,json!({"data":[{"type":"preReleaseVersions","id":"v","attributes":{"version":"1.0.0","platform":"TV_OS"}},{"type":"preReleaseVersions","id":"w","attributes":{"version":"2","platform":"IOS"}}]}));
        let mut p = LiveTestFlight::with_transport(test_config(d.path()), mock.clone());
        assert_eq!(p.next_build_number("1.0.0").unwrap(), "42");
        assert!(mock
            .0
            .borrow()
            .requests
            .iter()
            .all(|r| !r.1.contains("filter%5Bversion") && !r.1.contains("filter%5Bplatform")));
    }

    #[test]
    fn upload_preflight_requires_the_exact_app_and_internal_group() {
        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let mock = MockTransport::default();
        set_catalog(&mock);
        let mut provider = LiveTestFlight::with_transport(config, mock.clone());
        assert!(provider.verify_internal_destination("Internal").is_ok());
        assert_eq!(mock.0.borrow().requests.len(), 3);

        let config = test_config(directory.path());
        let public = MockTransport::default();
        public.response("GET", &app_path(), 200, test_app());
        public.response(
            "GET",
            &group_path(),
            200,
            json!({"data":[{"type":"betaGroups","id":"group-1","attributes":{"name":"Internal","isInternalGroup":true,"publicLinkEnabled":true}}]}),
        );
        let mut provider = LiveTestFlight::with_transport(config, public);
        assert!(provider.verify_internal_destination("Internal").is_err());
        assert!(provider.verify_internal_destination("External").is_err());

        let config = test_config(directory.path());
        let unknown = MockTransport::default();
        unknown.response("GET", &app_path(), 200, test_app());
        unknown.response(
            "GET",
            &group_path(),
            200,
            json!({"data":[{"type":"betaGroups","id":"group-1","attributes":{"name":"Internal","isInternalGroup":true}}]}),
        );
        let mut provider = LiveTestFlight::with_transport(config, unknown);
        assert!(provider.verify_internal_destination("Internal").is_err());
    }

    #[test]
    fn group_assignment_writes_exact_build_relationship_and_reads_receipt() {
        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let mock = MockTransport::default();
        set_catalog(&mock);
        mock.response(
            "POST",
            "/v1/betaGroups/group-1/relationships/builds",
            204,
            Value::Null,
        );
        mock.response(
            "GET",
            "/v1/betaGroups/group-1/relationships/builds?limit=200",
            200,
            json!({"data":[]}),
        );
        let mut provider = LiveTestFlight::with_transport(config, mock.clone());
        assert_eq!(
            provider.assign_internal_group("build-42", "Internal"),
            WriteOutcome::Accepted(
                "TestFlight build build-42 was added to internal group group-1".into()
            )
        );
        assert_eq!(
            provider
                .confirm_internal_group(
                    "build-42",
                    "Internal",
                    &WriteState::Pending {
                        operation_id: "pending".into()
                    }
                )
                .unwrap(),
            GroupLookup::Missing
        );
        let script = mock.0.borrow();
        let request = script
            .requests
            .iter()
            .find(|(method, _, _)| method == "POST")
            .unwrap();
        assert_eq!(request.2.as_ref().unwrap()["data"][0]["id"], "build-42");
    }

    #[test]
    fn provider_upload_requires_a_local_ipa_and_records_the_exact_file() {
        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let mock = MockTransport::default();
        mock.0.borrow_mut().upload_result = Some(WriteOutcome::Accepted(()));
        let mut provider = LiveTestFlight::with_transport(config, mock.clone());
        let ipa = directory.path().join("release.ipa");
        std::fs::write(&ipa, b"mock archive").unwrap();
        assert_eq!(provider.upload(&ipa, "42"), WriteOutcome::Accepted(()));
        assert_eq!(provider.upload(&ipa, "bad"), WriteOutcome::NotSent);
        assert_eq!(
            provider.upload(&directory.path().join("missing.ipa"), "42"),
            WriteOutcome::NotSent
        );
        assert_eq!(mock.0.borrow().uploads, vec![ipa]);
    }

    #[test]
    fn system_transport_uses_local_key_and_classifies_upload_execution() {
        use std::os::unix::fs::PermissionsExt;

        let directory = tempfile::tempdir().unwrap();
        let config = test_config(directory.path());
        let keygen = Command::new("openssl")
            .args([
                "ecparam",
                "-name",
                "prime256v1",
                "-genkey",
                "-noout",
                "-out",
            ])
            .arg(&config.private_key_path)
            .output()
            .unwrap();
        assert!(keygen.status.success());
        let mut system = SystemTransport::default();
        let token = system.token(&config).unwrap();
        assert_eq!(token.split('.').count(), 3);
        assert!(system
            .token(&TestFlightConfig {
                private_key_path: directory.path().join("missing.p8"),
                ..config.clone()
            })
            .is_err());

        let ipa = directory.path().join("BradOS.ipa");
        std::fs::write(&ipa, b"synthetic IPA").unwrap();
        let uploader = directory.path().join("mock-xcrun");
        std::fs::write(&uploader, "#!/bin/sh\n[ \"$1 $2 $3 $5 $7 $9\" = 'altool --upload-app -f --api-key --api-issuer --p8-file-path' ] && [ -f \"$4\" ] && [ -f \"${10}\" ]\n").unwrap();
        std::fs::set_permissions(&uploader, std::fs::Permissions::from_mode(0o700)).unwrap();
        system.xcrun = uploader;
        assert_eq!(system.upload(&config, &ipa), WriteOutcome::Accepted(()));

        let failing = directory.path().join("failing-xcrun");
        std::fs::write(&failing, "#!/bin/sh\nexit 1\n").unwrap();
        std::fs::set_permissions(&failing, std::fs::Permissions::from_mode(0o700)).unwrap();
        system.xcrun = failing;
        assert_eq!(system.upload(&config, &ipa), WriteOutcome::Uncertain);

        system.xcrun = directory.path().join("missing-command");
        assert_eq!(system.upload(&config, &ipa), WriteOutcome::NotSent);
    }

    #[test]
    fn system_transport_posts_authenticated_request_config_without_live_network() {
        use std::os::unix::fs::PermissionsExt;

        let directory = tempfile::tempdir().unwrap();
        let curl = directory.path().join("mock-curl");
        std::fs::write(
            &curl,
            "#!/bin/sh\ncat >/dev/null\nprintf '{\"data\":[]}\\n200'\n",
        )
        .unwrap();
        std::fs::set_permissions(&curl, std::fs::Permissions::from_mode(0o700)).unwrap();
        let system = SystemTransport {
            curl,
            ..SystemTransport::default()
        };
        assert_eq!(
            system.request("mock-jwt", "GET", "/v1/apps", None).unwrap(),
            (200, json!({"data":[]}))
        );
        let invalid_path = AppStoreConnect::with_transport(
            test_config(directory.path()),
            MockTransport::default(),
        );
        assert!(invalid_path
            .request("GET", "https://example.invalid", None)
            .is_err());
        assert!(SystemTransport {
            curl: directory.path().join("missing-curl"),
            ..SystemTransport::default()
        }
        .request("mock-jwt", "GET", "/v1/apps", None)
        .is_err());
    }
}
