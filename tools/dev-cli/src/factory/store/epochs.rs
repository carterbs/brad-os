//! Read-only compatibility for the two historical BradOS policy transitions.
//! Each pin covers (last sequence, replayed pre-transition snapshot, prior policy,
//! next policy) from the separately verified legacy reducer. Never learn pins
//! from the database under verification or change persisted receipts.
use super::*;

const MAX: &str = "47ae5ae16b4e2a0d9203a2c65f5b631c2ab5e433de230fdf11ee0143711a6f0f";
const FIVE: &str = "19a2e353c3762768480e13b3e6ceb6b2e5c3e59cd67b980fd0dc7a1fbe42df67";

pub(super) struct History<'a> {
    current: Policy,
    // Last transition first. Only the statically known sequence and pin are trusted.
    steps: Vec<(u64, &'a str, Policy)>,
}

impl History<'_> {
    pub(super) fn load(tx: &Connection, current: &Policy) -> Result<Self, String> {
        let mut history = Self {
            current: current.clone(),
            steps: vec![],
        };
        for (table, last, pin) in [("five_epoch", 27, FIVE), ("luna_max_epoch", 20, MAX)] {
            let kind: Option<String> = tx
                .query_row(
                    "SELECT type FROM sqlite_schema WHERE name=? COLLATE NOCASE",
                    [table],
                    |r| r.get(0),
                )
                .optional()
                .map_err(error)?;
            let Some(kind) = kind else { continue };
            require(kind == "table", "invalid policy epoch table")?;
            let sql = format!("SELECT prior,target FROM {table} WHERE singleton=1 AND last_seq=? AND (SELECT count(*) FROM {table})=1");
            let (prior, target): (String, String) = tx
                .query_row(&sql, [last], |r| Ok((r.get(0)?, r.get(1)?)))
                .map_err(error)?;
            let old: Policy = serde_json::from_str(&prior).map_err(error)?;
            old.validate()?;
            require(
                target == hash(&history.current)
                    && serde_json::to_string(&old).map_err(error)? == prior,
                "invalid policy epoch chain",
            )?;
            history
                .steps
                .push((last, pin, std::mem::replace(&mut history.current, old)));
        }
        require(
            history.steps.last().is_none_or(|s| s.0 == 20),
            "missing first policy epoch",
        )?;
        Ok(history)
    }

    pub(super) fn policy(&self) -> &Policy {
        &self.current
    }

    pub(super) fn after(&mut self, seq: u64, state: &mut Snapshot) -> Result<(), String> {
        let Some((last, pin, next)) = self.steps.last() else {
            return Ok(());
        };
        if seq < *last {
            return Ok(());
        }
        require(
            seq == *last && hash(&(seq, &*state, &self.current, next)) == *pin,
            "unverified policy boundary",
        )?;
        let digest = hash(next);
        for issue in state.issues.values_mut() {
            issue.policy_digest = digest.clone();
        }
        self.current = self.steps.pop().unwrap().2;
        Ok(())
    }

    pub(super) fn finish(self) -> Result<(), String> {
        require(self.steps.is_empty(), "unreached policy boundary")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    fn record(tx: &Connection, table: &str, seq: u64, old: &Policy, next: &Policy) {
        tx.execute_batch(&format!(
            "CREATE TABLE {table}(singleton INTEGER,last_seq INTEGER,prior TEXT,target TEXT)"
        ))
        .unwrap();
        tx.execute(
            &format!("INSERT INTO {table} VALUES(1,?,?,?)"),
            params![seq, serde_json::to_string(old).unwrap(), hash(next)],
        )
        .unwrap();
    }

    #[test]
    fn history_is_read_only_and_rejects_wrong_boundaries() {
        let db = Connection::open_in_memory().unwrap();
        let mut current = policy();
        current
            .runners
            .get_mut("local")
            .unwrap()
            .efforts
            .insert("max".into());
        let mut middle = current.clone();
        middle.limit = 1;
        middle.runners.get_mut("local").unwrap().limit = 1;
        let mut first = middle.clone();
        first
            .runners
            .get_mut("local")
            .unwrap()
            .efforts
            .remove("max");
        History::load(&db, &current).unwrap().finish().unwrap();
        record(&db, "five_epoch", 27, &middle, &current);
        assert!(History::load(&db, &current).is_err());
        record(&db, "luna_max_epoch", 20, &first, &middle);
        db.execute_batch("PRAGMA query_only=ON").unwrap();
        assert!(History::load(&db, &middle).is_err());
        let mut chain = History::load(&db, &current).unwrap();
        assert_eq!(chain.policy(), &first);
        let mut state = decide(&Snapshot::default(), &agree(1), &first)
            .unwrap()
            .state;
        let before = state.clone();
        chain.after(19, &mut state).unwrap();
        assert!(chain.after(20, &mut state).is_err());
        assert!(chain.after(21, &mut state).is_err());
        assert_eq!(state, before);
        assert!(chain.finish().is_err());
    }

    #[test]
    fn exact_synthetic_transition_only_rebinds_the_policy() {
        let prior = policy();
        let mut next = prior.clone();
        next.runners
            .get_mut("local")
            .unwrap()
            .efforts
            .insert("max".into());
        let mut state = decide(&Snapshot::default(), &agree(1), &prior)
            .unwrap()
            .state;
        let mut expected = state.clone();
        expected.issues.get_mut(&1).unwrap().policy_digest = hash(&next);
        let pin = hash(&(20_u64, &state, &prior, &next));
        let mut history = History {
            current: prior,
            steps: vec![(20, &pin, next.clone())],
        };
        history.after(20, &mut state).unwrap();
        assert_eq!(state, expected);
        assert_eq!(history.policy(), &next);
        history.after(21, &mut state).unwrap();
        history.finish().unwrap();
    }

    #[test]
    fn invalid_epoch_metadata_is_not_an_ordinary_database() {
        let p = policy();
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE VIEW luna_max_epoch AS SELECT 1")
            .unwrap();
        assert!(History::load(&db, &p).is_err());
        for sql in [
            "UPDATE luna_max_epoch SET prior='{}'",
            "UPDATE luna_max_epoch SET prior=prior||' '",
            "UPDATE luna_max_epoch SET last_seq=19",
            "UPDATE luna_max_epoch SET singleton=2",
            "INSERT INTO luna_max_epoch SELECT * FROM luna_max_epoch",
            "DELETE FROM luna_max_epoch",
        ] {
            let db = Connection::open_in_memory().unwrap();
            record(&db, "luna_max_epoch", 20, &p, &p);
            db.execute_batch(sql).unwrap();
            assert!(History::load(&db, &p).is_err());
        }
    }
}
