use super::{git, CandidateQa, Preview, QaEvidence};
use serde::Deserialize;
use std::{
    fs::{self, OpenOptions},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MacBuildConfig {
    pub export_options: PathBuf,
    pub testflight: super::testflight::TestFlightConfig,
}

impl MacBuildConfig {
    pub fn validate(&self) -> Result<(), String> {
        self.testflight.validate()?;
        if !self.export_options.is_file() {
            return Err("a local Xcode App Store export options plist is required".into());
        }
        let options = load_export_options(&self.export_options)?;
        validate_export_options(&options)?;
        Ok(())
    }
}

pub(super) fn load_export_options(path: &Path) -> Result<serde_json::Value, String> {
    #[cfg(target_os = "macos")]
    {
        let output = Command::new("/usr/bin/plutil")
            .args(["-convert", "json", "-o", "-"])
            .arg(path)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .map_err(|_| "macOS plutil is required to validate Xcode export options".to_owned())?;
        if !output.status.success() {
            return Err("Xcode export options are not a readable property list".into());
        }
        return serde_json::from_slice(&output.stdout)
            .map_err(|_| "Xcode export options are not a valid property list dictionary".into());
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Err("Xcode export options must be validated on the trusted Mac".into())
    }
}

#[cfg(target_os = "macos")]
fn install_firebase(checkout: &Path, config: &MacBuildConfig) -> Result<serde_json::Value, String> {
    let source = config
        .export_options
        .with_file_name("GoogleService-Info.plist");
    let target = checkout.join("ios/BradOS/BradOS/GoogleService-Info.plist");
    if !source.symlink_metadata().is_ok_and(|m| m.is_file())
        || !target
            .parent()
            .and_then(|p| p.canonicalize().ok())
            .is_some_and(|p| p.starts_with(checkout))
    {
        return Err("expected trusted Firebase release settings and app directory".into());
    }
    let settings = load_export_options(&source)?;
    if settings["PROJECT_ID"] != "brad-os"
        || settings["BUNDLE_ID"] != "com.bradcarter.brad-os"
        || settings["BUNDLE_ID"] != config.testflight.bundle_id
        || !["API_KEY", "GOOGLE_APP_ID"]
            .iter()
            .all(|k| settings[*k].as_str().is_some_and(|v| !v.trim().is_empty()))
    {
        return Err("Firebase release project or bundle mismatch".into());
    }
    let mut file = fs::File::create_new(&target)
        .map_err(|_| "signing checkout must not contain Firebase settings")?;
    std::io::copy(
        &mut fs::File::open(source).map_err(|_| "missing release configuration")?,
        &mut file,
    )
    .map_err(|_| "cannot stage Firebase settings")?;
    if load_export_options(&target)? != settings {
        return Err("release configuration changed".into());
    }
    Ok(settings)
}

fn validate_export_options(options: &serde_json::Value) -> Result<(), String> {
    if !options.is_object()
        || options
            .get("destination")
            .and_then(serde_json::Value::as_str)
            != Some("export")
        || options.get("method").and_then(serde_json::Value::as_str) != Some("app-store-connect")
        || options
            .get("testFlightInternalTestingOnly")
            .and_then(serde_json::Value::as_bool)
            != Some(true)
    {
        return Err(
            "Xcode export options must export an internal-testing-only App Store Connect build"
                .into(),
        );
    }
    Ok(())
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BuiltRelease {
    pub source_sha: String,
    pub version: String,
    pub build_number: String,
    pub ipa_path: PathBuf,
    pub qa_report: String,
}

pub struct LocalMacQa {
    artifacts: PathBuf,
    runner: Box<dyn QaRunner>,
}

const PROJECT: &str = "ios/BradOS/BradOS.xcodeproj/project.pbxproj";

fn hosted_tests(
    runner: &dyn QaRunner,
    root: &Path,
    id: &str,
    session: &Path,
    log: &Path,
) -> Result<(), String> {
    let s = crate::qa_start::state::QaState::from_file(&session.join("state.env"))
        .map_err(|_| "QA lease is missing")?;
    let device = s
        .simulator_udid
        .filter(|v| !v.is_empty() && v.bytes().all(|b| b == b'-' || b.is_ascii_hexdigit()))
        .ok_or("invalid leased simulator")?;
    if s.session_id.as_deref() != Some(id)
        || s.worktree_root
            .as_deref()
            .and_then(|p| fs::canonicalize(p).ok())
            != Some(root.canonicalize().map_err(|_| "missing checkout")?)
    {
        return Err("QA session changed".into());
    }
    let result = log.with_extension("xcresult");
    let bundle = result.to_str().ok_or("invalid result path")?;
    runner.run(
        root,
        "xcodebuild",
        &[
            "test",
            "-project",
            "ios/BradOS/BradOS.xcodeproj",
            "-scheme",
            "BradOS",
            "-only-testing:BradOSTests",
            "-resultBundlePath",
            bundle,
            "-destination",
            &format!("id={device}"),
            "-derivedDataPath",
            session
                .join("DerivedData")
                .to_str()
                .ok_or("invalid QA path")?,
            "-parallel-testing-enabled",
            "NO",
            "-jobs",
            "3",
        ],
        log,
    )?;
    let summary = log.with_extension("summary.json");
    runner.run(
        root,
        "xcrun",
        &[
            "xcresulttool",
            "get",
            "test-results",
            "summary",
            "--path",
            bundle,
        ],
        &summary,
    )?;
    let s = fs::read(summary)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .ok_or("missing simulator test report")?;
    if !super::locked_mac::passes(&s, &device) {
        return Err("missing successful BradOSTests execution".into());
    }
    Ok(())
}

// XcodeGen gives the empty, unreferenced Resources group a new UUID.
// All inputs, references, group contents and build phases must still match.
fn same_project(before: &str, after: &str) -> bool {
    if before == after {
        return true;
    }
    let id=regex::Regex::new(r#"(?m)^\t\t"TEMP_[A-F0-9]{8}-(?:[A-F0-9]{4}-){3}[A-F0-9]{12}" /\* Resources \*/ = \{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = \(\n\t\t\t\);\n\t\t\tpath = Resources;\n\t\t\tsourceTree = "<group>";\n\t\t\};$"#).unwrap();
    before.matches("TEMP_").count() == 1
        && after.matches("TEMP_").count() == 1
        && id.is_match(before)
        && id.is_match(after)
        && id.replace(before, "") == id.replace(after, "")
}

#[test]
fn only_ignores_unused_resource_group_uuid() {
    let a="\t\t\"TEMP_829F60C0-27B3-42C6-8377-575E202225D8\" /* Resources */ = {\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n\t\t\t);\n\t\t\tpath = Resources;\n\t\t\tsourceTree = \"<group>\";\n\t\t};\nsettings";
    let b = a.replace("829F60C0", "9413F4CE");
    assert!(same_project(a, &b));
    assert!(!same_project(a, &b.replace("settings", "other")));
    assert!(!same_project(
        a,
        &b.replace("children = (", "children = (file,")
    ));
    assert!(!same_project(a, &format!("{b}TEMP_")));
    assert!(!same_project(a, &b.replace("9413", "123")));
}

fn verify_generated(root: &Path, runner: &dyn QaRunner, log: &Path) -> Result<(), String> {
    let path = root.join(PROJECT);
    let observed = fs::read_to_string(&path).map_err(|_| "missing generated project")?;
    runner.run(&root.join("ios/BradOS"), "xcodegen", &["generate"], log)?;
    if !same_project(
        &observed,
        &fs::read_to_string(&path).map_err(|_| "missing regenerated project")?,
    ) {
        return Err("non-reproducible simulator project".into());
    }
    git::git_text(root, &["restore", "--worktree", "--", PROJECT])?;
    Ok(())
}

trait QaRunner {
    fn confirm_tests(&self, root: &Path, id: &str, log: &Path) -> Result<(), String>;
    fn generate_release(&self, root: &Path, log: &Path) -> Result<(), String>;

    fn run(&self, root: &Path, program: &str, args: &[&str], log: &Path) -> Result<(), String>;
}

struct SystemQaRunner;

impl QaRunner for SystemQaRunner {
    fn confirm_tests(&self, root: &Path, id: &str, log: &Path) -> Result<(), String> {
        let session = std::env::var_os("QA_STATE_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp/brad-os-qa"))
            .join("sessions")
            .join(id);
        let result = hosted_tests(self, root, id, &session, log);
        verify_generated(root, self, &log.with_extension("xcodegen.log"))?;
        result
    }

    fn generate_release(&self, root: &Path, log: &Path) -> Result<(), String> {
        self.run(&root.join("ios/BradOS"), "xcodegen", &["generate"], log)
    }

    fn run(&self, root: &Path, program: &str, args: &[&str], log: &Path) -> Result<(), String> {
        run_to_file(root, program, args, log)
    }
}

impl LocalMacQa {
    pub fn new(artifacts: PathBuf) -> Result<Self, String> {
        fs::create_dir_all(&artifacts)
            .map_err(|_| "could not create private Mac QA artifact directory".to_owned())?;
        let metadata = fs::symlink_metadata(&artifacts)
            .map_err(|_| "could not inspect private Mac QA artifact directory".to_owned())?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err("Mac QA artifacts must use a local directory, not a link".into());
        }
        let artifacts = artifacts
            .canonicalize()
            .map_err(|_| "could not resolve private Mac QA artifact directory".to_owned())?;
        set_private_dir(&artifacts)?;
        Ok(Self {
            artifacts,
            runner: Box::new(SystemQaRunner),
        })
    }

    #[cfg(test)]
    fn with_runner(artifacts: PathBuf, runner: impl QaRunner + 'static) -> Result<Self, String> {
        fs::create_dir_all(&artifacts)
            .map_err(|_| "could not create private Mac QA artifact directory".to_owned())?;
        let metadata = fs::symlink_metadata(&artifacts)
            .map_err(|_| "could not inspect private Mac QA artifact directory".to_owned())?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err("Mac QA artifacts must use a local directory, not a link".into());
        }
        let artifacts = artifacts
            .canonicalize()
            .map_err(|_| "could not resolve private Mac QA artifact directory".to_owned())?;
        set_private_dir(&artifacts)?;
        Ok(Self {
            artifacts,
            runner: Box::new(runner),
        })
    }

    pub(super) fn checkout(&self, root: &Path, sha: &str) -> Result<PathBuf, String> {
        let path = self.artifacts.join(format!("worktree-{}", &sha[..12]));
        if fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.file_type().is_symlink()) {
            return Err("QA worktree path cannot be a symbolic link".into());
        }
        if path.exists() {
            let canonical = path
                .canonicalize()
                .map_err(|_| "could not resolve the isolated promotion QA worktree".to_owned())?;
            if !canonical.starts_with(&self.artifacts) {
                return Err("QA worktree escaped the private artifact directory".into());
            }
            git::verify_clean_worktree(root, &path, sha)?;
        } else {
            git::worktree_add(root, &path, sha)?;
        }
        let dependencies = root.join("node_modules");
        if !dependencies.exists() {
            return Err("trusted checkout dependencies are required for Mac QA".into());
        }
        #[cfg(unix)]
        {
            let targets = [
                (dependencies, path.join("node_modules")),
                (
                    root.join("packages/functions/node_modules"),
                    path.join("packages/functions/node_modules"),
                ),
            ];
            for (source, target) in targets {
                if source.exists() && !target.exists() {
                    std::os::unix::fs::symlink(source, target).map_err(|_| {
                        "could not link trusted Node dependencies into the QA worktree".to_owned()
                    })?;
                }
            }
        }
        git::verify_clean_worktree(root, &path, sha)?;
        Ok(path)
    }

    fn run_qa_sweep(&self, checkout: &Path, identity: &str) -> Result<(bool, String), String> {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| "invalid QA clock")?
            .as_nanos();
        let id = format!(
            "factory-promotion-{}-{nonce:x}",
            &identity[..identity.len().min(12)]
        );
        let log = self.artifacts.join(format!("qa-{id}.log"));
        let result = self.runner.run(
            checkout,
            "npm",
            &["run", "qa:start", "--", "--id", &id],
            &log,
        );
        let result = result.and_then(|_| {
            self.runner
                .confirm_tests(checkout, &id, &log.with_extension("tests.log"))
        });
        let stop = self.runner.run(
            checkout,
            "npm",
            &["run", "qa:stop", "--", "--id", &id],
            &self.artifacts.join(format!("qa-stop-{id}.log")),
        );
        if stop.is_err() {
            return Err("could not stop the isolated Mac QA environment".into());
        }
        match result {
            Ok(()) => Ok((true, log.display().to_string())),
            Err(_) => Ok((false, log.display().to_string())),
        }
    }

    #[cfg(target_os = "macos")]
    pub fn build_and_qa(
        &self,
        root: &Path,
        merge_sha: &str,
        version: &str,
        build_number: &str,
        config: &MacBuildConfig,
    ) -> Result<BuiltRelease, String> {
        config.validate()?;
        if build_number.parse::<u64>().is_err() || build_number.starts_with('0') {
            return Err("invalid release build number".into());
        }
        let checkout = self.checkout(root, merge_sha)?;
        let (passed, report) = self.run_qa_sweep(&checkout, merge_sha)?;
        if !passed || git::verify_clean_worktree(root, &checkout, merge_sha).is_err() {
            return Err("post-merge Mac simulator QA failed; see the private QA artifact".into());
        }
        let ipa = self.archive(root, merge_sha, version, build_number, config)?;
        Ok(BuiltRelease {
            source_sha: merge_sha.into(),
            version: version.into(),
            build_number: build_number.into(),
            ipa_path: ipa,
            qa_report: report,
        })
    }

    #[cfg(target_os = "macos")]
    pub(super) fn archive(
        &self,
        root: &Path,
        merge_sha: &str,
        version: &str,
        build_number: &str,
        config: &MacBuildConfig,
    ) -> Result<PathBuf, String> {
        config.validate()?;
        if !git::valid_sha(merge_sha)
            || build_number.parse::<u64>().is_err()
            || build_number.starts_with('0')
            || version != config.testflight.version
        {
            return Err("invalid release source or version".into());
        }
        // Never sign from the simulator worktree. It contains the synthetic
        // plist, untracked build outputs and a QA-specific generated project.
        let attempt = tempfile::Builder::new()
            .prefix("sign-")
            .tempdir_in(&self.artifacts)
            .map_err(|_| "cannot create private signing directory")?
            .keep();
        let checkout = attempt.join("source");
        git::worktree_add(root, &checkout, merge_sha)?;
        let firebase = install_firebase(&checkout, config)?;
        git::verify_clean_worktree(root, &checkout, merge_sha)?;
        let source_sha = git::worktree_root_sha(root, &checkout)?;
        self.runner
            .generate_release(&checkout, &attempt.join("generate.log"))?;
        let archive = attempt.join(format!("BradOS-{merge_sha}.xcarchive"));
        let derived = self.artifacts.join(format!("DerivedData-{merge_sha}"));
        let archive_log = self.artifacts.join(format!("archive-{merge_sha}.log"));
        let archive_path = archive.to_string_lossy().into_owned();
        let derived_path = derived.to_string_lossy().into_owned();
        let version_arg = format!("MARKETING_VERSION={version}");
        let build_arg = format!("CURRENT_PROJECT_VERSION={build_number}");
        let source_commit_arg = format!("BRAD_OS_SOURCE_COMMIT={source_sha}");
        self.runner.run(
            &checkout,
            "xcodebuild",
            &[
                "-project",
                "ios/BradOS/BradOS.xcodeproj",
                "-scheme",
                "BradOS",
                "-destination",
                "generic/platform=iOS",
                "-configuration",
                "Release",
                "-derivedDataPath",
                &derived_path,
                "-archivePath",
                &archive_path,
                "-allowProvisioningUpdates",
                &version_arg,
                &build_arg,
                &source_commit_arg,
                "archive",
            ],
            &archive_log,
        )?;
        let bundled = archived_settings(&archive)?;
        if load_export_options(&bundled)? != firebase {
            return Err("archive Firebase settings differ from release settings".into());
        }
        let export_dir = attempt.join(format!("export-{merge_sha}"));
        fs::create_dir_all(&export_dir)
            .map_err(|_| "could not create private Xcode export directory".to_owned())?;
        set_private_dir(&export_dir)?;
        let export_path = export_dir.to_string_lossy().into_owned();
        let archive_arg = archive.to_string_lossy().into_owned();
        let options = config.export_options.to_string_lossy().into_owned();
        let export_log = self.artifacts.join(format!("export-{merge_sha}.log"));
        self.runner.run(
            &checkout,
            "xcodebuild",
            &[
                "-exportArchive",
                "-archivePath",
                &archive_arg,
                "-allowProvisioningUpdates",
                "-exportOptionsPlist",
                &options,
                "-exportPath",
                &export_path,
            ],
            &export_log,
        )?;
        exported_ipa(&export_dir)
    }

    #[cfg(not(target_os = "macos"))]
    pub fn build_and_qa(
        &self,
        _root: &Path,
        _merge_sha: &str,
        _version: &str,
        _build_number: &str,
        _config: &MacBuildConfig,
    ) -> Result<BuiltRelease, String> {
        Err("release build and simulator QA must run on the trusted Mac".into())
    }
}

