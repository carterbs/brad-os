//! Exhaustive finite protocol checks, independent of the reducer. No random seed,
//! depth cutoff, fairness assumption or provider calls. Run with
//! `cargo test -p dev-cli --lib factory::model -- --nocapture`.
//! Checked with rustc 1.100.1. Exact reachable counts below guard against
//! accidentally dropping transitions, e.g. eliminating remote starts during downtime.
//! This establishes safety only in these abstractions, not implementation
//! equivalence, eventual progress or correctness of real provider adapters.
use std::collections::{HashSet, VecDeque};
use std::hash::Hash;

fn explore<S: Copy + Eq + Hash + Default>(
    successors: impl Fn(S, &mut Vec<S>),
    safe: impl Fn(S) -> bool,
) -> Result<usize, (usize, S)> {
    let initial = S::default();
    let mut seen = HashSet::from([initial]);
    let mut todo = VecDeque::from([(initial, 0)]);
    let mut next = Vec::new();
    while let Some((state, depth)) = todo.pop_front() {
        if !safe(state) {
            return Err((depth, state));
        }
        successors(state, &mut next);
        for candidate in next.drain(..) {
            if seen.insert(candidate) {
                todo.push_back((candidate, depth + 1));
            }
        }
    }
    Ok(seen.len())
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
enum Approval {
    #[default]
    Absent,
    Agreed,
    Planned,
    Cancelled,
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
enum Local {
    #[default]
    Waiting,
    Pending,
    Sent,
    Confirmed,
    Done,
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
enum Provider {
    #[default]
    None,
    Running,
    Duplicate,
    Exited,
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
struct Task {
    generation: u8,
    prerequisite: u8,
    slot: u8,
    local: Local,
    provider: Provider,
}

impl Task {
    // A stop receipt is proof of exit for one generation only.
    fn stop(self, receipt: u8, accepted: bool) -> Self {
        if self.generation != receipt || self.provider != Provider::Exited {
            return self;
        }
        Self {
            local: if accepted {
                Local::Done
            } else {
                Local::Waiting
            },
            generation: self.generation,
            prerequisite: self.prerequisite,
            ..Self::default()
        }
    }
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
struct Queue {
    offline: bool,
    issues: [Approval; 2],
    // A -> B in issue 0, independent C in issue 1. At most two attempts each.
    tasks: [Task; 3],
}

impl Queue {
    fn safe(self, limit: u8) -> bool {
        self.tasks.iter().enumerate().all(|(i, t)| {
            let occupied = matches!(t.local, Local::Pending | Local::Sent | Local::Confirmed);
            t.slot <= limit
                && occupied == (t.slot != 0)
                && (t.slot == 0 || self.tasks[..i].iter().all(|x| x.slot != t.slot))
                && t.provider != Provider::Duplicate
                && (t.provider == Provider::None
                    || matches!(t.local, Local::Sent | Local::Confirmed))
                && (t.generation == 0
                    || matches!(self.issues[i / 2], Approval::Planned | Approval::Cancelled))
                && (i != 1
                    || t.generation == 0
                    || (self.tasks[0].local == Local::Done
                        && self.tasks[0].generation == t.prerequisite))
        })
    }

    fn successors(self, limit: u8, blind: bool, next: &mut Vec<Self>) {
        // Crash/restart loses the volatile response, never the send marker.
        next.push(Self {
            offline: !self.offline,
            ..self
        });
        if !self.offline {
            for (i, issue) in self.issues.iter().enumerate() {
                let mut changed = self;
                changed.issues[i] = match issue {
                    Approval::Absent => Approval::Agreed,
                    Approval::Agreed => Approval::Planned,
                    Approval::Planned => Approval::Cancelled,
                    Approval::Cancelled => continue,
                };
                next.push(changed);
            }
        }
        for (i, &task) in self.tasks.iter().enumerate() {
            let mut update = |new| {
                let mut changed = self;
                changed.tasks[i] = new;
                next.push(changed);
            };
            // An already sent operation can start even during downtime or cancellation.
            if task.local == Local::Sent && task.provider == Provider::None {
                update(Task {
                    provider: Provider::Running,
                    ..task
                });
            }
            if task.provider == Provider::Running {
                update(Task {
                    provider: Provider::Exited,
                    ..task
                });
            }
            if self.offline {
                continue;
            }
            let enabled = self.issues[i / 2] == Approval::Planned;
            match task.local {
                Local::Waiting
                    if enabled
                        && task.generation < 2
                        && (i != 1 || self.tasks[0].local == Local::Done) =>
                {
                    for slot in 1..=limit {
                        if self.tasks.iter().all(|t| t.slot != slot) {
                            update(Task {
                                local: Local::Pending,
                                slot,
                                generation: task.generation + 1,
                                prerequisite: if i == 1 { self.tasks[0].generation } else { 0 },
                                ..task
                            });
                        }
                    }
                }
                Local::Pending if enabled => update(Task {
                    local: Local::Sent,
                    ..task
                }),
                Local::Pending => update(Task {
                    local: Local::Waiting,
                    slot: 0,
                    ..task
                }),
                Local::Sent if task.provider == Provider::Running => {
                    // Lost receipt is stuttering. A successful lookup confirms ownership.
                    update(Task {
                        local: Local::Confirmed,
                        ..task
                    });
                    if blind {
                        update(Task {
                            provider: Provider::Duplicate,
                            ..task
                        });
                    }
                }
                _ => {}
            }
            for receipt in 1..=task.generation {
                for success in [true, false] {
                    let result = task.stop(receipt, success && enabled);
                    if receipt != task.generation {
                        assert_eq!(task, result);
                    }
                    assert_eq!(result.stop(receipt, success), result);
                    update(result);
                }
            }
        }
    }
}

#[test]
fn durable_claims_survive_interleavings() {
    for limit in 0..=2 {
        let count = explore(
            |q: Queue, n| q.successors(limit, false, n),
            |q| q.safe(limit),
        )
        .unwrap();
        assert_eq!(
            count,
            [32, 3744, 13728][usize::from(limit)],
            "capacity {limit}"
        );
    }
}

#[test]
fn blind_resend_counterexample() {
    // Agree, plan, reserve, send, remote start (receipt lost), blind resend.
    let (depth, q) = explore(|q: Queue, n| q.successors(1, true, n), |q| q.safe(1)).unwrap_err();
    assert_eq!(depth, 6);
    assert!(q.tasks.iter().any(|t| t.provider == Provider::Duplicate));
}

#[derive(Default, Copy, Clone, Debug, Eq, PartialEq, Hash)]
struct Delivery {
    head: [u8; 2],
    reviewed: [u8; 2],
    merged: [u8; 2],
    boundary: u8,
    frozen: u8,
    tested: u8,
    uploaded: u8,
    available: u8,
}

impl Delivery {
    fn successors(self, next: &mut Vec<Self>) {
        for i in 0..2 {
            if self.merged[i] != 0 {
                continue;
            }
            // CAS attempts for either parent, including stale candidates.
            for parent in 0..2 {
                if parent == self.head[i] {
                    let mut updated = self;
                    updated.head[i] = parent + 1;
                    next.push(updated);
                }
            }
            if self.head[i] != 0 {
                let mut reviewed = self;
                reviewed.reviewed[i] = self.head[i];
                next.push(reviewed);
                if self.reviewed[i] == self.head[i] {
                    let mut merged = self;
                    merged.merged[i] = self.head[i];
                    next.push(merged);
                }
            }
        }
        // Position in verified first-parent history abstracts commit identity.
        // Count trigger at two, or manual/idle trigger at one pending issue.
        let tip = self.merged.iter().filter(|&&sha| sha != 0).count() as u8;
        if self.frozen == 0 && tip > self.boundary {
            next.push(Self {
                frozen: tip,
                ..self
            });
        } else if self.frozen != 0 {
            next.push(Self {
                tested: self.frozen,
                ..self
            });
            if self.tested != 0 {
                next.push(Self {
                    uploaded: self.tested,
                    ..self
                });
            }
            if self.uploaded != 0 {
                next.push(Self {
                    available: self.uploaded,
                    ..self
                });
            }
            if self.available != 0 {
                next.push(Self {
                    boundary: self.available,
                    frozen: 0,
                    tested: 0,
                    uploaded: 0,
                    available: 0,
                    ..self
                });
            }
        }
        for s in next {
            assert!(s.boundary >= self.boundary);
            if s.boundary != self.boundary {
                assert_eq!(s.boundary, self.available);
            }
            if self.frozen != 0 && s.frozen != 0 {
                assert_eq!(self.frozen, s.frozen);
            }
        }
    }

    fn safe(self) -> bool {
        (0..2).all(|i| {
            self.merged[i] == 0
                || (self.merged[i] == self.reviewed[i] && self.reviewed[i] == self.head[i])
        }) && (self.frozen == 0 || self.frozen > self.boundary)
            && (self.tested == 0 || self.tested == self.frozen)
            && (self.uploaded == 0 || self.uploaded == self.tested)
            && (self.available == 0 || self.available == self.uploaded)
    }
}

#[test]
fn evidence_and_frozen_boundary_survive_new_commits() {
    let count = explore(Delivery::successors, Delivery::safe).unwrap();
    assert_eq!(count, 240);
}
