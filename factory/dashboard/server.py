"""BradOS status viewer. Python 3.9+, loopback only, no dependencies."""

import json, os, re, sqlite3, subprocess, threading, time
from datetime import datetime
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from contextlib import closing

ROOT = Path.home() / ".local/share/brados-factory/live"
DB = ROOT / "state/project.db"
HTML = Path(__file__).with_name("index.html")
PORT = 8764
lock = threading.Lock()
cache = {}


def clean(s, limit=650):
    s = re.sub(
        r"(?i)(?:bearer\s+|gh[pousr]_|sk-|github_pat_|AIza)[\w.\-+/=]{10,}",
        "[redacted]",
        str(s or ""),
    )
    s = re.sub(
        r"(?i)(password|api[_-]?key|token|secret)\s*[:=]\s*\S+", r"\1=[redacted]", s
    )
    s = re.sub(r"(?:/Users/|/private/tmp/|/var/folders/)\S+", "[local path]", s)
    return s[:limit] + ("…" if len(s) > limit else "")


def label(p):
    # Only return coarse tool categories, never raw arguments, results, or reasoning.
    x = p.get("input") or p.get("arguments") or ""
    for pattern, name in [
        ("apply_patch|Update File:|Add File:", "Editing files"),
        ("write_stdin|session_id:", "Checking command progress"),
        ("npm run validate|brad-validate", "Project validation"),
        ("cargo test|vitest|npm test|swift test|xcodebuild test", "Running tests"),
        ("cargo build|xcodebuild|swift build", "Building"),
        ("git push", "Publishing branch"),
        ("git commit", "Committing changes"),
        ("gh api|gh pr|github__", "Checking GitHub"),
        ("git diff", "Reviewing changes"),
        (
            "git status|git log|git show|git rev-parse",
            "Inspecting Git history and state",
        ),
        ("rg |sed |cat |grep |read_file", "Reading source"),
        ("exec_command", "Shell command"),
    ]:
        if re.search(pattern, x):
            return name
    return {
        "exec": "Tool call",
        "wait": "Waiting for command",
        "apply_patch": "Editing files",
    }.get(p.get("name"), "Tool call")


def session(r):
    if not r.get("session"):
        return {}
    binding = json.loads(r["session"])
    turn = binding["turn"]
    if turn not in cache:
        thread = binding["thread"]
        if not re.fullmatch("[0-9a-f-]{36}", thread):
            return {}
        f = next((ROOT / "home/sessions").glob("*/*/*/*-" + thread + ".jsonl"), None)
        if not f:
            return {}
        cache[turn] = [f, 0, False, {}, {}]
    item = cache[turn]
    f, offset, inside, data, tools = item
    with f.open("rb") as stream:
        stream.seek(offset)
        while True:
            line = stream.readline()
            if not line.endswith(b"\n"):
                break
            item[1] = stream.tell()
            try:
                x = json.loads(line)
            except ValueError:
                continue
            p = x["payload"]
            kind = p.get("type")
            if kind == "task_started":
                inside = item[2] = p.get("turn_id") == turn
            if not inside:
                continue
            at = int(
                datetime.fromisoformat(
                    x["timestamp"].replace("Z", "+00:00")
                ).timestamp()
            )
            data["last"] = at
            if kind in ("custom_tool_call", "function_call"):
                name = label(p)
                tools[p["call_id"]] = name
                hist = data.setdefault("history", [])
                hist.insert(0, [at, name])
                del hist[6:]
            elif kind in ("custom_tool_call_output", "function_call_output"):
                tools.pop(p["call_id"], None)
            elif (
                kind == "message"
                and p.get("role") == "assistant"
                and p.get("phase") == "commentary"
            ):
                data.update(
                    note=clean(" ".join(v.get("text", "") for v in p["content"]), 1000),
                    noteAt=at,
                )
            elif kind in ("task_complete", "turn_aborted"):
                data["terminal"] = (
                    "Turn failed"
                    if p.get("error")
                    else "Turn finished"
                    if kind == "task_complete"
                    else "Turn interrupted"
                )
                tools.clear()
                item[2] = inside = False
    return dict(data, ongoing=list(tools.values())[-3:])


