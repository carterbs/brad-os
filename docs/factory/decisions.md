# Factory decision register

As of 23 December 2026. These numbers follow the design conversation. Keep superseded entries traceable when a decision changes. [Architecture](README.md) explains scope.

| ID | Status | Decision and consequence |
| --- | --- | --- |
| 01 | Accepted | Dot is the foreman. Use the existing conversation and task surfaces. Local Luna can bridge Mac-only tools. Prefer direct MCP access if verified. |
| 02 | Accepted | A deterministic Rust service owns the queue, dependencies, dispatch, capacity, retries and recovery. No inference on the scheduling path. SQLite stores the local backlog. |
| 03 | Revised and accepted | An issue describes one outcome. Code requires one PR. Evidence-only work can finish as `Verified` without a release input. Tasks are individual assignments. Each task can have multiple runs, at most one active at once. A session may be resumed. [Private artifacts](artifacts.md) finish as Verified and Dot can request a revision without human review. |
| 04 | Revised and accepted | Isolate task branches from an issue branch. Prepare changes in parallel. Serialize only the conditional issue ref update. Workers resolve conflicts. A clean advance of protected integration preserves the unchanged candidate and its evidence before and after publication. The trusted BradOS executor verifies the combined head and opens or reuses the PR. Workers retain responsibility for their own commits. Only the [trusted reconciliation executor](../../tools/dev-cli/factory-cli.md#held-issue-reconciliation) may publish a two-parent resolution onto a held issue branch. |
| 05 | Accepted | Dot captures agreed intent, acceptance criteria and constraints. Sol plans with repository context. No issue exists before owner agreement. |
| 06 | Accepted | Start after deterministic validation. No inference to approve a valid plan. Escalate material ambiguity or a scope change. |
| 07 | Revised for local service | Store approved work independently of the execution rules. Recompute the host delivery graph and routes under the current authenticated deployment before admitting work. Sol proposes task kinds. Rust uses role defaults unless Dot overrides model and effort on agreement or before a future attempt within runner policy. A planner response cannot override routing. Measure every assignment and run, including planning, review, failures and repairs. |
| 08 | Accepted | Classify failures. Retry confirmed execution or infrastructure failures on the same model within bounds. Review and verification are normal work. Dot handles blockers. No automatic model upgrade. |
| 09 | Interface accepted | Program against an agent runtime interface. The local service uses the pinned Codex App Server over loopback. Notifications trigger fresh reads. Other environments need separate qualification. |
| 10 | Revised and accepted | Sol selects any independent review tasks. State the defect each should catch. No mandatory model review per task or PR. The assigned worker judges test relevance and evidence sufficiency against the approved outcome. The host authenticates claims and enforces ownership, scope, required review and merge gates. Escalate disputed or ambiguous decisions to the foreman. |
| 11 | Accepted | Authorize guarded merge requests only for qualifying PRs. Enable writes explicitly with `--protected-merge`. Otherwise observe GitHub. Dot decides exceptions without owner review. Only a product intent change requires renewed owner agreement. |
| 12 | Accepted | Verified integration merges count toward automatic internal TestFlight delivery. The host tags the latest green integration commit at the policy threshold or after the idle interval with new work. |
| 13 | Accepted | Only host-created and recorded tag objects can trigger automatic delivery. An operator can also explicitly request one tag. Both use the same CI, signing and internal delivery checks. |
| 14 | Principle accepted, transport proposed | A durable event log records facts. Dot decides what deserves attention. Prefer MCP Events with Secure MCP Tunnel if supported together. |
| 15 | Accepted | Anyone working for the factory may submit a proposal. Dot curates and deduplicates. Only the owner's explicit agreement promotes it into an issue. |
| 16 | Accepted | Dot interprets the owner's answer in their conversation. One authenticated foreman action records agreement and submits the exact proposal for planning. No operator registration, copied chat or second owner confirmation. See [foreman agreement](scheduler.md#foreman-agreement). |
| 17 | Accepted | Dot records explicit owner rejections as durable, private history containing exact idea text, concise rationale, UTC decision date and a stable reference. Rejection never creates runnable work or wakes Dot. Revisit only a material revision as a fresh proposal with fresh owner approval; keep transcripts out of storage. See [foreman agreement](scheduler.md#foreman-agreement). |

## Open decisions

| Decide before | Question | Suggested starting point |
| --- | --- | --- |
| First dispatch | Which work can leave the Mac, and which models, efforts and runtime capabilities are available per environment? | Explicit project allowlist. Keep personal data local. Block unsupported assignments. |
| Parallel dispatch | What capacity, fairness, overlap and resource budgets apply? | Start small with one shared run limit, per-runner limits, age-based priority and exclusive resource claims. Measure queue time and waste. |
| Unattended operation | How many retries, how long before checking a silent session, and when should a repair loop stop? | Two transient retries, reconcile silent workers, escalate persistent lack of progress to Dot. Choose time and cost limits from telemetry. |
| Autonomous merge | Which checks are required, what can Dot override, and how do we protect changes to factory policy? | Pin policy outside the candidate change. Require current CI, acceptance evidence and repository protections. Route subjective concerns to Dot. |
| First release | What counts as idle, how do we handle reverts and failed batches, and which TestFlight group receives builds? | Debounce idle, serialize releases, hold failed batches for Dot and use an internal tester group. Define rollback and supersession before distribution. |
| Production use | Where does the factory implementation live, who can invoke each tool, and how long do we retain logs, credentials and backups? | Single Mac service, least privilege, redacted evidence and tested encrypted restore. Decide whether to extract a separate repository. |

## Evidence and assumptions

- Reported session metadata confirmed that Dot started local Luna directly. A Sol parent also successfully invoked a pinned Luna child. The direct path avoids that extra session. A separate Cloud CLI probe confirmed Luna and same-session resume. Branch pinning, sustained refill and cost visibility across environments remain unverified.
- [Dot tasks](https://learn.chatgpt.com/docs/dots/tasks-and-memory) and [connected computers](https://learn.chatgpt.com/docs/dots/computers-and-apps) document local and cloud delegation. [MCP Events](https://developers.openai.com/plugins/build/mcp-events) and [Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels) document separate capabilities. End-to-end access on this account remains open.
- Cursor's [browser experiment](https://cursor.com/blog/scaling-agents) and [retrospective](https://cursor.com/blog/self-driving-codebases) identify lock contention, slowest-worker barriers and the cost of a central integrator. Retain short guarded writes and asynchronous completion.
- OpenAI's [harness engineering](https://openai.com/index/harness-engineering/) describes targeted agent review and mechanical checks. Anthropic's [compiler project](https://www.anthropic.com/research/building-c-compiler) illustrates why workers need independent tests and ownership.
- Anthropic's [application harness](https://www.anthropic.com/research/harness-design-long-running-apps) found that independent evaluation helped selectively. Its [multi-agent research system](https://www.anthropic.com/research/multi-agent-research-system) documents synchronization costs in research. These experiences motivate choices here. They do not establish the right concurrency or review budget for BradOS.
