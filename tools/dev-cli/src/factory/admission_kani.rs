//! Standalone Kani harnesses. See tools/dev-cli/factory-kani.md.
mod admission;

#[kani::proof]
#[kani::unwind(6)]
fn first_fit_preserves_live_claims() {
    let mask: u8 = kani::any();
    kani::assume(mask < 32);
    let limit: u32 = kani::any();
    kani::assume(limit <= 5);
    let busy: bool = kani::any();
    let conflict: bool = kani::any();
    let used = mask.count_ones() as usize;
    let result = admission::slot(used, limit, busy, conflict, |s| mask & (1 << s) != 0);
    // The mask can include high slots left live after reducing capacity.
    assert_eq!(result.is_ok(), used < limit as usize && !busy && !conflict);
    if let Ok(slot) = result {
        assert!(slot < limit);
        let bit = 1u8 << slot;
        assert_eq!(mask & bit, 0);
        assert_eq!(mask & (bit - 1), bit - 1);
        let next = mask | bit;
        assert_eq!(next.count_ones() as usize, used + 1);
        assert!(next.count_ones() <= limit);
    }
}

#[kani::proof]
fn runner_eligibility_at_all_limits() {
    let used: usize = kani::any();
    let limit: u32 = kani::any();
    let model: bool = kani::any();
    let effort: bool = kani::any();
    let fits = admission::runner_fits(used, limit, model, effort);
    if fits {
        assert!(model && effort);
        assert!(used + 1 <= limit as usize);
    } else if model && effort {
        assert!(used >= limit as usize);
    }
}

#[kani::proof]
fn aging_reaches_highest_priority() {
    let priority: u8 = kani::any();
    kani::assume(priority <= 3);
    let since: u64 = kani::any();
    let now: u64 = kani::any();
    let rank = admission::rank(priority, since, now, 60);
    assert!(rank <= u64::from(priority));
    if now < since {
        assert_eq!(rank, u64::from(priority));
    } else {
        assert_eq!(rank == 0, now - since >= 60 * u64::from(priority));
    }
}