impl CandidateQa for LocalMacQa {
    fn run_candidate(&mut self, root: &Path, preview: &Preview) -> Result<QaEvidence, String> {
        if !cfg!(target_os = "macos") {
            return Err("candidate simulator QA must run on the trusted Mac".into());
        }
        let checkout = self.checkout(root, &preview.integration_sha)?;
        let (mut passed, report) = match self.run_qa_sweep(&checkout, &preview.identity()) {
            Ok(evidence) => evidence,
            Err(error) => (false, error),
        };
        if git::verify_clean_worktree(root, &checkout, &preview.integration_sha).is_err() {
            passed = false;
        }
        Ok(QaEvidence {
            source_sha: preview.integration_sha.clone(),
            base_sha: preview.main_sha.clone(),
            report,
            passed,
        })
    }
}

fn run_to_file(root: &Path, program: &str, args: &[&str], log: &Path) -> Result<(), String> {
    let stdout = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .open(log)
        .map_err(|_| "could not create private QA command output".to_owned())?;
    let stderr = stdout
        .try_clone()
        .map_err(|_| "could not create private QA command output".to_owned())?;
    set_private_file(log)?;
    let mut child = Command::new(program)
        .current_dir(root)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::from(stdout))
        .stderr(Stdio::from(stderr))
        .spawn()
        .map_err(|_| format!("required local command is unavailable: {program}"))?;
    let status = if program == "xcodebuild" && args.first() == Some(&"test") {
        let arg = |k: &str| args.windows(2).find(|v| v[0] == k).map(|v| v[1]);
        let bundle = arg("-resultBundlePath").ok_or("missing test bundle")?;
        let device = arg("-destination")
            .and_then(|s| s.strip_prefix("id="))
            .ok_or("missing test device")?;
        super::locked_mac::wait(&mut child, Path::new(bundle), device, 1800)?
    } else {
        child.wait().map_err(|_| "cannot observe QA command")?
    };
    if status.success() {
        Ok(())
    } else {
        Err("local Mac QA or release build failed".into())
    }
}