def is_qa(question):
    # Match the foreman MCP's native request markers (mcp/src/write/qa.rs).
    return bool(re.search(
        "mac_qa|coresimulator|swiftpm|xcodebuild|xcresult|simulator walkthrough|simulator verification",
        question, re.I,
    ))


def performance(c, state, now, questions):
    import statistics
    from collections import defaultdict

    holds = defaultdict(list)
    blocked = {}
    for seq, at, msg in c.execute(
        "select seq,at,summary from events where summary like 'run % blocked:%'"
    ):
        m = re.match(r"run (\d+) blocked:", msg)
        if m:
            blocked[int(m[1])] = at
    rows = []
    runs = state["runs"]
    children = {r["parent"]: (int(n), r) for n, r in runs.items() if r.get("parent")}
    for raw, consumed, err in c.execute(
        """select request,consumed,rejection from service_ingress where source != 'factory-service' order by seq"""
    ):
        e = json.loads(raw)
        action, b = next(iter(e["command"].items()))
        if not isinstance(b, dict):
            b = {"issue": b}
        i = b.get("issue")
        at = e["at"]
        k = b.get("key")
        source = e["source"]
        status = "Rejected" if err else "Applied" if consumed else "Pending"
        if status == "Applied" and i:
            timeline = holds[i]
            if action == "Hold" and (not timeline or timeline[-1][1] != now):
                timeline.append([at, now])
            elif (
                timeline
                and timeline[-1][1] == now
                and (
                    action == "Resolve"
                    and not k
                    or action in ("Revise", "Amend", "Cancel")
                )
            ):
                timeline[-1][1] = at
        auto = source == "base-refresh"
        guide = b.get("action", {}).get("Guide", {}).get("rationale")
        body = (
            guide
            or b.get("intent", {}).get("outcome")
            or b.get("reason")
            or b.get("text")
            or k
        )
        category = "Intake" if action in ("Propose", "Agree") else "Recovery"
        title = {
            "Agree": "Accepted",
            "Propose": "Proposed",
            "Hold": "Held",
            "Feedback": "Requested repair",
            "RecoverTask": "Returned to worker",
            "Amend": "Updated scope",
            "Cancel": "Cancelled",
            "Resolve": "Resolved blocker" if k else "Released hold",
            "ContinueArtifact": "Requested revision",
        }.get(action, action)
        if guide and guide.startswith("Mac QA"):
            title = "QA · " + guide.split()[2].upper()
        if "Revise" in b.get("action", {}):
            title = "Revised issue"
        if auto:
            if action != "Resolve" or k:
                continue
            category = "Automatic"
            title = "Base refreshed"
        elif (
            source not in ("foreman-mcp", "local-foreman")
            or e["id"].startswith(
                ("maint-end-", "dot-cutover-", "dot-adoption-restart-")
            )
            or action == "Hold"
            or action == "Resolve"
            and not k
        ):
            category = "Maintenance"
        n = b.get("run")
        if action == "Feedback":
            m = re.match(r"Findings from [\w-]+ run (\d+) on ", str(body))
            n = int(m[1]) if m else None
        if action == "Resolve" and k:
            n = max(
                (
                    num
                    for num, t in blocked.items()
                    if t <= at
                    and runs.get(str(num), {}).get("issue") == i
                    and runs[str(num)]["key"] == k
                ),
                default=None,
            )
        if category == "Recovery" and (
            is_qa(questions.get(n, "")) or title.startswith("QA · ")
        ):
            category = "QA"
        rows.append(
            dict(
                at=at,
                title=title,
                issue=i,
                text=clean(body, 1400),
                status=status,
                category=category,
                run=n,
            )
        )

    def elapsed(i, start, end):
        return max(
            0,
            end - start - sum(max(0, min(b, end) - max(a, start)) for a, b in holds[i]),
        )

    replies = {}
    for row in rows:
        n = row["run"]
        if (
            row["category"] not in ("Recovery", "QA")
            or row["status"] != "Applied"
            or n not in blocked
            or n in replies
        ):
            continue
        if row["issue"] != runs[str(n)]["issue"] or row["at"] < blocked[n]:
            continue
        row["delay"] = elapsed(row["issue"], blocked[n], row["at"])
        replies[n] = row
        if n in children:
            num, r = children[n]
            row["nextRun"] = num
            stop = r["phase"].get("Stopped") if isinstance(r["phase"], dict) else None
            row["outcome"] = (
                "Blocked again"
                if num in blocked or stop == "blocked"
                else "Plan accepted"
                if stop == "plan"
                else "Submitted"
                if stop == "Submitted"
                else "Stopped"
                if stop
                else r["phase"]
            )
        else:
            r = runs[str(n)]
            issue = state["issues"][str(r["issue"])]
            task = issue["tasks"].get(r["key"], {})
            if r["revision"] != issue["revision"]:
                row["outcome"] = "Revised"
            elif issue["phase"] == "Cancelled":
                row["outcome"] = "Closed"
            elif r["issue"] in state["paused"]:
                row["outcome"] = "On hold"
            elif "Ready" in task.get("status", {}):
                row["outcome"] = "Queued"
            else:
                row["outcome"] = "Awaiting follow-up"
    recent = [v for v in replies.values() if now - v["at"] < 86400]
    def summary(category):
        actions = [v for v in recent if v["category"] == category]
        return dict(
            responses=len(actions),
            median=statistics.median(v["delay"] for v in actions) if actions else None,
            again=sum(v["outcome"] == "Blocked again" for v in actions),
        )

    metrics = dict(
        **summary("Recovery"),
        qa=summary("QA"),
        accepted=sum(
            v["category"] == "Intake"
            and v["title"] == "Accepted"
            and v["status"] == "Applied"
            and now - v["at"] < 86400
            for v in rows
        ),
        last=max((v["at"] for v in replies.values()), default=None),
    )
    return rows[::-1][:180], metrics, blocked, elapsed


