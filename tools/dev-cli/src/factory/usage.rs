//! Metering streams are scoped to (provider, session), even across resume.
//! The adapter supplies sanitized identifiers and monetary amounts in millionths
//! of the declared currency. Estimates use the named immutable price schedule.
use super::*;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Usage {
    streams: BTreeMap<String, BTreeMap<String, BTreeMap<u64, Sample>>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Sample {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex: Option<super::meter::Turn>,
    pub run: u64,
    pub source: String,
    pub session: String,
    /// One-based sequence across all attempts on the same session.
    pub seq: u64,
    pub cumulative: bool,
    pub included_cached: bool,
    pub included_reasoning: bool,
    pub currency: String,
    pub price_version: String,
    pub counters: Counters,
    pub missing: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Counters {
    pub input: Option<u64>,
    pub cached: Option<u64>,
    pub output: Option<u64>,
    pub reasoning: Option<u64>,
    pub duration_ms: Option<u64>,
    pub charged: Option<u64>,
    pub estimated: Option<u64>,
}

impl Counters {
    fn combine(&self, other: &Self, f: fn(u64, u64) -> Option<u64>) -> Result<Self, String> {
        let op = |a: Option<u64>, b: Option<u64>| match a.zip(b) {
            Some((x, y)) => f(x, y).map(Some).ok_or("usage overflow or counter reset"),
            None => Ok(None),
        };
        Ok(Self {
            input: op(self.input, other.input)?,
            cached: op(self.cached, other.cached)?,
            output: op(self.output, other.output)?,
            reasoning: op(self.reasoning, other.reasoning)?,
            duration_ms: op(self.duration_ms, other.duration_ms)?,
            charged: op(self.charged, other.charged)?,
            estimated: op(self.estimated, other.estimated)?,
        })
    }
}

impl Usage {
    pub fn samples(&self) -> impl Iterator<Item = &Sample> {
        self.streams
            .values()
            .flat_map(|v| v.values())
            .flat_map(|s| s.values())
    }

    pub fn record(&mut self, s: Sample) -> Result<(), String> {
        if s.seq == 0
            || [&s.session, &s.source, &s.currency, &s.price_version]
                .iter()
                .any(|x| x.trim().is_empty())
        {
            return Err("invalid usage scope".into());
        }
        let c = &s.counters;
        if [
            c.input,
            c.cached,
            c.output,
            c.reasoning,
            c.duration_ms,
            c.charged,
            c.estimated,
        ]
        .contains(&None)
            && s.missing.as_deref().unwrap_or_default().trim().is_empty()
        {
            return Err("missing usage needs a reason".into());
        }
        if let Some(stream) = self.streams.get(&s.source).and_then(|x| x.get(&s.session)) {
            if let Some(old) = stream.get(&s.seq) {
                return if old == &s {
                    Ok(())
                } else {
                    Err("conflicting usage receipt".into())
                };
            }
            // Compare across unavailable readings too. An out-of-order receipt
            // must sit between all earlier and later measured counters.
            for old in stream.values() {
                if old
                    .codex
                    .as_ref()
                    .zip(s.codex.as_ref())
                    .is_some_and(|(a, b)| a.id == b.id)
                {
                    return Err("duplicate Codex turn".into());
                }
                if old.cumulative != s.cumulative
                    || old.included_cached != s.included_cached
                    || old.included_reasoning != s.included_reasoning
                    || old.currency != s.currency
                {
                    return Err("usage stream changed units".into());
                }
                if s.cumulative {
                    let (later, earlier) = if s.seq > old.seq {
                        (c, &old.counters)
                    } else {
                        (&old.counters, c)
                    };
                    later.combine(earlier, u64::checked_sub)?;
                }
            }
        }
        self.streams
            .entry(s.source.clone())
            .or_default()
            .entry(s.session.clone())
            .or_default()
            .insert(s.seq, s);
        Ok(())
    }

    /// Aggregate any group of run IDs. Unknown fields propagate individually.
    /// Missing runs and sequence gaps cannot be attributed as zero-cost work.
    pub fn totals(&self, runs: impl IntoIterator<Item = u64>) -> Result<Counters, String> {
        let selected: BTreeSet<_> = runs.into_iter().collect();
        let mut seen = BTreeSet::new();
        let mut units = None;
        let mut total: Option<Counters> = None;
        for stream in self.streams.values().flat_map(|sessions| sessions.values()) {
            for s in stream.values().filter(|s| selected.contains(&s.run)) {
                seen.insert(s.run);
                let current = (&s.currency, s.included_cached, s.included_reasoning);
                if units.replace(current).is_some_and(|old| old != current) {
                    return Err("incompatible usage units".into());
                }
                let delta = if s.seq > 1 {
                    match stream.get(&(s.seq - 1)) {
                        Some(prev) if s.cumulative => {
                            s.counters.combine(&prev.counters, u64::checked_sub)?
                        }
                        Some(_) => s.counters.clone(),
                        None => Counters::default(),
                    }
                } else {
                    s.counters.clone()
                };
                total = Some(match total {
                    Some(before) => before.combine(&delta, u64::checked_add)?,
                    None => delta,
                });
            }
        }
        Ok(if seen == selected {
            total.unwrap_or_default()
        } else {
            Counters::default()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(seq: u64, input: u64) -> Sample {
        Sample {
            codex: None,
            run: seq,
            source: "local".into(),
            session: "s".into(),
            seq,
            cumulative: true,
            included_cached: true,
            included_reasoning: false,
            currency: "USD".into(),
            price_version: "v1".into(),
            counters: Counters {
                input: Some(input),
                estimated: Some(input),
                ..Default::default()
            },
            missing: Some("subscription".into()),
        }
    }

    #[test]
    fn resume_reorders_without_double_charging() {
        let mut usage = Usage::default();
        usage.record(sample(2, 80)).unwrap();
        assert_eq!(usage.totals([2]).unwrap(), Counters::default());
        usage.record(sample(1, 35)).unwrap();
        usage.record(sample(2, 80)).unwrap();
        let restored: Usage =
            serde_json::from_str(&serde_json::to_string(&usage).unwrap()).unwrap();
        let resumed = restored.totals([2]).unwrap();
        assert_eq!(resumed.input, Some(45));
        assert_eq!(resumed.estimated, Some(45));
        assert_eq!(resumed.charged, None);
        assert_eq!(restored.totals([1, 2, 2]).unwrap().estimated, Some(80));
        assert_eq!(restored.totals([1, 2, 3]).unwrap().estimated, None);
        assert_eq!(restored.totals([]).unwrap(), Counters::default());
    }

    #[test]
    fn conflicting_sample_reset_and_semantics_changes_are_atomic() {
        let mut usage = Usage::default();
        usage.record(sample(2, 30)).unwrap();
        let before = usage.clone();
        let mut incremental = sample(3, 45);
        incremental.cumulative = false;
        let mut missing = sample(3, 45);
        missing.missing = None;
        for invalid in [
            sample(2, 31),
            sample(3, 25),
            sample(1, 35),
            incremental,
            missing,
        ] {
            assert!(usage.record(invalid).is_err());
            assert_eq!(usage, before);
        }
    }

    #[test]
    fn incremental_and_independent_streams_check_arithmetic_and_units() {
        let mut usage = Usage::default();
        for seq in 1..=2 {
            let mut reading = sample(seq, 10);
            reading.cumulative = false;
            usage.record(reading).unwrap();
        }
        assert_eq!(usage.totals([1, 2]).unwrap().input, Some(20));
        let mut other = sample(3, u64::MAX);
        other.source = "cloud".into();
        other.seq = 1;
        usage.record(other.clone()).unwrap();
        assert!(usage.totals([1, 3]).is_err());
        other.session = "other".into();
        other.currency = "EUR".into();
        other.run = 4;
        usage.record(other).unwrap();
        assert!(usage.totals([1, 4]).is_err());
    }

    #[test]
    fn unavailable_baseline_does_not_authorize_attribution() {
        let mut usage = Usage::default();
        usage.record(sample(1, 10)).unwrap();
        let mut gap = sample(2, 30);
        gap.counters.input = None;
        usage.record(gap).unwrap();
        usage.record(sample(3, 50)).unwrap();
        assert_eq!(usage.totals([3]).unwrap().input, None);
        assert_eq!(usage.totals([3]).unwrap().estimated, Some(20));
    }

    proptest::proptest! {
        #[test]
        fn cumulative_telescopes(deltas in proptest::collection::vec(0u16..1000,1..30)) {
            let mut sum=0;
            let mut usage=Usage::default();
            let readings: Vec<_>=deltas.iter().enumerate().map(|(i,d)|{
                sum+=u64::from(*d);
                sample(i as u64+1,sum)
            }).collect();
            for s in readings.into_iter().rev() {usage.record(s).unwrap();}
            let total=usage.totals(1..=deltas.len() as u64).unwrap();
            proptest::prop_assert_eq!(total.input,Some(sum));
        }
    }
}
