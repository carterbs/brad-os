//! The worker owns one ephemeral home and two loopback services per invocation.
//! No Firebase CLI, config store, account, hub or worktree fixture is involved.
use super::*;
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;

pub(super) const CACHE: &str = ".cache/firebase/emulators/cloud-firestore-emulator-v1.20.2.jar";
// firebase-tools 15.4.0, downloadableEmulatorInfo.json (Firestore 1.20.2).
pub(super) const DIGEST: &str = "4a117fc297b1441eac1b7756e80442e86ef88865b9e3caf6f59eabf83da574f8";

pub(super) fn home() -> io::Result<tempfile::TempDir> {
    tempfile::Builder::new()
        .prefix("brad-it-")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in("/tmp")
}

pub(super) fn prepare(
    config: &mut IntegrationTestConfig,
    home: &Path,
    cache: &Path,
    digest: &str,
) -> io::Result<[fs::File; 2]> {
    let bytes = fs::read(cache)?;
    if format!("{:x}", Sha256::digest(&bytes)) != digest {
        return Err(io::Error::other(
            "unexpected Firestore 1.20.2 emulator digest",
        ));
    }
    let jar = home.join("firestore.jar");
    fs::write(&jar, bytes)?;
    // Select two distinct ephemeral ports together, then take the same locks
    // and repeat the bind probes as the standard runner.
    let api = TcpListener::bind("127.0.0.1:0")?;
    let db = TcpListener::bind("127.0.0.1:0")?;
    config.api_port = api.local_addr()?.port();
    config.api_url = format!("http://127.0.0.1:{}/api/dev", config.api_port);
    config.health_check_url = format!("{}/health", config.api_url);
    config.firestore_host = db.local_addr()?.to_string();
    config.project = format!(
        "demo-brad-{}",
        &format!("{:x}", Sha256::digest(home.as_os_str().as_encoded_bytes()))[..16]
    );
    config.emulator_command = "java".into();
    config.emulator_args = vec![
        format!("-Djava.io.tmpdir={}", home.display()),
        format!("-Duser.home={}", home.display()),
        "-jar".into(),
        jar.display().to_string(),
        "--host".into(),
        "127.0.0.1".into(),
        "--port".into(),
        db.local_addr()?.port().to_string(),
        "--project_id".into(),
        config.project.clone(),
    ];
    drop((api, db));
    config.reserve_endpoints()
}

// A successful TCP probe alone could be a competing listener that won the
// interval between reservation and spawn. Require the child's own bind message.
pub(super) fn announced(file: &Path, cfg: &IntegrationTestConfig, api: bool) -> bool {
    let Ok(output) = fs::read_to_string(file) else {
        return false;
    };
    if !api {
        let endpoint = format!("API endpoint: http://{}", cfg.firestore_host);
        return output.lines().any(|line| line == endpoint)
            && output
                .lines()
                .any(|line| line == "Dev App Server is now running.");
    }
    output
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .any(|msg| {
            msg["message"] == "Cloud Run API listening"
                && msg["port"] == cfg.api_port
                && msg["projectId"] == cfg.project
                && msg["bindAddress"] == "127.0.0.1"
                && msg["localDevelopmentOnly"] == true
        })
}

pub(super) fn closed(config: &IntegrationTestConfig) -> bool {
    let api = SocketAddr::from(([127, 0, 0, 1], config.api_port));
    [
        api,
        config
            .firestore_host
            .parse()
            .expect("allocated loopback endpoint"),
    ]
    .iter()
    .all(|address| {
        TcpStream::connect_timeout(address, Duration::from_millis(250))
            .is_err_and(|error| error.kind() == io::ErrorKind::ConnectionRefused)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    #[test]
    fn independent_jobs_do_not_share_state_or_use_the_worktree() {
        let a = home().unwrap();
        let b = home().unwrap();
        assert_ne!(a.path(), b.path());
        assert!(!a
            .path()
            .canonicalize()
            .unwrap()
            .starts_with(std::env::current_dir().unwrap()));
        assert_eq!(
            a.path().metadata().unwrap().permissions().mode() & 0o777,
            0o700
        );
        let jar = b.path().join("cached.jar");
        fs::write(&jar, b"fixture").unwrap();
        let digest = format!("{:x}", Sha256::digest(b"fixture"));
        let mut first = IntegrationTestConfig::from_env();
        let mut second = first.clone();
        let _guards = prepare(&mut first, a.path(), &jar, &digest).unwrap();
        let _other = prepare(&mut second, b.path(), &jar, &digest).unwrap();
        assert_ne!(first.project, second.project);
        assert!(first.project.starts_with("demo-"));
        assert_ne!(first.firestore_host, second.firestore_host);
        assert_ne!(first.api_port, second.api_port);
        assert_eq!(first.emulator_command, "java");
        assert!(first.emulator_args.contains(&first.project));
        assert!(first
            .emulator_args
            .contains(&first.firestore_host.split_once(':').unwrap().1.to_string()));
        assert_eq!(
            first.api_environment(a.path())["FIRESTORE_EMULATOR_HOST"],
            first.firestore_host
        );
        assert_eq!(
            first.test_environment(a.path())["GOOGLE_CLOUD_PROJECT"],
            first.project
        );
        assert_eq!(first.health_check_url, format!("{}/health", first.api_url));
        let path = a.path().to_path_buf();
        drop(a);
        assert!(!path.exists());
        assert_eq!(
            fs::read(b.path().join("firestore.jar")).unwrap(),
            b"fixture"
        );
        assert_eq!(fs::read(jar).unwrap(), b"fixture");
    }

    #[test]
    fn invalid_or_missing_cached_emulator_never_starts() {
        let dir = home().unwrap();
        let jar = dir.path().join("bad.jar");
        let mut cfg = IntegrationTestConfig::from_env();
        assert!(prepare(&mut cfg, dir.path(), &jar, "bad").is_err());
        fs::write(&jar, b"wrong").unwrap();
        assert!(prepare(&mut cfg, dir.path(), &jar, "bad").is_err());
        assert!(!dir.path().join("firestore.jar").exists());
    }

    #[test]
    fn lingering_listener_is_a_failure_and_is_left_alone() {
        let mut cfg = IntegrationTestConfig::from_env();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        cfg.api_port = address.port();
        cfg.firestore_host = address.to_string();
        assert!(!closed(&cfg));
        assert!(TcpStream::connect(address).is_ok());
        drop(listener);
        assert!(closed(&cfg));
    }

    #[test]
    fn readiness_requires_the_right_child_output() {
        let dir = home().unwrap();
        let file = dir.path().join("startup");
        let cfg = IntegrationTestConfig::from_env();
        let ready = |api| announced(&file, &cfg, api);
        assert!(!ready(true));
        fs::write(
            &file,
            "API endpoint: http://127.0.0.1:1\nDev App Server is now running.\n",
        )
        .unwrap();
        assert!(!ready(false));
        fs::write(
            &file,
            format!(
                "API endpoint: http://{}\nDev App Server is now running.\n",
                cfg.firestore_host
            ),
        )
        .unwrap();
        assert!(ready(false));
        assert!(!ready(true));
        let mut msg = serde_json::json!({"message":"Cloud Run API listening","port":cfg.api_port,"projectId":cfg.project,"bindAddress":"127.0.0.1","localDevelopmentOnly":true});
        fs::write(&file, msg.to_string()).unwrap();
        assert!(ready(true));
        msg["projectId"] = "other".into();
        fs::write(&file, msg.to_string()).unwrap();
        assert!(!ready(true));
    }
}