def route(t, question, paused, manual, active):
    st = t["status"]
    name = st if isinstance(st, str) else next(iter(st))
    if name == "Blocked" and re.fullmatch(
        r"BASE_REFRESH [0-9a-f]{40} [0-9a-f]{40} [0-9a-f]{64}", question
    ):
        job = ROOT / "private/base-refresh" / str(t["last"])
        if (job / "stopped").exists():
            return "Foreman", "Refresh failed"
        if not paused or (job / "held").exists():
            return "Automatic", "Base refresh"
    if paused:
        return "Held", "Paused"
    if active:
        if active["status"] == "Unknown":
            return "Automatic", "Rechecking ownership"
        if active["status"] in ("Escalated", "Needs input"):
            return "Foreman", active["status"]
    if name == "Ready":
        return "Ready", "Resume" if t["last"] else "New"
    if name == "Blocked":
        if "Provider safety flag" in question:
            return "Owner", "Owner review"
        if is_qa(question):
            return "QA", "Mac QA"
        return "Foreman", "Decision"
    if name in ("Checking", "Integrating", "Backoff"):
        return "Automatic", {
            "Checking": "Checking refs",
            "Integrating": "Publishing",
            "Backoff": "Retry scheduled",
        }[name]
    if manual:
        return "Foreman", "Issue blocked"
    return None, None


def merged_prs(c, state):
    """Only count a verified merge tied to a specific PR, once."""
    receipts = {}
    for at, summary in c.execute(
        "select at,summary from events where summary like 'issue % merged' order by seq"
    ):
        m = re.fullmatch(r"issue (\d+) merged", summary)
        if m:
            receipts[m[1]] = at
    merged = {}
    for issue, item in state["issues"].items():
        phase = item["phase"]
        sha = phase.get("Merged") if isinstance(phase, dict) else None
        pr = str(item.get("pr"))
        if not (
            re.fullmatch(r"[1-9][0-9]*", pr)
            and re.fullmatch(r"[0-9a-f]{40}", sha or "")
        ):
            continue
        merged[pr] = dict(
            issue=int(issue),
            pr=int(pr),
            sha=sha,
            at=receipts.get(issue),
            outcome=clean(item["intent"]["outcome"]),
        )
    return sorted(merged.values(), key=lambda row: row["at"] or 0, reverse=True)


