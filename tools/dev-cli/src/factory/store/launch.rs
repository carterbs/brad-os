//! One-shot local send fence. Missing rows (including legacy launches) prove nothing.
use super::*;

pub(crate) struct Evidence {
    pub key: String,
    pub tag: String,
    pub prompt: String,
    pub thread: Option<String>,
}

impl Store {
    // Reserved local send fence. This can never identify a provider session.
    pub(in crate::factory) const HOST_PR: &'static str = "host-pr";

    fn launch_tag(
        conn: &Connection,
        state: &Snapshot,
        run: u64,
        key: &str,
        prompt: &str,
    ) -> Result<String, String> {
        let r = &state.runs[&run];
        let raw: String = conn
            .query_row(
                "SELECT effect FROM outbox WHERE key=? AND sent=1 AND launch=?",
                params![key, run.to_string()],
                |row| row.get(0),
            )
            .map_err(error)?;
        Ok(hash(&(
            &state.project,
            key,
            run,
            r.issue,
            &r.key,
            r.revision,
            &r.runner,
            r.slot,
            r.assigned,
            r.parent,
            &r.resources,
            r.model,
            raw,
            prompt,
        )))
    }

    // The guarded executor has exclusive dispatch authority. Record its
    // preflight in the sent transaction. An empty digest cannot arm a turn.
    // The host arms its own PR and merge writes after successful preflight.
    // No marker is ever reconstructed from past outbox rows.
    pub(super) fn record_worker_claim(
        conn: &Connection,
        state: &Snapshot,
        key: &str,
        effect: &Effect,
    ) -> Result<(), String> {
        if matches!(effect, Effect::Merge { .. }) {
            conn.execute(
                "INSERT INTO service_merge(operation,effect,stage) VALUES(?,?,'claimed')",
                params![key, serde_json::to_string(effect).map_err(error)?],
            )
            .map_err(error)?;
            return Ok(());
        }
        let Effect::Launch { run, spec, .. } = effect else {
            return Ok(());
        };
        if spec.kind == Kind::Integration && spec.contract.is_none() {
            return Ok(());
        }
        let tag = Self::launch_tag(conn, state, *run, key, "")?;
        conn.execute(
            "INSERT INTO service_launch(operation,tag,prompt) VALUES(?,?,'')",
            params![key, tag],
        )
        .map_err(error)?;
        Ok(())
    }

    // A merge has no worker generation. Bind the marker to the exact outbox
    // effect, including the PR, issue head and integration base. A crash after
    // sealing but before the absence receipt must allow another seal only.
    fn merge_stage(&self, key: &str, effect: &Effect, next: &str) -> Result<bool, String> {
        require(
            matches!(effect, Effect::Merge { .. }),
            "expected guarded merge",
        )?;
        self.conn
            .execute(
                "UPDATE service_merge SET stage=?3 WHERE operation=?1 AND effect=?2
             AND (stage='claimed' OR (stage='sealed' AND ?3='sealed'))
             AND EXISTS(SELECT 1 FROM outbox WHERE key=?1 AND effect=?2
                        AND sent=1 AND retired=0 AND launch IS NULL)",
                params![key, serde_json::to_string(effect).map_err(error)?, next],
            )
            .map(|n| n == 1)
            .map_err(error)
    }

    pub(in crate::factory) fn arm_merge(&self, key: &str, effect: &Effect) -> Result<(), String> {
        require(
            self.merge_stage(key, effect, "armed")?,
            "merge is no longer awaiting preflight",
        )
    }

    pub(in crate::factory) fn seal_unsent_merge(
        &self,
        key: &str,
        effect: &Effect,
    ) -> Result<bool, String> {
        self.merge_stage(key, effect, "sealed")
    }

