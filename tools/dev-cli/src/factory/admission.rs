//! Admission predicates shared by the queue and the standalone Kani harness.
pub(super) fn rank(priority: u8, since: u64, now: u64, interval: u64) -> u64 {
    u64::from(priority).saturating_sub(now.saturating_sub(since) / interval)
}

pub(super) fn runner_fits(used: usize, limit: u32, model: bool, effort: bool) -> bool {
    used < limit as usize && model && effort
}

pub(super) fn slot(
    used: usize,
    limit: u32,
    busy: bool,
    conflict: bool,
    occupied: impl Fn(u32) -> bool,
) -> Result<u32, &'static str> {
    if busy {
        return Err("prior attempt still active");
    }
    // A reduced limit may leave high slots occupied. Count *all* live runs.
    if used >= limit as usize {
        return Err("global capacity exhausted");
    }
    if conflict {
        return Err("exclusive resource occupied");
    }
    (0..limit)
        .find(|&slot| !occupied(slot))
        .ok_or("global capacity exhausted")
}
