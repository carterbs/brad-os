use super::*;
use std::cell::Cell;

fn progress(c: &Config) -> Progress {
    serde_json::from_slice(&fs::read(c.directory.join("automatic.json")).unwrap()).unwrap()
}

#[test]
fn upgrade_restarts_and_flaps_coalesce_both_triggers_at_six_hours() {
    let (_dir, c, remote) = legacy_repository();
    let path = c.directory.join("automatic.json");
    // An existing cursor from the old executable also lacks a timestamp.
    save(
        &c.directory,
        &path,
        &json!({
            "destination": hash(&audience(&c)), "previous_tag":"previous", "pending":null
        }),
    )
    .unwrap();
    let tick = |at, merges: &[String], quiet| {
        cycle_at(
            &c,
            &remote,
            true,
            || Ok(stamp(at)),
            || Ok(observed(merges, quiet)),
            |_| panic!("early CI"),
            never,
        )
        .unwrap()
    };
    let mut merges = vec![advance(&c, &remote)];
    assert_eq!(tick(0, &merges, true)["remaining_seconds"], 21_600);
    let initial = fs::read(&path).unwrap();
    for n in 1..=10 {
        merges.push(advance(&c, &remote));
        let result = tick(1000 * n, &merges, n % 2 == 0);
        assert_eq!(result["issues"], n + 1);
        assert_eq!(result["state"], "cooldown");
    }
    // The latest maintenance commit can be included but cannot increase the count.
    let head = advance(&c, &remote);
    for quiet in [true, false] {
        let result = tick(21_599, &merges, quiet);
        assert_eq!(result["remaining_seconds"], 1);
        assert_eq!(result["issues"], 11);
    }
    assert_eq!(fs::read(&path).unwrap(), initial);
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());

    let time = Cell::new(21_600);
    let green = |sha: &str| {
        assert_eq!(sha, head);
        Ok(true)
    };
    let delivered = cycle_at(
        &c,
        &remote,
        true,
        || Ok(stamp(time.get())),
        || Ok(observed(&merges, false)),
        green,
        |tag, source, _| {
            assert_eq!(source.commit, head);
            let mut receipt = read(&receipt_path(&c, "previous")).unwrap().unwrap();
            receipt.tag = tag.into();
            receipt.source = source.clone();
            save(&c.directory, &receipt_path(&c, tag), &receipt)?;
            time.set(22_000);
            Ok(receipt)
        },
    )
    .unwrap();
    assert_eq!(delivered["state"], "delivered");
    assert_eq!(progress(&c).previous_tag, tag_name(&head));
    assert_eq!(tick(43_600, &merges, true)["issues"], 0);
    let next = advance(&c, &remote);
    merges.push(next.clone());
    assert_eq!(tick(43_599, &merges, true)["remaining_seconds"], 1);
    assert_eq!(
        tick(43_600, &merges, false)["state"],
        "waiting_for_merges_or_idle"
    );
    let due = cycle_at(
        &c,
        &remote,
        false,
        || Ok(stamp(43_600)),
        || Ok(observed(&merges, true)),
        |sha| Ok(sha == next),
        never,
    )
    .unwrap();
    assert_eq!(due["issues"], 1);
    assert_eq!(due["state"], "ready");
    assert_eq!(
        git(&c.root, &["ls-remote", "--tags", "--refs", &remote])
            .lines()
            .count(),
        1
    );
}

#[test]
fn clock_discontinuities_cannot_shorten_the_interval() {
    let (_dir, c, _) = repository();
    let remaining = |now, execute| progress(&c).cooldown(&c, now, execute).unwrap();
    assert_eq!(
        remaining(
            ReleaseTime {
                wall: Duration::MAX,
                ..stamp(1)
            },
            true
        ),
        21_599
    );
    assert_eq!(
        remaining(
            ReleaseTime {
                uptime: Duration::MAX,
                ..stamp(2)
            },
            true
        ),
        21_598
    );
    let rollback = ReleaseTime {
        wall: Duration::ZERO,
        ..stamp(10)
    };
    assert_eq!(remaining(rollback, false), 21_600);
    assert_eq!(remaining(stamp(21_599), false), 1);
    assert_eq!(remaining(rollback, true), 21_600);
    assert_eq!(remaining(stamp(21_600), true), 10);
    let reboot = ReleaseTime {
        uptime: Duration::from_secs(2),
        ..stamp(50_000)
    };
    assert_eq!(remaining(reboot, true), 21_600);
    let later = |age| ReleaseTime {
        wall: Duration::MAX,
        uptime: reboot.uptime + age,
    };
    assert_eq!(
        remaining(later(INTERVAL - Duration::from_nanos(1)), true),
        1
    );
    assert_eq!(remaining(later(INTERVAL), true), 0);
}

