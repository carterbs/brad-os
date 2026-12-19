//! Thread-scoped Codex metering. Finalize turns serially after all notifications.
//! New threads start from zero. Restore the durable history before a resume.
//! Store raw cumulative readings alongside per-turn increments, so changes in
//! model, price or turn duration never reprice the preceding turn.
use super::{Counters, Sample, Snapshot, Usage};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{cell::RefCell, collections::BTreeMap};

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RateCard {
    pub version: String,
    pub models: BTreeMap<String, Rates>,
}

/// USD millionths per million tokens. Output includes reasoning.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rates {
    pub input: u64,
    pub cached: u64,
    pub output: u64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Turn {
    pub id: String,
    pub model: String,
    total: Option<Tokens>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Tokens {
    input_tokens: u64,
    cached_input_tokens: u64,
    output_tokens: u64,
    reasoning_output_tokens: u64,
    total_tokens: u64,
    #[serde(default)]
    cache_write_input_tokens: u64,
}

impl Tokens {
    fn delta(self, base: Self) -> Option<Self> {
        let diff = Self {
            input_tokens: self.input_tokens.checked_sub(base.input_tokens)?,
            cached_input_tokens: self
                .cached_input_tokens
                .checked_sub(base.cached_input_tokens)?,
            output_tokens: self.output_tokens.checked_sub(base.output_tokens)?,
            reasoning_output_tokens: self
                .reasoning_output_tokens
                .checked_sub(base.reasoning_output_tokens)?,
            total_tokens: self.total_tokens.checked_sub(base.total_tokens)?,
            cache_write_input_tokens: self
                .cache_write_input_tokens
                .checked_sub(base.cache_write_input_tokens)?,
        };
        (diff.input_tokens.checked_add(diff.output_tokens)? == diff.total_tokens
            && diff.cached_input_tokens <= diff.input_tokens
            && diff.reasoning_output_tokens <= diff.output_tokens)
            .then_some(diff)
    }
    fn estimate(self, r: &Rates) -> Option<u64> {
        if self.cache_write_input_tokens != 0 {
            return None;
        }
        let uncached = self.input_tokens.checked_sub(self.cached_input_tokens)?;
        let amount = u128::from(uncached) * u128::from(r.input)
            + u128::from(self.cached_input_tokens) * u128::from(r.cached)
            + u128::from(self.output_tokens) * u128::from(r.output);
        u64::try_from(amount.checked_add(500_000)? / 1_000_000).ok()
    }
}

#[derive(Default, Debug)]
pub struct Meter {
    rates: Option<RateCard>,
    readings: BTreeMap<(String, String), Option<Tokens>>,
    finalized: RefCell<BTreeMap<String, Vec<Sample>>>,
}

impl Meter {
    pub fn restore(usage: &Usage) -> Self {
        let mut meter = Self::default();
        for s in usage.samples().filter(|s| s.source == "codex") {
            meter
                .finalized
                .get_mut()
                .entry(s.session.clone())
                .or_default()
                .push(s.clone());
        }
        meter
    }

    pub fn with_rates(mut self, rates: RateCard) -> Self {
        self.rates = Some(rates);
        self
    }

    pub fn event(&mut self, msg: &Value) {
        if msg["method"] != "thread/tokenUsage/updated" {
            return;
        }
        let p = &msg["params"];
        let (Some(thread), Some(turn)) = (p["threadId"].as_str(), p["turnId"].as_str()) else {
            return;
        };
        let reading = Tokens::deserialize(&p["tokenUsage"]["total"])
            .ok()
            .and_then(|t| t.delta(Tokens::default()));
        // Ignore delayed lower counters. Incomparable or malformed snapshots
        // cannot safely support attribution, including on the following turn.
        self.readings
            .entry((thread.into(), turn.into()))
            .and_modify(|previous| {
                *previous = match (*previous, reading) {
                    (Some(a), Some(b)) if b.delta(a).is_some() => Some(b),
                    (Some(a), Some(b)) if a.delta(b).is_some() => Some(a),
                    _ => None,
                };
            })
            .or_insert(reading);
    }

    /// Seal once per provider turn. A duplicate cannot move the baseline.
    pub fn sample(
        &self,
        run: u64,
        thread: &str,
        turn: &str,
        model: &str,
        duration_ms: Option<u64>,
    ) -> Sample {
        let mut history = self.finalized.borrow_mut();
        let stream = history.entry(thread.into()).or_default();
        if let Some(s) = stream
            .iter()
            .find(|s| s.codex.as_ref().is_some_and(|t| t.id == turn))
        {
            return s.clone();
        }
        let (seq, base) = match stream.last() {
            None => (1, Some(Tokens::default())),
            Some(s) => (
                s.seq.saturating_add(1),
                s.codex.as_ref().and_then(|t| t.total),
            ),
        };
        // A lower late receipt must never become the next baseline. This
        // holds across gaps as well as immediately after a counter reset.
        let high_water = stream.iter().rev().find_map(|s| s.codex.as_ref()?.total);
        let total = self
            .readings
            .get(&(thread.into(), turn.into()))
            .copied()
            .flatten()
            .filter(|t| high_water.is_none_or(|old| t.delta(old).is_some()));
        let delta = total.zip(base).and_then(|(a, b)| a.delta(b));
        let rates = self.rates.as_ref().filter(|c| !c.version.trim().is_empty());
        let estimated = delta.and_then(|d| d.estimate(rates?.models.get(model)?));
        let mut missing = vec!["provider charge unavailable"];
        if estimated.is_none() {
            missing.push("no applicable price or complete usage");
        }
        if delta.is_none() {
            missing.push("missing or inconsistent thread counters");
        }
        if duration_ms.is_none() {
            missing.push("duration unavailable");
        }
        let sample = Sample {
            run,
            source: "codex".into(),
            session: thread.into(),
            seq,
            cumulative: false,
            included_cached: true,
            included_reasoning: true,
            currency: "USD".into(),
            price_version: rates.map_or("unpriced", |c| &c.version).into(),
            codex: Some(Turn {
                id: turn.into(),
                model: model.into(),
                total,
            }),
            counters: Counters {
                input: delta.map(|t| t.input_tokens),
                cached: delta.map(|t| t.cached_input_tokens),
                output: delta.map(|t| t.output_tokens),
                reasoning: delta.map(|t| t.reasoning_output_tokens),
                duration_ms,
                estimated,
                charged: None,
            },
            missing: Some(missing.join(", ")),
        };
        stream.push(sample.clone());
        sample
    }
}

/// One issue owns its PR. Historical runs remain grouped under the task key
/// even if the current graph has replaced it. Unknown totals stay null.
pub fn report(state: &Snapshot) -> Value {
    let mut turns: BTreeMap<u64, Vec<Value>> = BTreeMap::new();
    for s in state.usage.samples() {
        let Some(t) = &s.codex else { continue };
        turns.entry(s.run).or_default().push(json!({
            "thread":s.session,"turn":t.id,"model":t.model,"counters":s.counters,
            "currency":s.currency,"price_version":s.price_version,"missing":s.missing
        }));
    }
    let totals = |runs: Vec<u64>| match state.usage.totals(runs) {
        Ok(c) => json!(c),
        Err(error) => json!({"error":error}),
    };
    let mut issues = json!({});
    for (id, issue) in &state.issues {
        let mut tasks = json!({});
        let mut groups: BTreeMap<&str, Vec<u64>> = BTreeMap::new();
        for key in issue.tasks.keys() {
            groups.entry(key).or_default();
        }
        for (&rid, run) in state.runs.iter().filter(|(_, r)| r.issue == *id) {
            groups.entry(&run.key).or_default().push(rid);
        }
        let issue_totals = totals(groups.values().flatten().copied().collect());
        for (key, ids) in groups {
            let mut runs = json!({});
            for &rid in &ids {
                let r = &state.runs[&rid];
                runs[rid.to_string()] = json!({"model":r.model,"runner":r.runner,
                  "assigned":r.assigned,"started":r.started,"stopped":r.stopped,
                  "revision":r.revision,"waited":r.waited,"totals":totals(vec![rid]),
                  "turns":turns.remove(&rid).unwrap_or_default()});
            }
            tasks[key] = json!({"runs":runs,"totals":totals(ids)});
        }
        issues[id.to_string()] = json!({"pr":issue.pr,"tasks":tasks,"totals":issue_totals});
    }
    json!({"project":state.project,"issues":issues,"totals":totals(state.runs.keys().copied().collect()),
    "money_unit":"millionths","estimated":"API equivalent","charged":"provider charge"})
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(thread: &str, turn: &str, n: u64) -> Value {
        json!({"method":"thread/tokenUsage/updated","params":{"threadId":thread,"turnId":turn,
            "tokenUsage":{"last":{"inputTokens":1},"total":{"inputTokens":n*10,"cachedInputTokens":n*3,
            "outputTokens":n*4,"reasoningOutputTokens":n,"totalTokens":n*14}}}})
    }

    #[test]
    fn thread_total_survives_replay_resume_and_reordering() {
        let mut meter = Meter::default();
        meter.event(&event("t", "1", 2));
        meter.event(&event("t", "1", 1));
        meter.event(&event("other", "1", 5));
        let first = meter.sample(5, "t", "1", "m", Some(20));
        assert_eq!(first.counters.input, Some(20));
        assert_eq!(
            meter.sample(8, "other", "1", "m", None).counters.input,
            Some(50)
        );
        let mut usage = Usage::default();
        usage.record(first.clone()).unwrap();
        let mut restarted = Meter::restore(&usage);
        assert_eq!(first, restarted.sample(5, "t", "1", "m", Some(20)));
        restarted.event(&event("t", "2", 3));
        restarted.event(&event("t", "2", 3));
        let second = restarted.sample(9, "t", "2", "m", Some(7));
        assert_eq!(second.seq, 2);
        assert_eq!(second.counters.input, Some(10));
        assert_eq!(second.counters.cached, Some(3));
        assert_eq!(second.counters.output, Some(4));
        assert_eq!(second.counters.reasoning, Some(1));
        usage.record(second.clone()).unwrap();
        usage.record(second).unwrap();
        let total = usage.totals([5, 9]).unwrap();
        assert_eq!(total.duration_ms, Some(27));
        assert_eq!(total.input, Some(30));
        assert_eq!(total.charged, None);
    }

    #[test]
    fn missing_or_reset_baseline_never_charges_another_turn() {
        let mut m = Meter::default();
        m.event(&json!({"method":"other"}));
        assert_eq!(
            m.sample(1, "t", "a", "m", None).counters,
            Counters::default()
        );
        for (i, reading, expected) in [
            (2, 4, None),
            (3, 5, Some(10)),
            (4, 1, None),
            (5, 2, None),
            (6, 6, None),
            (7, 7, Some(10)),
        ] {
            let turn = i.to_string();
            m.event(&event("t", &turn, reading));
            let s = m.sample(i, "t", &turn, "m", None);
            assert_eq!(s.counters.input, expected);
            assert!(s.missing.is_some());
        }
        let mut invalid = event("t", "bad", 2);
        invalid["params"]["tokenUsage"]["total"]["cachedInputTokens"] = json!(100);
        m.event(&invalid);
        assert_eq!(m.sample(8, "t", "bad", "m", None).counters.input, None);
    }

    #[test]
    fn report_estimates_only_once_and_keeps_charge_unknown() {
        let mut state = super::super::decide(
            &Snapshot::default(),
            &super::super::fixtures::agree(1),
            &super::super::fixtures::policy(),
        )
        .unwrap()
        .state;
        let mut m = Meter::default().with_rates(RateCard {
            version: "v1".into(),
            models: BTreeMap::from([(
                "m".into(),
                Rates {
                    input: 2_000_000,
                    cached: 1_000_000,
                    output: 4_000_000,
                },
            )]),
        });
        m.event(&event("t", "a", 1));
        let s = m.sample(1, "t", "a", "m", None);
        state.usage.record(s.clone()).unwrap();
        assert_eq!(s.counters.estimated, Some(33));
        assert!(state.usage.record(Sample { seq: 2, ..s }).is_err());
        let root = report(&state);
        assert_eq!(root["totals"]["estimated"], 33);
        assert!(root["totals"]["charged"].is_null());
        let turn = &root["issues"]["1"]["tasks"]["plan"]["runs"]["1"]["turns"][0];
        assert_eq!(turn["turn"], "a");
        assert_eq!(turn["model"], "m");
        assert_eq!(turn["counters"]["estimated"], 33);
    }

    proptest::proptest! {
        #[test]
        fn repeated_restores_preserve_one_thread_total(increments in proptest::collection::vec(0u16..1000,1..20)) {
            let mut usage=Usage::default();
            let mut n=0;
            for (index,increment) in increments.iter().enumerate() {
                let mut meter=Meter::restore(&usage);
                let turn=index.to_string();
                n+=u64::from(*increment);
                meter.event(&event("t",&turn,n));
                let sample=meter.sample(index as u64+1,"t",&turn,"m",None);
                usage.record(sample.clone()).unwrap();
                usage.record(sample).unwrap();
            }
            let totals=usage.totals(1..=increments.len() as u64).unwrap();
            proptest::prop_assert_eq!(totals.input,Some(n*10));
            proptest::prop_assert_eq!(totals.output,Some(n*4));
        }
    }
}
