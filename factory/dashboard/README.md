# Factory floor

Run `python3 -B factory/dashboard/server.py` on the Mac hosting the factory, then open [Factory floor](http://127.0.0.1:8764/). The two runtime files require Python 3.9 or newer. The viewer binds to loopback and opens the live SQLite database in read-only mode. It has no write or dispatch endpoint. Keep it local. Issue text and worker commentary may contain sensitive details.

The page polls every five seconds. Slot occupancy comes from the scheduler. Latest signals, coarse tool labels and worker comments come from the bound session and turn. A quiet session does not prove that a worker stopped. An escalated slot stays reserved until the service reconciles it.

- **Ready** counts tasks eligible for scheduling. Resume marks previously attempted tasks. Resource constraints may affect ordering.
- **Auto-resume** covers scheduled retries, pending checks and publication, ownership checks and automatic branch refresh. A failed refresh needs the foreman.
- **QA requests** tracks Mac verification using the foreman MCP request markers. QA responses, median wait to first action, repeat blocks and oldest open wait are measured separately.
- **Needs foreman** includes guidance, live input and ownership escalation. Explicit provider safety holds appear under **Owner review**. The dashboard cannot see a private conversation or the progress of an external QA agent.
- **Foreman performance** counts confirmed responses to distinct blocked attempts in the last 24 hours. Response time excludes recorded holds. A repeat block reflects the next attempt on that task, regardless of cause. Automatic refresh and maintenance records have separate activity filters. Attribution uses the recorded command source and request ID conventions.

Run `python3 -B -m unittest discover -s factory/dashboard` for offline fixture tests.

**PRs merged** links to each confirmed factory PR and its merge commit. The time comes from the scheduler receipt. Manually merged work outside the factory and issues closed without a recorded merge are excluded.
