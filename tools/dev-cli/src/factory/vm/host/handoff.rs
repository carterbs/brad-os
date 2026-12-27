//! Keep the exclusive guest after interactive inspection so the same archive
//! can proceed to the approved candidate batch. The mounted inputs and meter
//! outlive the guest. A failed finish consumes the parked guest.
use super::*;
use std::{io::Seek, sync::Arc};

const WARM_LIMIT: Duration = Duration::from_secs(300);
const RUNNER_TIMEOUT: Duration = Duration::from_secs(90);
const TOOL: &str = "/Volumes/My Shared Files/kit/factory-vm";

struct Parked<'a> {
    guest: Guest<'a>,
    _mount: tempfile::TempDir,
    _meter: usage::Occupied<'a>,
    archive: String,
    at: Instant,
}

impl Parked<'_> {
    fn expired(&self) -> bool {
        self.at.elapsed() >= WARM_LIMIT
    }
}

enum State<'a> {
    Fresh,
    Interactive,
    Parked(Parked<'a>),
    Finished,
}

pub(in crate::factory::vm) struct Handoff<'a> {
    expected: Option<String>,
    state: State<'a>,
}

impl<'a> Handoff<'a> {
    pub(in crate::factory::vm) fn new(expected: Option<String>) -> Self {
        Self {
            expected,
            state: State::Fresh,
        }
    }

    pub(in crate::factory::vm) fn expired(&self) -> bool {
        matches!(&self.state, State::Parked(parked) if parked.expired())
    }

    pub(in crate::factory::vm) fn enabled(&self) -> bool {
        self.expected.is_some()
    }

    pub(in crate::factory::vm) fn start(&mut self, interactive: bool) -> io::Result<()> {
        if self.enabled() {
            require(
                interactive && matches!(self.state, State::Fresh),
                "candidate handoff requires one interactive start",
            )?;
            self.state = State::Interactive;
        }
        Ok(())
    }

    pub(super) fn park(
        &mut self,
        guest: Guest<'a>,
        mount: tempfile::TempDir,
        meter: usage::Occupied<'a>,
        archive: &[u8],
    ) {
        let parked = Parked {
            guest,
            _mount: mount,
            _meter: meter,
            archive: hex(archive),
            at: Instant::now(),
        };
        if matches!(self.state, State::Interactive) {
            self.state = State::Parked(parked);
        }
    }

    pub(super) fn resume(
        &mut self,
        plan: &batch::BatchPlan,
        archive: &[u8],
        permit: &Permit,
        trace: &Arc<Trace>,
    ) -> io::Result<Vec<u8>> {
        let State::Parked(mut parked) = std::mem::replace(&mut self.state, State::Finished) else {
            return Err(Error::other("no parked candidate guest"));
        };
        parked.guest.trace = Some(trace.clone());
        require(
            permit.active() && !parked.expired(),
            "candidate handoff expired or lease revoked",
        )?;
        require(
            self.expected.as_ref() == Some(&plan.digest()) && parked.archive == hex(archive),
            "candidate handoff plan or archive changed",
        )?;
        plan.validate()?;

        eprintln!(
            "VM QA handoff wait_ms={} scenarios={}",
            parked.at.elapsed().as_millis(),
            plan.scenarios.len()
        );
        let guest = &parked.guest;
        let mut input = tempfile::tempfile_in(guest.root)?;
        serde_json::to_writer(&mut input, plan)?;
        input.rewind()?;
        let mut exec = tart(
            guest.root,
            &["exec", "-i", guest.name, TOOL, "--guest-finish"],
        );
        exec.stdin(input);
        let bytes = capture(exec, batch::GUEST_TIMEOUT, permit, batch::MAX_BATCH_REPLY)?;
        let reply: batch::BatchReply = serde_json::from_slice(&bytes)?;
        reply.validate(plan)?;
        Ok(bytes)
    }
}