#[cfg(any(test, target_os = "macos"))]
fn archived_settings(archive: &Path) -> Result<PathBuf, String> {
    let apps = fs::read_dir(archive.join("Products/Applications"))
        .map_err(|_| "missing archived applications")?
        .map(|item| item.map(|v| v.path()))
        .collect::<std::io::Result<Vec<_>>>()
        .map_err(|_| "cannot inspect archive")?
        .into_iter()
        .filter(|path| path.extension().is_some_and(|ext| ext == "app"))
        .collect::<Vec<_>>();
    let [app] = apps.as_slice() else {
        return Err("expected only the BradOS app in archive".into());
    };
    if !app.symlink_metadata().is_ok_and(|m| m.is_dir()) {
        return Err("invalid archive app".into());
    }
    Ok(app.join("GoogleService-Info.plist"))
}

#[test]
fn archive_uses_the_product_name_and_rejects_multiple_apps() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    assert!(archived_settings(root).is_err());
    let apps = root.join("Products/Applications");
    fs::create_dir_all(apps.join("Brad OS.app")).unwrap();
    assert_eq!(
        archived_settings(root).unwrap(),
        apps.join("Brad OS.app/GoogleService-Info.plist")
    );
    fs::create_dir_all(apps.join("Other.app")).unwrap();
    assert!(archived_settings(root).is_err());
}

