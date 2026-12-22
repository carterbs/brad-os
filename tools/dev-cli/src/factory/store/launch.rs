//! One-shot local send fence. Missing rows (including legacy launches) prove nothing.
use super::*;

pub(crate) struct Evidence {
    pub key: String,
    pub tag: String,
    pub prompt: String,
    pub thread: Option<String>,
}

impl Store {
    fn launch_tag(
        &self,
        state: &Snapshot,
        run: u64,
        key: &str,
        prompt: &str,
    ) -> Result<String, String> {
        let r = &state.runs[&run];
        let raw: String = self
            .conn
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

    pub(crate) fn prepare_launch(
        &self,
        state: &Snapshot,
        run: u64,
        key: &str,
        text: &str,
    ) -> Result<String, String> {
        let prompt = hash(&text);
        let tag = self.launch_tag(state, run, key, &prompt)?;
        let changed = self
            .conn
            .execute(
                "INSERT INTO service_launch(operation,tag,prompt)
          SELECT key,?2,?3 FROM outbox WHERE key=?1 AND sent=1 AND retired=0
          AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE operation=?1)",
                params![key, tag, prompt],
            )
            .map_err(error)?;
        require(changed == 1, "launch is no longer pending")?;
        Ok(tag)
    }

    // Commit before even attempting turn/start. This transition and sealing
    // an unsent operation are mutually exclusive, including after a crash.
    pub(crate) fn arm_launch(&self, key: &str, tag: &str, thread: &str) -> Result<(), String> {
        let n=self.conn.execute("UPDATE service_launch SET thread=?3 WHERE operation=?1 AND tag=?2
            AND sealed=0 AND thread IS NULL AND EXISTS(SELECT 1 FROM outbox WHERE key=?1 AND retired=0)",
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
            if self.launch_tag(state, run, &e.key, &e.prompt)? != e.tag {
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
            Some(e) if e.thread.is_none() => "BeforeTurnStart",
            Some(_) => "AwaitingMatchingTurn",
        })
    }

    pub(crate) fn seal_unsent(&self, e: &Evidence) -> Result<bool, String> {
        self.conn.execute("UPDATE service_launch SET sealed=1 WHERE operation=?1 AND tag=?2 AND thread IS NULL
          AND NOT EXISTS(SELECT 1 FROM service_bindings WHERE operation=?1)",params![e.key,e.tag]).map(|n|n==1).map_err(error)
    }
}