pub(super) fn stop(vm: &Guest<'_>, mut runner: Child, permit: &Permit) -> io::Result<()> {
    let result = (|| {
        require(permit.active(), "candidate handoff lease revoked")?;
        let child = tart(vm.root, &["exec", vm.name, TOOL, "--guest-handoff"]).spawn()?;
        wait(child, 15, permit)?;
        let start = Instant::now();
        while permit.active() && start.elapsed() < RUNNER_TIMEOUT {
            if let Some(status) = runner.try_wait()? {
                return require(status.success(), "candidate interactive runner failed");
            }
            thread::sleep(Duration::from_millis(250));
        }
        Err(Error::other(
            "candidate interactive runner timed out or lease revoked",
        ))
    })();
    if result.is_err() {
        let _ = runner.kill();
        let _ = runner.wait();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{os::unix::fs::PermissionsExt, sync::atomic::Ordering};

    fn plan(issue: u64) -> batch::BatchPlan {
        batch::BatchPlan {
            brados_core: false,
            scenarios: vec![batch::Scenario {
                issue,
                selectors: vec!["Fixture/testFlow".into()],
                swift: "import XCTest".into(),
            }],
        }
    }

    fn park<'a>(
        root: &'a Path,
        meter: &'a usage::Usage,
        plan: &batch::BatchPlan,
        permit: &Permit,
    ) -> Handoff<'a> {
        let mut handoff = Handoff::new(Some(plan.digest()));
        handoff.start(true).unwrap();
        handoff.park(
            claim(root, permit).unwrap(),
            tempfile::tempdir_in(root).unwrap(),
            meter.claim(),
            b"fixture archive",
        );
        handoff
    }

    fn install_tart(root: &Path, script: &str) {
        let file = root.join("tart.app/Contents/MacOS/tart");
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(&file, script).unwrap();
        fs::set_permissions(file, fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn only_one_interactive_start_is_allowed() {
        let mut ordinary = Handoff::new(None);
        assert!(!ordinary.enabled() && !ordinary.expired());
        ordinary.start(false).unwrap();
        ordinary.start(true).unwrap();
        let mut candidate = Handoff::new(Some(plan(42).digest()));
        assert!(candidate.enabled());
        assert!(candidate.start(false).is_err());
        candidate.start(true).unwrap();
        assert!(candidate.start(true).is_err());
        assert!(candidate
            .resume(
                &plan(42),
                b"fixture archive",
                &Permit::new(),
                &Arc::default()
            )
            .is_err());
    }

    #[test]
    fn stale_or_mismatched_handoff_consumes_the_parked_guest() {
        let root = tempfile::tempdir().unwrap();
        let meter = usage::Usage::default();
        let trace = Arc::new(Trace::default());
        for case in ["plan", "archive", "stale", "revoked"] {
            let permit = Permit::new();
            let original = plan(42);
            let mut handoff = park(root.path(), &meter, &original, &permit);
            assert!(!handoff.expired());
            let mut alternate = original.clone();
            let mut archive: &[u8] = b"fixture archive";
            match case {
                "plan" => alternate.scenarios[0].issue = 43,
                "archive" => archive = b"different archive",
                "stale" => {
                    let State::Parked(state) = &mut handoff.state else {
                        panic!()
                    };
                    state.at -= WARM_LIMIT;
                    assert!(handoff.expired());
                }
                "revoked" => permit.0.store(false, Ordering::Release),
                _ => unreachable!(),
            }
            assert!(
                handoff
                    .resume(&alternate, archive, &permit, &trace)
                    .is_err(),
                "{case}"
            );
            assert!(matches!(handoff.state, State::Finished));
            assert!(handoff
                .resume(&original, b"fixture archive", &Permit::new(), &trace)
                .is_err());
        }
        assert!(meter.remaining() < usage::LIMIT);
    }

    #[test]
    fn finish_uses_the_same_slot_with_a_bounded_plan_on_stdin() {
        let root = tempfile::tempdir().unwrap();
        install_tart(
            root.path(),
            r#"#!/bin/sh
case "$1:$2:$3:$5" in
exec:-i:factory-qa-1:--guest-finish) /bin/cat >received-plan; /bin/cat reply.json ;;
delete:factory-qa-1::) test -d "$(/bin/cat mount-path)" && : >mount-alive ;;
*) exit 7 ;;
esac
"#,
        );
        let meter = usage::Usage::default();
        let permit = Permit::new();
        let original = plan(42);
        let trace = Arc::new(Trace::default());
        for (reply, works) in [
            (
                r#"{"scenarios":[{"issue":42,"evidence":{"passed":false,"log":"fixture","images":[]}}]}"#,
                true,
            ),
            (
                r#"{"scenarios":[{"issue":43,"evidence":{"passed":false,"log":"fixture","images":[]}}]}"#,
                false,
            ),
            ("not json", false),
        ] {
            fs::write(root.path().join("reply.json"), reply).unwrap();
            let mut handoff = park(root.path(), &meter, &original, &permit);
            let State::Parked(parked) = &handoff.state else {
                panic!()
            };
            let mounted = parked._mount.path().to_owned();
            assert!(mounted.is_dir());
            fs::write(
                root.path().join("mount-path"),
                mounted.as_os_str().as_encoded_bytes(),
            )
            .unwrap();
            let mount_seen = root.path().join("mount-alive");
            if mount_seen.is_file() {
                fs::remove_file(&mount_seen).unwrap();
            }
            let result = handoff.resume(&original, b"fixture archive", &permit, &trace);
            if works {
                assert_eq!(result.unwrap(), reply.as_bytes());
            } else {
                assert!(result.is_err());
            }
            let received: batch::BatchPlan =
                serde_json::from_slice(&fs::read(root.path().join("received-plan")).unwrap())
                    .unwrap();
            assert_eq!(received, original);
            assert!(mount_seen.is_file());
            assert!(!mounted.exists());
        }
        assert!(trace.json().contains("teardown"));
    }

    #[test]
    fn failed_handoff_command_kills_and_reaps_its_runner() {
        let root = tempfile::tempdir().unwrap();
        install_tart(
            root.path(),
            r#"#!/bin/sh
case "$1:$2:$4" in
exec:factory-qa-1:--guest-handoff) test ! -f reject ;;
delete:factory-qa-1:) exit 0 ;;
*) exit 7 ;;
esac
"#,
        );
        let permit = Permit::new();
        let guest = claim(root.path(), &permit).unwrap();
        let done = Command::new("/usr/bin/true").spawn().unwrap();
        stop(&guest, done, &permit).unwrap();
        let failed = Command::new("/usr/bin/false").spawn().unwrap();
        assert!(stop(&guest, failed, &permit).is_err());

        fs::write(root.path().join("reject"), "").unwrap();
        let running = Command::new("/bin/sleep").arg("60").spawn().unwrap();
        let pid = running.id().to_string();
        assert!(stop(&guest, running, &permit).is_err());
        assert!(!Command::new("/bin/kill")
            .args(["-0", &pid])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success());

        permit.0.store(false, Ordering::Release);
        let running = Command::new("/bin/sleep").arg("60").spawn().unwrap();
        assert!(stop(&guest, running, &permit).is_err());
    }
}