def observer_health(path, now, slots):
    # The viewer is independent of the executor, so a frozen writer cannot
    # leave a green badge indefinitely. Never use worker silence as stop proof.
    try:
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)) as c:
            c.execute("begin")
            row = c.execute("SELECT data FROM health WHERE id=1").fetchone()
            if not row:
                return "Starting", ["Waiting for the first executor heartbeat"], []
            data = json.loads(row[0])
            history = list(c.execute(
                "SELECT at,scope,fault FROM history ORDER BY seq DESC LIMIT 12"
            ))
        notes = []
        stale = not 0 <= now - data["heartbeat"] < 120
        if stale:
            notes.append("Executor heartbeat missing for two minutes or clock changed")
        messages = {
            "NoCompletion": "Work pending for 30 minutes without a worker finishing",
            "HistoryLimit": "Incoming WebSocket message exceeded 64 MiB",
            "RequestLimit": "Outgoing request exceeded 8 MiB",
            "EventBytes": "Notification buffer exceeded 16 MiB",
            "EventCount": "More than 4,096 notifications pending",
            "Timeout": "App Server response exceeded 15 seconds",
            "Unbound": "Launch has no confirmed session",
            "Protection": "Integration protection check unavailable",
            "Unconfirmed": "Worker ownership or result unconfirmed",
        }
        for key, item in data["issues"].items():
            label = messages.get(item["fault"], item["fault"])
            scope = key.replace("run/", "Run ")
            action = "launches paused pending probe" if item["pause"] else (
                "isolated for recheck" if item["isolated"] and key.startswith("run/") else "checking"
            )
            notes.append(f"{scope} · {label} · {action}")
        for slot in slots:
            if slot and slot["status"] in ("Escalated", "Unknown", "Recovering") and (
                f'run/{slot["run"]}' not in data["issues"]
            ):
                notes.append(f'Run {slot["run"]} · {slot["status"]}')
        return ("Stalled" if stale else "Degraded" if notes else "Running"), notes, history
    except (sqlite3.Error, OSError, KeyError, ValueError, TypeError):
        return "Unknown", ["Executor health journal unavailable"], []