    pub(crate) fn prepare_launch(
        &self,
        state: &Snapshot,
        run: u64,
        key: &str,
        text: &str,
    ) -> Result<String, String> {
        let prompt = hash(&text);
        let tag = Self::launch_tag(&self.conn, state, run, key, &prompt)?;
        let initial = Self::launch_tag(&self.conn, state, run, key, "")?;
        let changed = self
            .conn
            .execute(
                "INSERT INTO service_launch(operation,tag,prompt)
          SELECT key,?2,?3 FROM outbox WHERE key=?1 AND sent=1 AND retired=0
          AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE operation=?1)
          ON CONFLICT(operation) DO UPDATE SET tag=excluded.tag,prompt=excluded.prompt
          WHERE service_launch.prompt='' AND service_launch.tag=?4
            AND service_launch.thread IS NULL AND service_launch.sealed=0",
                params![key, tag, prompt, initial],
            )
            .map_err(error)?;
        require(changed == 1, "launch is no longer pending")?;
        Ok(tag)
    }

    // Commit before even attempting turn/start. This transition and sealing
    // an unsent operation are mutually exclusive, including after a crash.
    pub(crate) fn arm_launch(&self, key: &str, tag: &str, thread: &str) -> Result<(), String> {
        let n=self.conn.execute("UPDATE service_launch SET thread=?3 WHERE operation=?1 AND tag=?2
            AND sealed=0 AND prompt<>'' AND thread IS NULL AND EXISTS(SELECT 1 FROM outbox WHERE key=?1 AND retired=0)",
            params![key,tag,thread]).map_err(error)?;
        require(n == 1, "launch already armed or retired")
    }

    pub(crate) fn launch_evidence(
        &self,
        state: &Snapshot,
        run: u64,
    ) -> Result<Option<Evidence>, String> {
        let r = &state.runs[&run];
        if r.session.is_some() || r.started.is_some() || r.stopped.is_some() {
            return Ok(None);
        }
        let row=self.conn.query_row("SELECT operation,tag,prompt,thread FROM service_launch JOIN outbox ON key=operation
          WHERE launch=? AND sent=1 AND NOT EXISTS(SELECT 1 FROM service_bindings b WHERE b.operation=outbox.key)",
          [run.to_string()],|r|Ok(Evidence{key:r.get(0)?,tag:r.get(1)?,prompt:r.get(2)?,thread:r.get(3)?})).optional().map_err(error)?;
        if let Some(e) = &row {
            if Self::launch_tag(&self.conn, state, run, &e.key, &e.prompt)? != e.tag {
                return Ok(None);
            }
        }
        Ok(row)
    }

    /// Public projection deliberately excludes thread, tag and prompt digest.
    pub fn launch_stage(&self, state: &Snapshot, run: u64) -> Result<&'static str, String> {
        require(state.runs.contains_key(&run), "unknown launch")?;
        Ok(match self.launch_evidence(state, run)? {
            None => "Unverified",
            Some(e) if e.thread.as_deref() == Some(Self::HOST_PR) => "AwaitingMatchingPr",
            Some(e)
                if e.thread.is_none()
                    && state.assigned_sources.contains_key(&run)
                    && state.issues[&state.runs[&run].issue]
                        .tasks
                        .get(&state.runs[&run].key)
                        .is_some_and(|task| task.spec.kind == Kind::Integration) =>
            {
                "BeforePrWrite"
            }
            Some(e) if e.thread.is_none() => "BeforeTurnStart",
            Some(_) => "AwaitingMatchingTurn",
        })
    }

    pub(crate) fn seal_unsent(&self, e: &Evidence) -> Result<bool, String> {
        self.conn.execute("UPDATE service_launch SET sealed=1 WHERE operation=?1 AND tag=?2 AND thread IS NULL
          AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE operation=?1)",params![e.key,e.tag]).map(|n|n==1).map_err(error)
    }
}

#[test]
fn legacy_integration_and_observations_have_no_preflight_proof() {
    let db = Connection::open_in_memory().unwrap();
    let mut spec = fixtures::spec();
    spec.kind = Kind::Integration;
    for effect in [
        Effect::Launch {
            run: 1,
            issue: 1,
            spec: Box::new(spec),
            runner: "local".into(),
            head: "base".into(),
            resume: None,
        },
        Effect::Observe { run: 1 },
    ] {
        // No schema or run exists, so any attempt to record a marker fails.
        Store::record_worker_claim(&db, &Snapshot::default(), "key", &effect).unwrap();
    }
}
