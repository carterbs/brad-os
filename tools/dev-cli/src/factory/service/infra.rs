//! Durable host waits before turn/start. Never run worker text or install software.
use super::*;
use std::{fs::TryLockError, os::unix::fs::FileTypeExt};

const NODE: &str = "Host preflight waiting for worker Node";
const TOOLS: &str = "Host preflight waiting for pinned verification tools";
const VM: &str = "Host preflight waiting for qualified VM and broker";

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub(super) enum Needs {
    Node,
    Tools,
    Vm,
}

impl Needs {
    pub(super) fn route(tools: bool, native: bool) -> Self {
        if tools {
            Self::Tools
        } else if native {
            Self::Vm
        } else {
            Self::Node
        }
    }

    pub(super) fn parse(reason: &str) -> Option<Self> {
        match reason {
            NODE => Some(Self::Node),
            TOOLS => Some(Self::Tools),
            VM => Some(Self::Vm),
            _ => None,
        }
    }

    pub(super) fn wait(self, contracted: bool) -> Report {
        if !contracted {
            return Report::Transient;
        }
        Report::Blocked(
            match self {
                Self::Node => NODE,
                Self::Tools => TOOLS,
                Self::Vm => VM,
            }
            .into(),
        )
    }

    pub(super) fn check(
        self,
        root: &Path,
        pins: impl FnOnce() -> (bool, bool),
        qualified: impl FnOnce(&Path) -> bool,
    ) -> Result<(), &'static str> {
        handoff::ready(&root.join("bin"), self == Self::Tools, self == Self::Vm)?;
        if self == Self::Tools && pins() != (true, true) {
            return Err("verification toolkit pin mismatch");
        }
        if self == Self::Vm {
            let pool = root.join("private/vm");
            if !pool.join("enabled").is_file() || !qualified(&pool) {
                return Err("waiting for qualified VM");
            }
        }
        Ok(())
    }

    pub(super) fn restored(self) -> bool {
        let root = Path::new(identity::ROOT);
        self.check(root, pinned::installed, vm::qualified).is_ok()
            && (self != Self::Vm || broker(&root.join("private/vm")))
    }
}

fn locked(pool: &Path) -> bool {
    File::open(pool.join("broker.lock"))
        .is_ok_and(|f| matches!(f.try_lock(), Err(TryLockError::WouldBlock)))
}

// The supervisor holds broker.lock for the lifetime of qa.sock. Normal
// launch acquires its own lease after the read-only readiness check.
fn broker(pool: &Path) -> bool {
    match pool.join("receipts").try_exists() {
        Ok(false) => std::net::TcpListener::bind(("127.0.0.1", 0)).is_ok(),
        Ok(true) => {
            pool.join("qa.sock")
                .symlink_metadata()
                .is_ok_and(|m| m.file_type().is_socket())
                && locked(pool)
        }
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn wait_identifies_only_exact_host_routes() {
        for (tools, native, needs) in [
            (false, false, Needs::Node),
            (true, false, Needs::Tools),
            (false, true, Needs::Vm),
        ] {
            assert_eq!(Needs::route(tools, native), needs);
            let Report::Blocked(reason) = needs.wait(true) else {
                panic!()
            };
            assert_eq!(Needs::parse(&reason), Some(needs));
            assert_eq!(Needs::parse(&format!("{reason} ")), None);
            assert_eq!(needs.wait(false), Report::Transient);
        }
        assert_eq!(Needs::parse("retry budget exhausted"), None);
    }

    #[test]
    fn preflight_checks_only_the_assigned_host_dependencies() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let kit = root.join("bin/verification");
        let pool = root.join("private/vm");
        fs::create_dir_all(&kit).unwrap();
        fs::create_dir_all(&pool).unwrap();
        let node = || Needs::Node.check(root, || panic!(), |_| panic!());
        let tools = |pins| Needs::Tools.check(root, || pins, |_| panic!());
        let native = |ok| {
            Needs::Vm.check(
                root,
                || panic!(),
                |p| {
                    assert_eq!(p, pool);
                    ok
                },
            )
        };
        assert!(node().is_err());
        fs::write(root.join("bin/node"), "").unwrap();
        assert!(node().is_ok());
        assert!(tools((true, true)).is_err());
        for path in ["npm/node_modules/.bin/codex", "bin/kani", "tla2tools.jar"] {
            let p = kit.join(path);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, "").unwrap();
        }
        assert!(tools((true, false)).is_err());
        assert!(tools((false, true)).is_err());
        assert!(tools((true, true)).is_ok());
        assert!(native(true).is_err());
        fs::write(root.join("bin/factory-vm"), "").unwrap();
        assert!(native(true).is_err());
        fs::write(pool.join("enabled"), "").unwrap();
        assert!(native(false).is_err());
        assert!(native(true).is_ok());
    }

    #[test]
    fn supervisor_requires_a_live_lock_and_real_socket() {
        let dir = tempfile::tempdir().unwrap();
        let pool = dir.path();
        fs::create_dir(pool.join("receipts")).unwrap();
        assert!(!broker(pool));
        fs::write(pool.join("qa.sock"), b"stale").unwrap();
        assert!(!locked(pool));
        let lock = File::create(pool.join("broker.lock")).unwrap();
        lock.try_lock().unwrap();
        assert!(locked(pool));
        assert!(!broker(pool));
        drop(lock);
        assert!(!locked(pool));
    }
}
