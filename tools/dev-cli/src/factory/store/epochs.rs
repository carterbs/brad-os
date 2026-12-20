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

pub(super) fn routing_boundary(tx: &Connection) -> Result<Option<u64>, String> {
    let kind: Option<String> = tx
        .query_row(
            "SELECT type FROM sqlite_schema WHERE name='routing_epoch' COLLATE NOCASE",
            [],
            |r| r.get(0),
        )
        .optional()
        .map_err(error)?;
    let Some(kind) = kind else { return Ok(None) };
    require(kind == "table", "invalid routing epoch")?;
    tx.query_row("SELECT last_seq FROM routing_epoch WHERE singleton=1 AND last_seq>0 AND (SELECT COUNT(*) FROM routing_epoch)=1", [], |r|r.get(0)).map(Some).map_err(error)
}

pub(super) fn rebind(state: &mut Snapshot, next: &Policy) {
    let digest = hash(next);
    for issue in state.issues.values_mut() {
        issue.policy_digest.clone_from(&digest);
    }
}

impl Store {
    /// Offline export only. The original journal and policy are never replaced.
    pub fn export_task_routing(&self, destination: &Path) -> Result<Policy, String> {
        let next = self.policy.with_task_routing()?;
        self.backup(destination)?;
        let mut copy = Store::open_existing(destination, self.policy.clone())?;
        copy.verify_replay()?;
        let tx = copy
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(error)?;
        let (tx, mut state) = guard::before(tx, &self.policy, None)?;
        require(
            state.claims().is_empty() && state.pending.is_empty(),
            "drain outstanding work before cutover",
        )?;
        let queued: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM service_ingress WHERE consumed=0)",
                [],
                |r| r.get(0),
            )
            .map_err(error)?;
        require(!queued, "pending ingress")?;
        rebind(&mut state, &next);
        tx.execute_batch("CREATE TABLE routing_epoch(singleton INTEGER PRIMARY KEY CHECK(singleton=1), last_seq INTEGER NOT NULL CHECK(last_seq>0));
            INSERT INTO routing_epoch SELECT 1, MAX(seq) FROM inbox;").map_err(error)?;
        tx.execute(
            "UPDATE project SET policy=?,snapshot=? WHERE singleton=1",
            params![
                serde_json::to_string(&next).map_err(error)?,
                serde_json::to_string(&state).map_err(error)?
            ],
        )
        .map_err(error)?;
        tx.commit().map_err(error)?;
        drop(copy);
        Store::open_existing(destination, next.clone())?.verify_replay()?;
        Ok(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::factory::fixtures::{agree, policy};

    #[test]
    fn routing_export_preserves_receipts_and_requires_a_drained_copy() {
        let temp = tempfile::tempdir().unwrap();
        let mut old = policy();
        let runner = old.runners.get_mut("local").unwrap();
        runner.models.remove(&Model::Astra);
        runner.efforts.insert("max".into());
        let mut db = Store::open(&temp.path().join("source"), old.clone()).unwrap();
        db.service_init("test").unwrap();
        db.apply(&agree(1)).unwrap();
        assert!(db.export_task_routing(&temp.path().join("busy")).is_err());
        let mut request = agree(1);
        request.id = "cancel".into();
        request.actor = Actor::Provider;
        request.command = Command::Observe {
            run: 1,
            report: Report::Blocked("stopped".into()),
        };
        request.expected = Some(1);
        db.apply(&request).unwrap();
        let dest = temp.path().join("next");
        let next = db.export_task_routing(&dest).unwrap();
        assert_eq!(next.before_task_routing().unwrap(), old);
        assert!(next.with_task_routing().is_err());
        db.verify_replay().unwrap();
        let mut copy = Store::open_existing(&dest, next).unwrap();
        let mut seed = agree(2);
        let Command::Agree { routing, .. } = &mut seed.command else {
            unreachable!()
        };
        routing.by_kind.insert(
            Kind::Planning,
            Route {
                model: Model::Astra,
                effort: Some("high".into()),
            },
        );
        copy.apply(&seed).unwrap();
        copy.verify_replay().unwrap();
        assert_eq!(
            copy.snapshot().unwrap().issues[&2].tasks["plan"].spec.model,
            Model::Astra
        );
        copy.conn
            .execute("UPDATE routing_epoch SET last_seq=999", [])
            .unwrap();
        assert!(copy.verify_replay().is_err());
    }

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