#[test]
fn unpublished_proposal_rechecks_activity_receipts_ci_and_tip_after_restart() {
    let (_dir, c, remote) = repository();
    let head = advance(&c, &remote);
    let fresh = || Ok(observed(std::slice::from_ref(&head), true));
    let calls = Cell::new(0);
    let status = cycle(
        &c,
        &remote,
        true,
        fresh,
        |_| {
            calls.set(calls.get() + 1);
            Ok(calls.get() == 1)
        },
        never,
    )
    .unwrap();
    assert_eq!(status["state"], "waiting_for_ci");
    let mut saved = progress(&c);
    let source = saved.pending.as_ref().unwrap().source.clone();
    saved.cooldown_start = None;
    save(&c.directory, &c.directory.join("automatic.json"), &saved).unwrap();
    let tick = |at| {
        cycle_at(
            &c,
            &remote,
            true,
            || Ok(stamp(at)),
            fresh,
            |_| panic!(),
            never,
        )
        .unwrap()
    };
    assert_eq!(tick(0)["remaining_seconds"], 21_600);
    assert_eq!(tick(21_599)["remaining_seconds"], 1);
    for (merges, idle) in [(vec![head.clone()], false), (vec![], true)] {
        let checked = Cell::new(false);
        let status = cycle(
            &c,
            &remote,
            true,
            || {
                if checked.get() {
                    Ok(observed(&merges, idle))
                } else {
                    fresh()
                }
            },
            |_| {
                checked.set(true);
                Ok(true)
            },
            never,
        );
        assert!(status.unwrap_err().contains("activity changed"));
    }
    assert_eq!(progress(&c).pending.unwrap().source, source);
    assert!(cycle(
        &c,
        &remote,
        true,
        fresh,
        |_| {
            advance(&c, &remote);
            Ok(true)
        },
        never
    )
    .unwrap_err()
    .contains("before publication"));
    assert!(git(&c.root, &["ls-remote", "--tags", &remote]).is_empty());
}

#[test]
fn ambiguous_upload_stays_on_the_published_object_even_after_six_hours() {
    let (_dir, c, remote) = repository();
    let head = advance(&c, &remote);
    let mut apple = super::super::super::tests::Apple::default();
    let tag = tag_name(&head);
    let result = cycle(
        &c,
        &remote,
        true,
        || Ok(observed(std::slice::from_ref(&head), true)),
        |_| Ok(true),
        |tag, source, _| {
            let mut r = read(&receipt_path(&c, "previous"))?.unwrap();
            r.tag = tag.into();
            r.source = source.clone();
            r.receipt = None;
            r.upload = WriteState::Pending {
                operation_id: "unknown".into(),
            };
            r.assignment = WriteState::NotStarted;
            save(&c.directory, &receipt_path(&c, tag), &r)?;
            Err("lost response".into())
        },
    );
    assert_eq!(result.unwrap_err(), "lost response");
    let before = progress(&c).pending.unwrap().source;
    let next = advance(&c, &remote);
    let result = cycle_at(
        &c,
        &remote,
        true,
        || Ok(stamp(99_000)),
        || Ok(observed(std::slice::from_ref(&next), true)),
        |_| panic!(),
        |name, source, _| {
            assert_eq!(source, &before);
            deliver(
                &c,
                name,
                &mut apple,
                || resolve(&c.root, &remote, name),
                |_| Ok(()),
                |_, _| panic!("must not rebuild"),
                || panic!(),
            )
        },
    );
    assert!(result.unwrap_err().contains("no automatic resend"));
    assert_eq!((apple.uploads, apple.assignments), (0, 0));
    assert_eq!(progress(&c).previous_tag, "previous");
    assert_eq!(progress(&c).pending.unwrap().source, before);
    assert!(
        remote_ref(&c.root, &remote, &format!("refs/tags/{}", tag_name(&next)))
            .unwrap()
            .is_none()
    );

    // Even a lost publication marker and deleted ref cannot authorize a fresh
    // release when there is already a receipt for the original attempt.
    let mut saved = progress(&c);
    saved.pending.as_mut().unwrap().published = false;
    save(&c.directory, &c.directory.join("automatic.json"), &saved).unwrap();
    git(&c.root, &["push", &remote, &format!(":refs/tags/{tag}")]);
    let result = cycle(
        &c,
        &remote,
        true,
        || Ok(observed(&[next.clone()], true)),
        |_| panic!(),
        never,
    );
    assert!(result.unwrap_err().contains("existing delivery attempt"));
    assert_eq!(progress(&c).pending.unwrap().source, before);
}
