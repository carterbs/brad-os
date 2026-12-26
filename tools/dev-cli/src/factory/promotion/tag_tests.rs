use super::*;
use serde_json::json;
use std::cell::Cell;
use std::process::Command;

#[derive(Default)]
pub(super) struct Apple {
    invalid: bool,
    uncertain: bool,
    absent: bool,
    no_send: bool,
    pub(super) uploads: usize,
    pub(super) assignments: usize,
    status: Option<BuildLookup>,
    pending: bool,
}

impl TestFlightProvider for Apple {
    fn next_build_number(&mut self, _: &str) -> Result<String, String> {
        Ok("8".into())
    }
    fn verify_internal_destination(&mut self, g: &str) -> Result<(), String> {
        if g != "Internal" || self.invalid {
            return Err("wrong audience".into());
        }
        Ok(())
    }
    fn find_build(&mut self, v: &str, n: &str) -> Result<BuildLookup, String> {
        assert_eq!((v, n), ("1.0", "8"));
        Ok(self.status.clone().unwrap_or(BuildLookup::Absent))
    }
    fn upload(&mut self, p: &Path, _: &str) -> WriteOutcome<()> {
        assert_eq!(fs::read(p).unwrap(), b"fake export");
        if self.no_send {
            return WriteOutcome::NotSent;
        }
        self.uploads += 1;
        if self.absent {
            return WriteOutcome::Accepted(());
        }
        if self.uncertain {
            return WriteOutcome::Uncertain;
        }
        self.status = Some(BuildLookup::Valid {
            id: "b".into(),
            group_assigned: false,
        });
        WriteOutcome::Accepted(())
    }
    fn assign_internal_group(&mut self, id: &str, group: &str) -> WriteOutcome<String> {
        assert_eq!((id, group), ("b", "Internal"));
        if self.no_send {
            return WriteOutcome::NotSent;
        }
        self.assignments += 1;
        self.status = Some(BuildLookup::Valid {
            id: id.into(),
            group_assigned: true,
        });
        WriteOutcome::Accepted("sent".into())
    }
    fn confirm_internal_group(
        &mut self,
        id: &str,
        _: &str,
        _: &WriteState,
    ) -> Result<GroupLookup, String> {
        assert_eq!(id, "b");
        Ok(if self.pending {
            GroupLookup::Pending
        } else {
            GroupLookup::Confirmed("verified".into())
        })
    }
}

pub(super) fn fixture() -> (tempfile::TempDir, Config, Source) {
    let t = tempfile::tempdir().unwrap();
    let cfg=serde_json::from_value(json!({"root":t.path().join("repo"),"directory":t.path(),"repository":"org/project",
        "checks":[{"name":"test","app_id":12}],"build":{"export_options":"options.plist","testflight":{
        "bundle_id":"org.example.app","internal_group":"Internal","version":"1.0","initial_build_number":1,
        "app_id":"app","group_id":"group","tester_id":"tester","key_id":"KEY","issuer_id":"issuer","private_key_path":"AuthKey_KEY.p8"}}})).unwrap();
    (
        t,
        cfg,
        Source {
            object: "a".repeat(40),
            commit: "b".repeat(40),
            tree: "c".repeat(40),
        },
    )
}

fn run_fake(c: &Config, a: &mut Apple, s: &Source, fault: &str) -> Result<Receipt, String> {
    let reads = Cell::new(0);
    deliver(
        c,
        "test/v1",
        a,
        || {
            let n = reads.get();
            reads.set(n + 1);
            let mut x = s.clone();
            if fault == "moved" && n >= 2 {
                x.object = "e".repeat(40)
            }
            Ok(x)
        },
        |_| {
            if fault == "ci" {
                Err("failed CI".into())
            } else {
                Ok(())
            }
        },
        |sha, number| {
            assert_eq!(sha, s.commit);
            assert_eq!(number, "8");
            if fault == "build" {
                return Err("build failed".into());
            }
            let path = c.directory.join("fake.ipa");
            fs::write(&path, b"fake export").unwrap();
            Ok(path)
        },
        || Err("timeout".into()),
    )
}

