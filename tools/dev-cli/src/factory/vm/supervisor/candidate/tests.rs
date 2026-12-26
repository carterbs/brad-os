use super::*;
use std::{net::TcpStream, os::unix::fs::PermissionsExt};

fn setup() -> tempfile::TempDir {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    for name in ["candidate-owners", "candidate-receipts", "receipts"] {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(dir.path().join(name))
            .unwrap();
    }
    dir
}

fn assignment(owner: &Enrollment, thread: &str, turn: &str) -> Binding {
    Binding::new(owner.id(), thread.into(), turn.into()).unwrap()
}

fn controls(
    slots: &mut BTreeMap<u64, Slot>,
    root: &Path,
    id: u64,
    create: bool,
    activation: Option<&[u8; 32]>,
) -> (io::Result<String>, io::Result<()>) {
    let (client, server) = UnixStream::pair().unwrap();
    thread::scope(|scope| {
        let call = scope.spawn(move || request_with(client, id, create, activation));
        let answer = serve_one(server, slots, root, &Snapshot::default());
        (call.join().unwrap(), answer)
    })
}

#[test]
fn enrollment_reopens_without_secret_or_extended_deadline() {
    let dir = setup();
    let root = dir.path();
    let commit = &"a".repeat(40);
    let tree = &"b".repeat(40);
    assert!(enroll(root, 0, commit, tree).is_err());
    assert!(enroll(root, NAMESPACE, commit, tree).is_err());
    assert!(enroll(root, 1, "branch", tree).is_err());
    assert!(enroll(root, 1, commit, "branch").is_err());
    assert!(enroll_at(root, 1, commit, tree, u64::MAX).is_err());

    let owner = enroll_at(root, 1, commit, tree, 100).unwrap();
    assert_eq!(owner.id(), NAMESPACE | 1);
    assert_eq!(owner.qa_run(), 1);
    assert_eq!(owner.commit(), commit);
    assert_eq!(owner.tree(), tree);
    let reopened = enroll_at(root, 1, commit, tree, 120).unwrap();
    assert_eq!(reopened, owner);
    assert!(reopened.activation.is_none());
    let encoded = serde_json::to_string(&owner).unwrap();
    assert!(!encoded.contains("activation"));
    assert!(!format!("{owner:?}").contains("activation"));
    assert_eq!(serde_json::from_str::<Enrollment>(&encoded).unwrap(), owner);

    assert!(enroll_at(root, 2, commit, tree, 100).is_err());
    assert!(enroll_at(root, 1, tree, commit, 100).is_err());
    assert!(observation(root, owner.id(), owner.expires_at - 1)
        .unwrap()
        .is_some());
    assert!(observation(root, owner.id(), owner.expires_at)
        .unwrap()
        .is_none());
    assert!(enroll_at(root, 1, commit, tree, owner.expires_at).is_err());
    assert!(enroll_at(root, 2, commit, tree, owner.expires_at).is_err());
    revoke(root, &owner).unwrap();
    revoke(root, &owner).unwrap();
    assert!(enroll_at(root, 1, commit, tree, 100).is_err());
    let second = enroll_at(root, 2, commit, tree, 130).unwrap();
    assert!(revoke(root, &owner).is_err());
    assert!(observation(root, second.id(), 130).unwrap().is_some());
}

#[test]
fn candidate_mode_requires_private_operator_directories() {
    let dir = setup();
    let root = dir.path();
    fs::set_permissions(ledger(root), PermissionsExt::from_mode(0o755)).unwrap();
    assert!(enroll(root, 1, &"a".repeat(40), &"b".repeat(40)).is_err());
    fs::set_permissions(ledger(root), PermissionsExt::from_mode(0o700)).unwrap();
    fs::set_permissions(
        root.join("candidate-receipts"),
        PermissionsExt::from_mode(0o755),
    )
    .unwrap();
    assert!(enroll(root, 1, &"a".repeat(40), &"b".repeat(40)).is_err());
    assert!(!ledger(root).join("qa.json").exists());
    assert!(super::super::reserve(root, NAMESPACE | 1).is_err());
}