fn exported_ipa(directory: &Path) -> Result<PathBuf, String> {
    let candidates = fs::read_dir(directory)
        .map_err(|_| "could not inspect private Xcode export output".to_owned())?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| {
            path.is_file()
                && path
                    .extension()
                    .and_then(|extension| extension.to_str())
                    .is_some_and(|extension| extension.eq_ignore_ascii_case("ipa"))
        })
        .collect::<Vec<_>>();
    if candidates.len() != 1 {
        return Err("Xcode export must produce exactly one iOS IPA".into());
    }
    Ok(candidates[0].clone())
}

#[cfg(unix)]
fn set_private_dir(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
        .map_err(|_| "could not restrict private promotion artifact permissions".into())
}

#[cfg(not(unix))]
fn set_private_dir(_path: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(unix)]
fn set_private_file(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|_| "could not restrict private promotion artifact permissions".into())
}

#[cfg(not(unix))]
fn set_private_file(_path: &Path) -> Result<(), String> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct FakeRunner {
        calls: Arc<Mutex<Vec<(String, Vec<String>)>>>,
        fail_start: bool,
        fail_stop: bool,
        fail_archive: bool,
        fail_export: bool,
    }

    impl QaRunner for FakeRunner {
        fn confirm_tests(&self, _: &Path, _: &str, _: &Path) -> Result<(), String> {
            Ok(())
        }
        fn generate_release(&self, _: &Path, _: &Path) -> Result<(), String> {
            Ok(())
        }
        fn run(&self, root: &Path, program: &str, args: &[&str], log: &Path) -> Result<(), String> {
            let rendered = args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>();
            self.calls
                .lock()
                .unwrap()
                .push((program.to_owned(), rendered.clone()));
            if let Some(parent) = log.parent() {
                fs::create_dir_all(parent).map_err(|error| error.to_string())?;
            }
            fs::write(log, b"mock command output").map_err(|error| error.to_string())?;
            if args.first() == Some(&"xcresulttool") && !self.fail_start {
                fs::write(
                    log,
                    r#"{"result":"Passed","totalTestCount":3,"passedTests":3,"failedTests":0,"skippedTests":0,"devicesAndConfigurations":[{"device":{"deviceId":"1234-5678"}}]}"#,
                )
                .unwrap();
            }
            let failing = match (program, args.first().copied()) {
                ("npm", Some("run")) if args.get(1) == Some(&"qa:start") => self.fail_start,
                ("npm", Some("run")) if args.get(1) == Some(&"qa:stop") => self.fail_stop,
                ("xcodebuild", Some("-exportArchive")) => {
                    if let Some(index) = args.iter().position(|arg| *arg == "-exportPath") {
                        let output = PathBuf::from(args[index + 1]);
                        fs::create_dir_all(&output).map_err(|error| error.to_string())?;
                        fs::write(output.join("BradOS.ipa"), b"mock ipa")
                            .map_err(|error| error.to_string())?;
                    }
                    self.fail_export
                }
                ("xcodebuild", Some("-project")) => {
                    let i = args.iter().position(|s| *s == "-archivePath").unwrap();
                    let app = Path::new(args[i + 1]).join("Products/Applications/Brad OS.app");
                    fs::create_dir_all(&app).unwrap();
                    fs::copy(
                        root.join("ios/BradOS/BradOS/GoogleService-Info.plist"),
                        app.join("GoogleService-Info.plist"),
                    )
                    .unwrap();
                    self.fail_archive
                }
                _ => false,
            };
            let _ = root;
            if failing {
                Err("mock command failed".into())
            } else {
                Ok(())
            }
        }
    }

    #[test]
    fn hosted_tests_require_real_lease_and_nonempty_success() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let log = dir.join("hosted.log");
        let runner = FakeRunner::default();
        let run = |id| hosted_tests(&runner, dir, id, dir, &log);
        assert!(run("batch").is_err());
        fs::write(dir.join("state.env"),format!("QA_ID=\"batch\"\nSESSION_ID=\"batch\"\nWORKTREE_ROOT=\"{}\"\nSIMULATOR_UDID=\"1234-5678\"\n",dir.display())).unwrap();
        assert!(run("stale").is_err());
        run("batch").unwrap();
        let bad = FakeRunner {
            fail_start: true,
            ..Default::default()
        };
        assert!(hosted_tests(&bad, dir, "batch", dir, &log).is_err());
        git::git_text(dir, &["init", "-q"]).unwrap();
        let path = dir.join(PROJECT);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "tracked").unwrap();
        git::git_text(dir, &["add", PROJECT]).unwrap();
        fs::write(&path, "generated").unwrap();
        verify_generated(dir, &runner, &log).unwrap();
        assert_eq!(fs::read_to_string(path).unwrap(), "tracked");
    }

    fn mac_checkout(directory: &Path) -> (PathBuf, String) {
        let root = directory.join("trusted-repo");
        fs::create_dir_all(root.join("packages/functions")).unwrap();
        fs::create_dir_all(root.join("node_modules")).unwrap();
        fs::create_dir_all(root.join("packages/functions/node_modules")).unwrap();
        fs::write(root.join("packages/functions/package.json"), b"{}\n").unwrap();
        let git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .current_dir(&root)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success(), "git command failed: {args:?}");
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["config", "user.name", "Factory QA Fixture"]);
        git(&["config", "user.email", "factory-qa@example.invalid"]);
        fs::write(
            root.join(".gitignore"),
            "node_modules\nGoogleService-Info.plist\n",
        )
        .unwrap();
        fs::create_dir_all(root.join("ios/BradOS/BradOS")).unwrap();
        fs::write(root.join("ios/BradOS/BradOS/App.swift"), "// fixture").unwrap();
        git(&["add", "ios"]);
        git(&["add", ".gitignore", "packages/functions/package.json"]);
        git(&["commit", "-q", "-m", "fixture package layout"]);
        fs::write(root.join("README.md"), "mac QA fixture\n").unwrap();
        git(&["add", "README.md"]);
        git(&["commit", "-q", "-m", "fixture source"]);
        let output = std::process::Command::new("git")
            .current_dir(&root)
            .args(["rev-parse", "HEAD"])
            .output()
            .unwrap();
        assert!(output.status.success());
        let sha = String::from_utf8(output.stdout).unwrap().trim().to_owned();
        (root, sha)
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn mutable_simulator_inputs_are_never_accepted_for_signing() {
        let dir = tempfile::tempdir().unwrap();
        let dir = dir.path().canonicalize().unwrap();
        let checkout = dir.join("sign");
        let config = mac_build_config(&dir);
        assert!(install_firebase(&checkout, &config).is_err());
        fs::create_dir_all(checkout.join("ios/BradOS/BradOS")).unwrap();
        install_firebase(&checkout, &config).unwrap();
        assert!(install_firebase(&checkout, &config).is_err());
        fs::write(
            dir.join("GoogleService-Info.plist"),
            include_bytes!("../../qa_start/synthetic.plist"),
        )
        .unwrap();
        assert!(install_firebase(&checkout, &config)
            .unwrap_err()
            .contains("mismatch"));
        let qa = LocalMacQa::with_runner(dir.join("artifacts"), FakeRunner::default()).unwrap();
        let first = qa.run_qa_sweep(&checkout, "0123456789").unwrap().1;
        assert_ne!(first, qa.run_qa_sweep(&checkout, "0123456789").unwrap().1);
    }

    fn mac_build_config(directory: &Path) -> MacBuildConfig {
        fs::write(directory.join("GoogleService-Info.plist"),r#"<plist version="1.0"><dict><key>BUNDLE_ID</key><string>com.bradcarter.brad-os</string><key>PROJECT_ID</key><string>brad-os</string><key>API_KEY</key><string>test</string><key>GOOGLE_APP_ID</key><string>test</string></dict></plist>"#).unwrap();
        let export_options = directory.join("ExportOptions.plist");
        let key = directory.join("AuthKey_TESTKEY.p8");
        fs::write(
            &export_options,
            b"<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>destination</key><string>export</string><key>method</key><string>app-store-connect</string><key>testFlightInternalTestingOnly</key><true/></dict></plist>",
        )
        .unwrap();
        fs::write(&key, b"mock local signing key").unwrap();
        MacBuildConfig {
            export_options,
            testflight: super::super::testflight::TestFlightConfig {
                bundle_id: "com.bradcarter.brad-os".into(),
                version: "1.2.3".into(),
                initial_build_number: 42,
                internal_group: "BradOS Internal".into(),
                app_id: "app-1".into(),
                group_id: "group-1".into(),
                tester_id: "tester-1".into(),
                key_id: "TESTKEY".into(),
                issuer_id: "TESTISSUER".into(),
                private_key_path: key,
            },
        }
    }

    #[test]
    fn build_config_requires_local_export_settings_and_reuses_private_artifacts() {
        let directory = tempfile::tempdir().unwrap();
        let artifacts = directory.path().join("artifacts");
        let qa = LocalMacQa::new(artifacts.clone()).unwrap();
        assert!(artifacts.is_dir());
        assert!(run_to_file(
            directory.path(),
            "false",
            &[],
            &artifacts.join("failure.log")
        )
        .is_err());
        assert!(run_to_file(
            directory.path(),
            "true",
            &[],
            &artifacts.join("success.log")
        )
        .is_ok());
        assert!(run_to_file(
            directory.path(),
            "factory-missing-local-command-for-test",
            &[],
            &artifacts.join("missing.log")
        )
        .is_err());
        assert!(qa.artifacts.is_dir());
        assert!(MacBuildConfig {
            export_options: directory.path().join("missing.plist"),
            testflight: super::super::testflight::TestFlightConfig {
                bundle_id: "com.example.app".into(),
                version: "1.0".into(),
                initial_build_number: 1,
                internal_group: "Internal".into(),
                app_id: "app-1".into(),
                group_id: "group-1".into(),
                tester_id: "tester-1".into(),
                key_id: "KEY".into(),
                issuer_id: "ISSUER".into(),
                private_key_path: directory.path().join("missing.p8"),
            },
        }
        .validate()
        .is_err());
    }

    #[test]
    fn export_options_cannot_upload_directly_or_target_external_distribution() {
        let valid = serde_json::json!({
            "destination": "export",
            "method": "app-store-connect",
            "testFlightInternalTestingOnly": true
        });
        assert!(validate_export_options(&valid).is_ok());

        let direct_upload = serde_json::json!({
            "destination": "upload",
            "method": "app-store-connect",
            "testFlightInternalTestingOnly": true
        });
        assert!(validate_export_options(&direct_upload).is_err());

        let external_capable = serde_json::json!({
            "destination": "export",
            "method": "app-store-connect",
            "testFlightInternalTestingOnly": false
        });
        assert!(validate_export_options(&external_capable).is_err());

        let missing_scope = serde_json::json!({
            "destination": "export",
            "method": "app-store-connect"
        });
        assert!(validate_export_options(&missing_scope).is_err());
    }

    #[test]
    fn exported_ipa_requires_one_unambiguous_app_archive() {
        let directory = tempfile::tempdir().unwrap();
        assert!(exported_ipa(directory.path()).is_err());
        assert!(exported_ipa(&directory.path().join("missing-export")).is_err());
        let ipa = directory.path().join("BradOS.ipa");
        fs::write(&ipa, b"fixture").unwrap();
        assert_eq!(exported_ipa(directory.path()).unwrap(), ipa);
        fs::write(directory.path().join("other.ipa"), b"fixture").unwrap();
        assert!(exported_ipa(directory.path()).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn artifact_and_worktree_symlinks_are_rejected() {
        use std::os::unix::fs::symlink;
        let directory = tempfile::tempdir().unwrap();
        let target = directory.path().join("actual-artifacts");
        fs::create_dir(&target).unwrap();
        let linked_artifacts = directory.path().join("linked-artifacts");
        symlink(&target, &linked_artifacts).unwrap();
        assert!(LocalMacQa::new(linked_artifacts).is_err());

        #[cfg(target_os = "macos")]
        {
            let (root, sha) = mac_checkout(directory.path());
            let artifacts = directory.path().join("private-artifacts");
            fs::create_dir(&artifacts).unwrap();
            symlink(&root, artifacts.join(format!("worktree-{}", &sha[..12]))).unwrap();
            let qa = LocalMacQa::with_runner(artifacts, FakeRunner::default()).unwrap();
            assert!(qa
                .checkout(&root, &sha)
                .unwrap_err()
                .contains("symbolic link"));
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn candidate_qa_uses_detached_source_and_always_stops_the_isolated_sweep() {
        let directory = tempfile::tempdir().unwrap();
        let (root, sha) = mac_checkout(directory.path());
        let preview = Preview {
            repository: "carterbs/brad-os".into(),
            sync_pr: 17,
            sync_sha: sha.clone(),
            main_sha: sha.clone(),
            integration_sha: sha.clone(),
            commits: vec![sha.clone()],
            changed_paths: vec!["README.md".into()],
            affected_checks: vec!["Mac simulator QA".into()],
        };
        let runner = FakeRunner {
            fail_start: true,
            ..FakeRunner::default()
        };
        let calls = runner.calls.clone();
        let mut qa = LocalMacQa::with_runner(directory.path().join("artifacts"), runner).unwrap();
        let evidence = qa.run_candidate(&root, &preview).unwrap();
        assert!(!evidence.passed);
        assert_eq!(evidence.source_sha, sha);
        assert!(evidence.report.contains("qa-factory-promotion-"));
        let recorded = calls.lock().unwrap();
        assert_eq!(recorded.len(), 2);
        assert!(recorded[0].1.iter().any(|arg| arg == "qa:start"));
        assert!(recorded[1].1.iter().any(|arg| arg == "qa:stop"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn post_merge_build_freezes_sha_runs_qa_and_exports_one_ipa() {
        let directory = tempfile::tempdir().unwrap();
        let (root, sha) = mac_checkout(directory.path());
        let config = mac_build_config(directory.path());
        let runner = FakeRunner::default();
        let calls = runner.calls.clone();
        let qa = LocalMacQa::with_runner(directory.path().join("artifacts"), runner).unwrap();
        let release = qa
            .build_and_qa(&root, &sha, "1.2.3", "42", &config)
            .unwrap();
        assert_eq!(release.source_sha, sha);
        assert_eq!(release.version, "1.2.3");
        assert_eq!(release.build_number, "42");
        assert!(release.ipa_path.is_file());
        assert!(release.qa_report.contains("qa-factory-promotion-"));
        let recorded = calls.lock().unwrap();
        assert_eq!(recorded.len(), 4);
        for (_, args) in &recorded[2..] {
            assert!(!args.iter().any(|arg| arg.starts_with("-authenticationKey")));
        }
        assert_eq!(recorded[0].0, "npm");
        assert_eq!(recorded[1].0, "npm");
        assert_eq!(recorded[2].1.last().map(String::as_str), Some("archive"));
        assert!(git::valid_sha(&sha));
        assert!(recorded[2].1.contains(&"MARKETING_VERSION=1.2.3".into()));
        assert!(recorded[2].1.contains(&"CURRENT_PROJECT_VERSION=42".into()));
        assert!(recorded[2]
            .1
            .contains(&format!("BRAD_OS_SOURCE_COMMIT={sha}")));
        assert!(recorded[3].1.iter().any(|arg| arg == "-exportArchive"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn failed_post_merge_qa_and_invalid_release_build_numbers_stop_before_archive() {
        let directory = tempfile::tempdir().unwrap();
        let (root, sha) = mac_checkout(directory.path());
        let config = mac_build_config(directory.path());
        let runner = FakeRunner {
            fail_start: true,
            ..FakeRunner::default()
        };
        let calls = runner.calls.clone();
        let qa = LocalMacQa::with_runner(directory.path().join("artifacts"), runner).unwrap();
        assert!(qa
            .build_and_qa(&root, &sha, "1.2.3", "42", &config)
            .unwrap_err()
            .contains("simulator QA failed"));
        assert_eq!(calls.lock().unwrap().len(), 2);
        assert!(qa
            .build_and_qa(&root, &sha, "1.2.3", "042", &config)
            .is_err());
        assert_eq!(calls.lock().unwrap().len(), 2);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn xcode_archive_and_export_failures_are_reported_without_a_release_artifact() {
        let directory = tempfile::tempdir().unwrap();
        let (root, sha) = mac_checkout(directory.path());
        let config = mac_build_config(directory.path());
        let archive_runner = FakeRunner {
            fail_archive: true,
            ..FakeRunner::default()
        };
        let archive_calls = archive_runner.calls.clone();
        let archive_qa =
            LocalMacQa::with_runner(directory.path().join("archive-artifacts"), archive_runner)
                .unwrap();
        assert!(archive_qa
            .build_and_qa(&root, &sha, "1.2.3", "42", &config)
            .is_err());
        assert_eq!(archive_calls.lock().unwrap().len(), 3);

        let export_runner = FakeRunner {
            fail_export: true,
            ..FakeRunner::default()
        };
        let export_calls = export_runner.calls.clone();
        let export_qa =
            LocalMacQa::with_runner(directory.path().join("export-artifacts"), export_runner)
                .unwrap();
        assert!(export_qa
            .build_and_qa(&root, &sha, "1.2.3", "43", &config)
            .is_err());
        assert_eq!(export_calls.lock().unwrap().len(), 4);
    }
}