#[test]
fn tag_in_one_verified_delivery_out_even_after_restart() {
    let (t, c, s) = fixture();
    let held = t.path().join("active.json");
    fs::write(&held, b"unchanged held batch").unwrap();
    let mut a = Apple {
        pending: true,
        ..Apple::default()
    };
    assert!(run_fake(&c, &mut a, &s, "").is_err());
    assert_eq!((a.uploads, a.assignments), (1, 1));
    a.pending = false;
    let done = run_fake(&c, &mut a, &s, "build").unwrap();
    assert_eq!(done.receipt.as_deref(), Some("verified"));
    assert_eq!(done.source, s);
    assert_eq!(done.acceptance_qa, "not_run");
    assert_eq!(run_fake(&c, &mut a, &s, "").unwrap(), done);
    assert_eq!((a.uploads, a.assignments), (1, 1));
    assert_eq!(fs::read(held).unwrap(), b"unchanged held batch");
}

#[test]
fn changed_tag_or_destination_cannot_reuse_an_upload() {
    let (_t, mut c, mut s) = fixture();
    let mut a = Apple {
        uncertain: true,
        ..Apple::default()
    };
    assert!(run_fake(&c, &mut a, &s, "").is_err());
    assert!(run_fake(&c, &mut a, &s, "").is_err());
    s.tree = "f".repeat(40);
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("changed"));
    s.tree = "c".repeat(40);
    c.build.testflight.tester_id = "new".into();
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("changed"));
    assert_eq!((a.uploads, a.assignments), (1, 0));
}

#[test]
fn refused_before_upload() {
    for fault in ["ci", "moved", "build", "public", "collision"] {
        let (_t, c, s) = fixture();
        let mut a = Apple {
            invalid: fault == "public",
            ..Apple::default()
        };
        if fault == "collision" {
            a.status = Some(BuildLookup::Processing {
                id: "unknown".into(),
            });
        }
        assert!(run_fake(&c, &mut a, &s, fault).is_err(), "{fault}");
        assert_eq!((a.uploads, a.assignments), (0, 0));
    }
}

#[test]
fn exact_checks_only() {
    let (_t, c, s) = fixture();
    let one = json!({"id":8,"name":"test","app":{"id":12},"head_sha":s.commit,"status":"completed","conclusion":"success"});
    let check = |rows: Vec<Value>| {
        checked(
            &c.checks,
            &s.commit,
            &json!({"total_count":rows.len(),"check_runs":rows}),
        )
    };
    assert!(check(vec![one.clone()]).unwrap());
    assert!(!check(vec![]).unwrap());
    for (field, bad) in [
        ("app", json!({"id":13})),
        ("head_sha", json!("elsewhere")),
        ("name", json!("other")),
        ("status", json!("queued")),
    ] {
        let mut row = one.clone();
        row[field] = bad;
        assert!(!check(vec![row]).unwrap());
    }
    let mut failed = one.clone();
    failed["id"] = json!(9);
    failed["conclusion"] = json!("failure");
    assert!(check(vec![failed, one]).is_err());
    assert!(checked(&c.checks, &s.commit, &json!({})).is_err());
}

#[test]
fn exact_remote_tag_never_a_branch_or_local_alias() {
    let (t, _, _) = fixture();
    let repo = t.path().join("repo");
    fs::create_dir(&repo).unwrap();
    let cmd = |args: &[&str]| {
        assert!(Command::new("git")
            .current_dir(&repo)
            .args([
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "-c",
                "commit.gpgSign=false",
                "-c",
                "tag.gpgSign=false"
            ])
            .args(args)
            .output()
            .unwrap()
            .status
            .success())
    };
    cmd(&["init", "-b", "main"]);
    cmd(&["commit", "--allow-empty", "-m", "first"]);
    cmd(&["tag", "light"]);
    cmd(&["tag", "-a", "releases/test+1", "-m", "test"]);
    let read = |tag| resolve(&repo, repo.to_str().unwrap(), tag);
    let light = read("light").unwrap();
    let annotated = read("releases/test+1").unwrap();
    assert_eq!(light.object, light.commit);
    assert_eq!(light.commit, annotated.commit);
    assert_ne!(light.object, annotated.object);
    for bad in ["main", "--help", "../v", "v^{}", "*", "missing", "", "x:y"] {
        assert!(read(bad).is_err(), "{bad}")
    }
    cmd(&["commit", "--allow-empty", "-m", "second"]);
    cmd(&["tag", "-f", "light"]);
    assert_ne!(read("light").unwrap(), light);
}