#[test]
fn authenticated_wire_activation_is_single_use_and_binds_exact_thread_and_turn() {
    let dir = setup();
    let root = dir.path();
    let owner = enroll(root, 1, &"a".repeat(40), &"b".repeat(40)).unwrap();
    let binding = assignment(&owner, "thread-a", "turn-a");
    assert!(reserve(root, &owner).is_err());
    assert!(bind(root, &owner, &binding).is_err());
    assert!(binding_for_proof(root, &owner).is_err());

    let mut slots = BTreeMap::new();
    let missing = controls(
        &mut slots,
        root,
        owner.id() + 1,
        true,
        owner.activation.as_ref(),
    );
    assert!(missing.0.is_err() && missing.1.is_err());
    let denied = controls(&mut slots, root, owner.id(), true, Some(&[0; 32]));
    assert!(denied.0.is_err() && denied.1.is_err());
    assert!(!receipt_path(root, owner.id()).exists());

    let accepted = controls(
        &mut slots,
        root,
        owner.id(),
        true,
        owner.activation.as_ref(),
    );
    let credential = accepted.0.unwrap();
    assert!(accepted.1.is_ok());
    assert!(proxy_lease(credential.clone()).is_ok());
    assert!(root
        .join("candidate-receipts")
        .join(owner.id().to_string())
        .is_dir());
    assert!(!root.join("receipts").join(owner.id().to_string()).exists());
    assert!(!fs::read_to_string(ledger(root).join("qa.json"))
        .unwrap()
        .contains(&credential));
    let dup = controls(
        &mut slots,
        root,
        owner.id(),
        true,
        owner.activation.as_ref(),
    );
    assert!(dup.0.is_err() && dup.1.is_err());
    let lost_reply = controls(
        &mut BTreeMap::new(),
        root,
        owner.id(),
        true,
        owner.activation.as_ref(),
    );
    assert!(lost_reply.0.is_err() && lost_reply.1.is_err());
    let no_owner = controls(&mut slots, root, owner.id(), false, None);
    assert!(no_owner.0.is_err() && no_owner.1.is_err());

    let mut slot = slots.remove(&owner.id()).unwrap();
    assert!(observe(&mut slot, root, owner.id(), Instant::now()));
    assert!(slot.listener.is_some());
    assert!(bind(
        root,
        &owner,
        &Binding::new(1, "thread-a".into(), "turn-a".into()).unwrap()
    )
    .is_err());
    bind(root, &owner, &binding).unwrap();
    bind(root, &owner, &binding).unwrap();
    assert!(bind(root, &owner, &assignment(&owner, "thread-b", "turn-a")).is_err());
    assert!(bind(root, &owner, &assignment(&owner, "thread-a", "turn-b")).is_err());
    assert!(observe(&mut slot, root, owner.id(), Instant::now()));
    assert!(slot.listener.is_none());
    slots.insert(owner.id(), slot);
    let response = controls(&mut slots, root, owner.id(), false, None);
    assert_eq!(
        response.0.unwrap(),
        hex(&serde_json::to_vec(&binding).unwrap())
    );
    assert!(response.1.is_ok());

    let mut other = owner.clone();
    other.tree = "c".repeat(40);
    assert!(status(root, &other, &binding).is_err());
    assert!(binding_for_proof(root, &other).is_err());
    assert!(revoke(root, &other).is_err());
    assert!(status(root, &owner, &assignment(&owner, "thread-a", "turn-b")).is_err());
    revoke(root, &owner).unwrap();
    let revoked = controls(&mut slots, root, owner.id(), false, None);
    assert!(revoked.0.is_err() && revoked.1.is_err());
    assert!(!observe(
        slots.get_mut(&owner.id()).unwrap(),
        root,
        owner.id(),
        Instant::now()
    ));
    assert_eq!(binding_for_proof(root, &owner).unwrap(), binding);
    assert!(reserve(root, &owner).is_err());
}

