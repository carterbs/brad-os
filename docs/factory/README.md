# Software factory architecture

For the private BradOS deployment follow [worker-owned QA and tag delivery](worker-qa.md). The Integration role remains in the persisted graph for compatibility. Current-base PR preparation runs in Rust and the exceptional clean refresh uses the read profile. The generic service instructions below also cover other deployments.

**Design record • 18 December 2026 • Local scheduler implemented • No production runtime deployed**

The factory turns agreed product intent into verified changes. BradOS is the first application it builds, a personal iOS app with a backend. The implemented service runs locally against a dedicated Codex App Server. Cloud delegation remains a design goal. Its success measure is useful, verified software delivered per hour of owner attention.

Start with the [decision register](decisions.md) for settled choices and open questions. The [Rust scheduler](scheduler.md), [storage and recovery](persistence.md), [delivery and events](delivery.md) and [verification plan](verification.md) describe the implementation and the wider delivery design. When changing policy, update its decision, behavior and test together. Detailed algorithms are proposals unless recorded as accepted.

Open the [local factory dashboard](../../factory/dashboard/README.md) to inspect slots, the ready queue, automatic retries and foreman response times.

Start with the [operator CLI](../../tools/dev-cli/factory-cli.md) and [local service guide](../../tools/dev-cli/factory-service.md). The service reads a trusted policy and [role manifest](../../factory/agents.toml). It runs the scheduler without inference and sends assigned work to Codex over a loopback WebSocket. Starting it can incur model costs.

Before changing Codex or the runtime boundary, follow the [App Server upgrade checklist](verification.md#codex-app-server-upgrades) and [worker signal contract](../../tools/dev-cli/factory-codex.md).

See [post-merge simulator QA](async-qa.md) for the offline observer, batch policy and cutover prerequisites.

## Who does what

The [foreman MCP server](../../factory/mcp/README.md) supports local stdio and journal replay. The diagram includes planned external services. Dot remains the owner's conversational foreman. The local service implements the SQLite queue, Codex dispatch and GitHub reconciliation. Host isolation, authenticated remote access, release execution and notification transport require separate provisioning.

```text
Owner <--> Dot (cloud foreman, product conversation and exceptions)
             | authenticated commands              ^ selected events
             v                                     |
Mac      Factory service ---- SQLite state + transactional outbox
             |                        |
             | pure Rust scheduler    | effect executors
             +------------------------+
                |             |                |
          AgentRuntime    Git and CI      macOS QA and signing
          local/cloud     one issue PR    tagged TestFlight release
```

1. Dot curates proposals. Only explicit owner agreement with Dot creates a local issue. After that the owner has no review, approval or merge duties. Changes to product intent go back to the owner.
2. Sol reads the relevant revision and creates a plan. Rust validates its structure, persists it atomically and starts eligible tasks immediately. No second planning review. Dot handles a blocked plan.
3. The scheduler assigns capacity without calling a model. Workers iterate in isolation, integrate into the issue branch and respond to feedback. Each code issue produces one PR to the configured base. Evidence-only work can reach `Verified` without a PR.
4. Protected merge requests are opt-in. By default the service observes merges. Dot independently resolves exceptions. A verified merge closes the issue. Tag selection, distribution and notification run on a separate clock.

For file deliverables, use a [private artifact task](artifacts.md). Dot retrieves the output and can request another iteration on the same issue.

**Example.** The owner agrees to add a workout history filter. Sol plans a filter implementation, an independent UI task against an agreed interface and an integration check depending on both. Two agents run concurrently. A test finds a date boundary error. The original implementer fixes it, and the affected checks run again. A worker notices an unrelated chart problem and submits a proposal. Only the filter ships in this PR. The release service tags the green integration tip once ten issues merge or the factory goes idle with new work.

## Configuration and runtime boundaries

The current deployment uses JSON policy, TOML roles and relative Markdown prompts. The following YAML layout describes a future interoperability target using [Open Factory Spec v0.2.0](https://github.com/warpdotdev/open-factory-spec/blob/main/SPEC.md). Pin the schema revision and record the resolved configuration digest on each plan. Validate schemas, referenced files, inheritance, worker permissions and the single effective root foreman. Reject unsupported execution features explicitly. Compatibility with Warp's hosted runtime is unverified.

| Definition | Factory interpretation |
| --- | --- |
| `factory.yaml` | Repositories, defaults, governance, blueprint and versioned extension policy |
| `workers/<name>/worker.md` | Dot as the one foreman, Sol planner, implementers, optional specialist reviewers and testers |
| `stages/<name>.md` | Planning, implementation, verification, integration and release instructions |
| `runners/<name>.yaml` | Local and cloud capabilities, isolation and environment requirements |
| `skills/`, `automations/`, `webhooks/` | Reusable instructions and supported inputs |
| `scorers/`, `benchmarks/` | Later evaluation of changes to models, plans and review policy on comparable work |

The blueprint describes recurring stages. Each plan supplies the dependency graph for one issue. The Rust service interprets project policy using a namespaced extension. The following is an illustrative **fragment**, with proposed keys and example limits. It does not configure a live system.

```yaml
x-factory:
  version: 1
  scheduler:
    concurrentRuns: 5
    retryLimit: 2
  releases:
    branch: main
    triggers:
      mergedIssues: 10
      idle: true
      onDemand: true
    distribution: testflight
    requirePostDistributionSmoke: false
```

Keep project policy, engineering conventions and architecture decisions in version control. Keep operational state and historical telemetry locally. Never put credentials, personal health records, private fixtures or signing material in a cloud assignment. Bind cloud work to an accessible Git revision with a minimal task packet. Mac-only tools, signing and device access stay local. Dot is the conversational interface. No separate dashboard or continuously running model is required.

## Clean start

The old GitHub issue forms, planning and worker skills, operating instructions, slot ledger tools, refill selector, merge helper and batch tool are retired. No old queue, labels, leases, approvals or integration branch state are authoritative inputs. This design does not import or execute them. Historical code remains in Git history.

Before activation, inventory any independently saved schedules and running sessions, stop legacy dispatch, reconcile outstanding work and record a verified main starting commit. Start with an empty local queue and a release boundary at that commit. Bring unfinished ideas forward as proposals. Do not replay old approvals or release historical commits. Never run two dispatchers for the same project. Repository changes alone cannot delete external schedules, close existing PRs or install a Mac service.