#[test]
fn serialization_and_transient_provider_results() {
    let (_t, c, s) = fixture();
    let mut a = Apple {
        pending: true,
        ..Apple::default()
    };
    let held = super::super::state::StateFile::exclusive(c.directory.join("active.json")).unwrap();
    assert!(run_fake(&c, &mut a, &s, "").unwrap_err().contains("locked"));
    drop(held);
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("timeout"));
    for status in [
        BuildLookup::Absent,
        BuildLookup::Processing { id: "b".into() },
        BuildLookup::Valid {
            id: "b".into(),
            group_assigned: false,
        },
        BuildLookup::Valid {
            id: "changed".into(),
            group_assigned: true,
        },
        BuildLookup::Failed { id: "b".into() },
    ] {
        a.status = Some(status);
        assert!(run_fake(&c, &mut a, &s, "build").is_err());
    }
    assert_eq!((a.uploads, a.assignments), (1, 1));
    fs::write(receipt_path(&c, "test/v1"), b"{").unwrap();
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("invalid"));
    assert!(pause(Instant::now()).is_err());
}

#[cfg(unix)]
#[test]
fn host_only_one_argument_and_local_receipts() {
    use std::os::unix::fs::PermissionsExt;
    for args in [
        vec![],
        vec!["--approve"],
        vec!["--config", "altered"],
        vec!["v1", "--public"],
        vec!["promote", "main"],
    ] {
        assert!(run(&args.into_iter().map(String::from).collect::<Vec<_>>()).is_err())
    }
    run(&["--help".into()]).unwrap();
    // Test binaries have no installed host configuration and cannot dispatch.
    assert!(run(&["--check".into()]).is_err());
    let (t, c, s) = fixture();
    let path = t.path().join("delivery.json");
    let key = t.path().join("AuthKey_KEY.p8");
    let opts = t.path().join("export.plist");
    fs::create_dir(&c.root).unwrap();
    fs::set_permissions(t.path(), fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(&key, b"fixture").unwrap();
    fs::write(&opts,br#"<?xml version="1.0"?><plist version="1.0"><dict><key>destination</key><string>export</string><key>method</key><string>app-store-connect</string><key>testFlightInternalTestingOnly</key><true/></dict></plist>"#).unwrap();
    let mut doc = json!({"repository":c.repository,"root":c.root,"directory":c.directory,"checks":c.checks,
      "build":{"export_options":opts,"testflight":{"version":"1.0","bundle_id":"org.example.app","internal_group":"Internal",
      "app_id":"app","group_id":"group","tester_id":"tester","key_id":"KEY","issuer_id":"issuer","private_key_path":key,"initial_build_number":1}}});
    let write = |v: &Value| fs::write(&path, v.to_string()).unwrap();
    write(&doc);
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(load(&path).is_err());
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let status = ["--status".into(), "test/v1".into()];
    assert!(command(&status, &path).is_err());
    let cfg = load(&path).unwrap();
    run_fake(&cfg, &mut Apple::default(), &s, "").unwrap();
    command(&status, &path).unwrap();
    #[cfg(target_os = "macos")]
    {
        command(&["--check".into()], &path).unwrap();
        assert!(command(&["bad tag".into()], &path).is_err());
        assert!(command(&["--plan".into()], &path).is_err());
        assert!(command(&["--auto".into()], &path).is_err());
        let mut managed = doc.clone();
        let settings = managed["build"]["testflight"].as_object_mut().unwrap();
        settings.remove("private_key_path");
        settings.insert("host_keys".into(), json!(c.root.join("untrusted")));
        fs::write(c.root.join("untrusted"), "{}").unwrap();
        write(&managed);
        assert!(command(&["--check".into()], &path)
            .unwrap_err()
            .contains("outside"));
        write(&doc);
        assert!(archive(&cfg, "invalid", "1").is_err());
    }
    let clearance = t.path().join("qa-clearance");
    doc["certified_main"] = json!(null);
    write(&doc);
    assert!(!certified_main_enabled(&path, &c.repository));
    doc["certified_main"] = json!("relative");
    write(&doc);
    assert!(load(&path).is_err());
    doc["certified_main"] = json!(clearance);
    write(&doc);
    assert!(load(&path).is_err());
    fs::create_dir(&clearance).unwrap();
    fs::set_permissions(&clearance, fs::Permissions::from_mode(0o700)).unwrap();
    doc["certified_main"] = json!(clearance.canonicalize().unwrap());
    write(&doc);
    assert!(certified_main_enabled(&path, &c.repository));
    assert!(!certified_main_enabled(&path, "fixture/other"));
    assert_eq!(load(&path).unwrap().release_branch(), "main");
    let elsewhere = tempfile::tempdir().unwrap();
    fs::set_permissions(elsewhere.path(), fs::Permissions::from_mode(0o700)).unwrap();
    doc["certified_main"] = json!(elsewhere.path().canonicalize().unwrap());
    write(&doc);
    assert!(load(&path)
        .err()
        .unwrap()
        .contains("trusted host directory"));
    let untrusted = c.root.join("qa-clearance");
    fs::create_dir(&untrusted).unwrap();
    fs::set_permissions(&untrusted, fs::Permissions::from_mode(0o700)).unwrap();
    doc["certified_main"] = json!(untrusted.canonicalize().unwrap());
    write(&doc);
    assert!(load(&path).is_err());
    doc.as_object_mut().unwrap().remove("certified_main");
    write(&doc);
    assert!(!certified_main_enabled(&path, &c.repository));
    assert_eq!(load(&path).unwrap().release_branch(), "integration");
    doc["repository"] = json!("../wrong");
    write(&doc);
    assert!(load(&path).is_err());
    doc["repository"] = json!("fixture/repo");
    doc["checks"] = json!([]);
    write(&doc);
    assert!(load(&path).is_err());
    doc["allow_public"] = json!(true);
    write(&doc);
    assert!(load(&path).is_err());
}

#[test]
fn fetches_an_unseen_tag_without_mutating_local_refs() {
    let (t, _, _) = fixture();
    let remote = t.path().join("remote");
    let repo = t.path().join("local");
    for dest in [&repo, &remote] {
        fs::create_dir(dest).unwrap();
        git::git_text(dest, &["init", "-b", "main"]).unwrap();
    }
    git::git_text(
        &remote,
        &[
            "-c",
            "user.name=fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "commit.gpgSign=false",
            "commit",
            "--allow-empty",
            "-m",
            "ok",
        ],
    )
    .unwrap();
    git::git_text(&remote, &["-c", "tag.gpgSign=false", "tag", "v2"]).unwrap();
    let s = resolve(&repo, remote.to_str().unwrap(), "v2").unwrap();
    assert_eq!(
        git::git_text(&remote, &["rev-parse", "HEAD"])
            .unwrap()
            .trim(),
        s.commit
    );
    assert_eq!(git::git_text(&repo, &["tag"]).unwrap(), "");
}

#[test]
fn only_definitely_unsent_writes_can_retry() {
    let (_t, c, s) = fixture();
    let mut a = Apple {
        no_send: true,
        ..Apple::default()
    };
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("could not start"));
    a.no_send = false;
    a.absent = true;
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("timeout"));
    a.status = Some(BuildLookup::Valid {
        id: "b".into(),
        group_assigned: false,
    });
    a.no_send = true;
    assert!(run_fake(&c, &mut a, &s, "")
        .unwrap_err()
        .contains("could not assign"));
    a.no_send = false;
    run_fake(&c, &mut a, &s, "build").unwrap();
    assert_eq!((a.uploads, a.assignments), (1, 1));
}

#[test]
fn pending_ci_polls_exact_commit_then_proceeds() {
    let (_t, c, s) = fixture();
    let poll = Cell::new(0);
    wait_checks(&c,&s.commit,|path,_|{
        assert_eq!(path,format!("repos/org/project/commits/{}/check-runs?filter=latest&per_page=100",s.commit));
        if poll.get()==0{return Some(json!({"total_count":0,"check_runs":[]}))}
        Some(json!({"total_count":1,"check_runs":[{"id":22,"head_sha":s.commit,"name":"test","app":{"id":12},"status":"completed","conclusion":"success"}]}))
    },||{poll.set(poll.get()+1);Ok(())}).unwrap();
    assert_eq!(poll.get(), 1);
    assert!(wait_checks(&c, &s.commit, |_, _| None, || panic!()).is_err());
    assert!(checked(
        &c.checks,
        &s.commit,
        &json!({"total_count":5,"check_runs":[]})
    )
    .is_err());
}