def snapshot():
    with closing(sqlite3.connect(DB.as_uri() + "?mode=ro", uri=True, timeout=2)) as c:
        c.execute("pragma query_only=on")
        c.execute("begin")
        state, policy = map(
            json.loads, c.execute("select snapshot,policy from project").fetchone()
        )
        questions = dict(c.execute("select run,question from service_questions"))
        now = int(time.time())
        merged = merged_prs(c, state)
        changes, metrics, blocked, elapsed = performance(c, state, now, questions)
        uncertain = {}
        for n, r in state["runs"].items():
            if r["phase"] in ("Unknown", "Escalated"):
                uncertain[n] = c.execute(
                    """select min(at) from events where summary=? and cause>coalesce((
                    select max(seq) from inbox where json_extract(observed,'$.command.Observe.run')=?
                    and json_type(observed,'$.command.Observe.report.Started')='object'
                    and substr(response,1,5)='{"Ok"'),0)""",
                    (f"run {n} ownership unknown", int(n)),
                ).fetchone()[0]
        incident = bool(c.execute("select count(*) from incident").fetchone()[0])
    capacity = state.get("capacity")
    slots = [None] * (capacity[0] if isinstance(capacity, list) else (capacity or policy)["limit"])
    live = set()
    for n, r in state["runs"].items():
        if r.get("stopped") is not None:
            continue
        i = state["issues"][str(r["issue"])]
        t = i["tasks"][r["key"]]["spec"]
        status = r["phase"]
        if int(n) in state.get("attention", []):
            status = "Needs input"
        elif int(n) in state["recovering"]:
            status = "Recovering"
        try:
            log = session(r)
            if r.get("session"):
                live.add(json.loads(r["session"])["turn"])
        except (OSError, ValueError, KeyError, TypeError):
            log = {}
        while len(slots) <= r["slot"]:
            slots.append(None)
        slots[r["slot"]] = dict(
            issue=r["issue"],
            run=int(n),
            key=r["key"],
            model=r["model"],
            role=t["kind"],
            status=status if isinstance(status, str) else next(iter(status)),
            start=r["started"] or r["assigned"],
            uncertain=uncertain.get(n),
            objective=clean(t["objective"]),
            outcome=clean(i["intent"]["outcome"]),
            **log,
        )
    for turn in set(cache) - live:
        del cache[turn]
    queue = []
    active = {v["run"]: v for v in slots if v}
    for id, i in state["issues"].items():
        phase = i["phase"]
        if (
            phase in ("Cancelled", "Verified")
            or isinstance(phase, dict)
            and "Merged" in phase
        ):
            continue
        for key, t in i["tasks"].items():
            st = t["status"]
            name = st if isinstance(st, str) else next(iter(st))
            n = t.get("last")
            q = questions.get(n, "") if name == "Blocked" else ""
            manual = isinstance(phase, dict) and "Blocked" in phase
            group, label = route(
                t, q, int(id) in state["paused"], manual, active.get(n)
            )
            if not group:
                continue
            if manual and not q:
                q = phase["Blocked"]
            if label == "Base refresh":
                q = "The factory is updating the branch and will recheck the merged result."
            if label == "Refresh failed":
                q = "Automatic refresh exhausted its attempts. Inspect the reconciliation record."
            if label == "Escalated":
                q = "Confirm ownership before any replacement. The slot is still reserved."
            if label == "Retry scheduled":
                q = "Next attempt after " + datetime.fromtimestamp(
                    st["Backoff"]
                ).strftime("%H:%M:%S")
            start = blocked.get(n) if name == "Blocked" else uncertain.get(str(n))
            wait = elapsed(int(id), start, now) if start else None
            ready = st["Ready"] if name == "Ready" else {}
            rank = max(
                0,
                i["priority"]
                - max(0, int(time.time()) - ready.get("since", 0)) // policy["aging"],
            )
            queue.append(
                dict(
                    group=group,
                    label=label,
                    wait=wait,
                    blockedAt=start,
                    rank=rank,
                    seq=ready.get("seq", 0),
                    issue=int(id),
                    key=key,
                    status=name,
                    run=t["last"],
                    reason=clean(
                        q or (st.get("Blocked") if isinstance(st, dict) else ""), 1600
                    ),
                    outcome=clean(i["intent"]["outcome"]),
                    since=st["Ready"]["since"]
                    if name == "Ready" and isinstance(st, dict)
                    else 0,
                )
            )
    try:
        p = subprocess.run(
            ["launchctl", "print", f"gui/{os.getuid()}/local.brados.live.executor"],
            capture_output=True,
            timeout=2,
        )
        health = "Running" if b"state = running" in p.stdout else "Check executor"
    except (OSError, subprocess.TimeoutExpired):
        health = "Unknown"
    observed, alerts, history = observer_health(DB.with_suffix(".health.sqlite"), now, slots)
    if health == "Running":
        health = observed
    return dict(
        alerts=alerts,
        incidents=history,
        at=now,
        metrics=metrics,
        merged=merged,
        slots=slots,
        queue=queue,
        feed=changes,
        health="Quarantined" if incident else health,
    )


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("Host") not in (f"127.0.0.1:{PORT}", f"localhost:{PORT}"):
            return self.send_error(403)
        if self.path == "/":
            data = HTML.read_bytes()
            mime = "text/html"
        elif self.path == "/status":
            try:
                with lock:
                    data = json.dumps(snapshot()).encode()
            except Exception:
                import traceback

                traceback.print_exc()
                return self.send_error(503)
            mime = "application/json"
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'",
        )
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
