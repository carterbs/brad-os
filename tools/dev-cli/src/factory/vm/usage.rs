//! One meter per bound broker thread. Its lifetime follows the original
//! listener across executor recovery. Dropping the listener revokes access.
use super::*;
use std::cell::Cell;
pub(super) const LIMIT: Duration = Duration::from_secs(7200);
const ADMISSION: Duration = Duration::from_secs(1800);

#[derive(Default)]
pub(super) struct Usage(Cell<Duration>);

impl Usage {
    pub(super) fn remaining(&self) -> Duration {
        LIMIT.saturating_sub(self.0.get())
    }

    pub(super) fn admits(&self) -> bool {
        self.remaining() >= ADMISSION
    }

    pub(super) fn claim(&self) -> Occupied<'_> {
        Occupied(self, Instant::now())
    }

    fn charge(&self, duration: Duration) {
        self.0.set(self.0.get().saturating_add(duration));
    }
}

pub(super) struct Occupied<'a>(&'a Usage, Instant);
impl Drop for Occupied<'_> {
    fn drop(&mut self) {
        let duration = self.1.elapsed();
        self.0.charge(duration);
        eprintln!(
            "VM QA occupied_ms={} usage_remaining_ms={}",
            duration.as_millis(),
            self.0.remaining().as_millis()
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_occupied_time_counts_and_the_threshold_is_inclusive() {
        let usage = Usage::default();
        let other = Usage::default();
        let clock = Instant::now();
        for _ in 0..10 {
            assert!(usage.admits());
            assert_eq!(usage.remaining(), LIMIT);
        }
        usage.charge(Duration::from_secs(3000));
        usage.charge(Duration::from_secs(2400));
        assert_eq!(usage.remaining(), ADMISSION);
        assert!(usage.admits());
        drop(Occupied(&usage, clock - Duration::from_secs(1)));
        assert!(!usage.admits());
        usage.charge(LIMIT);
        assert_eq!(usage.remaining(), Duration::ZERO);
        assert_eq!(other.remaining(), LIMIT);
    }

    #[test]
    fn failed_jobs_still_pay_for_cleanup() {
        let meter = Usage::default();
        let fail = || -> io::Result<()> {
            let _occupied = meter.claim();
            std::thread::sleep(Duration::from_millis(2));
            Err(Error::other("failed clone"))
        };
        assert!(fail().is_err());
        assert!(meter.remaining() < LIMIT);
    }
}