#[test]
fn wrong_tree_never_admits_qualified_guest_and_expiry_fences_owner() {
    let dir = setup();
    let root = dir.path();
    for input in qualification::INPUTS {
        let file = root.join(input);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "fixture").unwrap();
    }
    fs::write(
        root.join("qualified"),
        qualification::version(root).unwrap(),
    )
    .unwrap();
    let owner = enroll(root, 7, &"a".repeat(40), &"b".repeat(40)).unwrap();
    let mut slots = BTreeMap::new();
    let token = control(
        &mut slots,
        root,
        owner.id(),
        true,
        owner.activation.as_ref(),
    )
    .unwrap();
    let (port, key) = token.split_once('.').unwrap();
    let port = port.parse::<u16>().unwrap();
    let binding = assignment(&owner, "thread", "turn");
    bind(root, &owner, &binding).unwrap();
    let slot = slots.get_mut(&owner.id()).unwrap();
    assert!(observe(slot, root, owner.id(), Instant::now()));

    let send = |tree: Option<&str>| {
        let mut connection = TcpStream::connect(("127.0.0.1", port)).unwrap();
        connection
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        write!(
            connection,
            "POST /qa HTTP/1.1\r\nAuthorization: Bearer {key}\r\nContent-Length: 6\r\n"
        )
        .unwrap();
        if let Some(tree) = tree {
            write!(connection, "X-Factory-Tree: {tree}\r\n").unwrap();
        }
        connection.write_all(b"\r\n\0\0\0\x01st").unwrap();
        let mut response = String::new();
        connection.read_to_string(&mut response).unwrap();
        response
    };
    for tree in [Some("c".repeat(40)), None] {
        let response = send(tree.as_deref());
        assert!(response.starts_with("HTTP/1.1 503"), "{response}");
        assert!(!receipt_path(root, owner.id()).join("latest").exists());
    }

    let deadline = slot.lease.until;
    assert!(!observe(slot, root, owner.id(), deadline));
    journal::transact::<Registered, ()>(&ledger(root), |state| {
        let mut state = state.unwrap();
        state.owner.tree = "c".repeat(40);
        Ok((state, ()))
    })
    .unwrap();
    assert!(!observe(slot, root, owner.id(), Instant::now()));
}

#[test]
fn unbound_enrollment_is_suspended_only_within_launch_grace() {
    let dir = setup();
    let root = dir.path();
    let owner = enroll(root, 1, &"a".repeat(40), &"b".repeat(40)).unwrap();
    let mut slots = BTreeMap::new();
    control(
        &mut slots,
        root,
        owner.id(),
        true,
        owner.activation.as_ref(),
    )
    .unwrap();
    let slot = slots.get_mut(&owner.id()).unwrap();
    let started = slot.since.unwrap();
    assert!(observe(
        slot,
        root,
        owner.id(),
        started + GRACE - Duration::from_millis(1)
    ));
    assert!(!observe(slot, root, owner.id(), started + GRACE));

    journal::transact::<Registered, ()>(&ledger(root), |prior| {
        assert!(observe(slot, root, owner.id(), started));
        assert!(!observe(slot, root, owner.id(), started + GRACE));
        Ok((prior.unwrap(), ()))
    })
    .unwrap();
    fs::write(ledger(root).join("qa.json"), b"partial").unwrap();
    assert!(!observe(slot, root, owner.id(), started));
}

#[test]
fn fixture_exercises_public_activation_and_status_over_the_control_socket() {
    let temp = tempfile::tempdir_in(Path::new("/tmp").canonicalize().unwrap()).unwrap();
    let root = temp.path().join("pool");
    let broker = test_support::start(&root, b"{}").unwrap();
    let owner = enroll(&root, 1, &"a".repeat(40), &"b".repeat(40)).unwrap();
    let lease = reserve(&root, &owner).unwrap();
    let binding = assignment(&owner, "fixture-thread", "fixture-turn");
    bind(&root, &owner, &binding).unwrap();
    status(&root, &owner, &binding).unwrap();
    assert!(reserve(&root, &owner).is_err());
    assert!(!lease.credential().is_empty());
    revoke(&root, &owner).unwrap();
    assert!(status(&root, &owner, &binding).is_err());
    assert_eq!(binding_for_proof(&root, &owner).unwrap(), binding);
    broker.stop().unwrap();
}
