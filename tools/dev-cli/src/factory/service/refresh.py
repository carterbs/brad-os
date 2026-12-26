"""Consume validated clean-merge handoffs. No checkout or project code runs on this host."""

import fcntl, hashlib, json, os, re, sqlite3, subprocess, time
from pathlib import Path

os.umask(0o077)
root = Path.cwd()
db = root / "state/project.db"
policy = root / "state/policy.json"
work = root / "private/base-refresh"
work.mkdir(exist_ok=True)
lock = (work / "lock").open("a")
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True)


def state():
    return json.loads(conn.execute("select snapshot from project").fetchone()[0])


def command(*args, cwd=root, data=None):
    return subprocess.check_output(
        args, input=data, cwd=cwd, text=True, timeout=180
    ).strip()


def control(s, kind, i, key, n, stage):
    payload = dict(issue=i, reason="Validated clean integration refresh " + stage)
    if kind == "Resolve":
        payload["key"] = key
    tag = f"refresh-{n}-{stage}-{s['version']}"
    body = dict(
        source="base-refresh",
        id=tag,
        actor="Dot",
        expected=s["version"],
        schema=1,
        at=int(time.time()),
        command={kind: payload},
    )
    command(root / "bin/factory-service", "enqueue", db, policy, data=json.dumps(body))
    for _ in range(60):
        row = conn.execute(
            "select consumed,rejection from service_ingress where source=? and id=?",
            ("base-refresh", tag),
        ).fetchone()
        if row and row[0]:
            if row[1]:
                raise ValueError(row[1])
            return
        time.sleep(0.25)
    raise ValueError("pending control")


def owns_hold(i, n):
    # The journal survives a crash before the local marker. An intervening
    # operator Hold always wins, including when the old marker still exists.
    row = conn.execute(
        """select source,id from inbox
           where json_extract(observed,'$.command.Hold.issue')=?
             and substr(response,1,6)='{"Ok":'
           order by seq desc limit 1""", (i,)
    ).fetchone()
    return bool(row and row[0] == "base-refresh"
                and re.fullmatch(rf"refresh-{n}-hold-[0-9]+", row[1]))


def refresh(i, k, n, base, tree, log, proposal=None):
    s = state()
    issue = s["issues"][str(i)]
    task = issue["tasks"][k]
    resolution = None
    if proposal:
        marker = s["feedback"].get(str(s["runs"][str(n)]["parent"]), "")
        if not marker.startswith("Conflict proposal v1\n") or task["spec"]["kind"] != "Code":
            return
        target = json.loads(marker.split("\n", 1)[1])
        if target["base"] != base or not (root / "private/automatic-recovery").is_file():
            return
        resolution = dict(run=n, target=target, log=log)
    if task["last"] != n or any(
        r["issue"] == i and not r["stopped"] for r in s["runs"].values()
    ):
        return
    job = work / str(n)
    marker = job / "held"
    if i in s["paused"]:
        if not owns_hold(i, n):
            return
        marker.touch()
    job.mkdir(exist_ok=True)
    rid = f"resolution-{i}-{n}" if proposal else f"clean-refresh-{i}-{n}"
    receipt = s["reconciliations"].get(rid)
    if not receipt:
        if "Blocked" not in task["status"]:
            return
        head = issue["head"]
        repo = job / "repo.git"

        def git(*args):
            return command("git", "-c", "core.hooksPath=/dev/null", *args, cwd=repo)

        if not repo.exists():
            command("git", "init", "--bare", "--template=", repo)
        git(
            "fetch",
            "--no-tags",
            "git@github.com:carterbs/brad-os.git",
            f"+refs/heads/factory/issue-{i}:refs/heads/topic",
            "+refs/heads/integration:refs/heads/base",
        )
        if git("rev-parse", "topic") != (target["tip"] if proposal else head):
            raise ValueError("topic moved")
        # For a proposal the Rust reconciler checks the original second
        # parent and validates any protected advance at each remote read.
        if not proposal and git("rev-parse", "base") != base:
            if i not in s["paused"] and task["spec"]["kind"] == "Code":
                # The Rust selector checks remote ownership before fresh QA.
                (job / "stopped").touch()
            raise ValueError("base moved")
        if proposal:
            git("fetch", "--no-tags", "git@github.com:carterbs/brad-os.git",
                f"+refs/heads/factory/task-{i}-{n}:refs/heads/proposal")
            if git("rev-parse", "proposal") != proposal:
                raise ValueError("changed task proposal")
            candidate = proposal
        else:
            if git("merge-tree", "--write-tree", head, base) != tree:
                raise ValueError("merge differs")
            candidate = git(
                "-c",
                "user.name=BradOS Factory",
                "-c",
                "user.email=factory@localhost",
                "commit-tree",
                tree,
                "-p",
                head,
                "-p",
                base,
                "-m",
                f"Merge integration into factory issue {i}",
            )
        git("update-ref", "refs/heads/candidate", candidate)
        git("bundle", "create", str(job / "full.bundle"), "refs/heads/candidate")
        pin = conn.execute("select digest from service_config").fetchone()[0]
        meta = dict(
            delivery_ref="refs/heads/integration",
            service_pin=pin,
            issue=i,
            intent=issue["digest"],
            head=head,
            base=base,
            candidate=candidate,
            tree=tree,
        )
        ev = json.dumps(
            dict(meta, passed=["npm run validate"], log_digest=log)
        ).encode()
        (job / "evidence").write_bytes(ev)
        if i not in s["paused"]:
            control(s, "Hold", i, None, n, "hold")
            marker.touch()
        s = state()
        req = dict(
            meta,
            project=s["project"],
            id=rid,
            version=s["version"],
            pr=issue["pr"],
            evidence=hashlib.sha256(ev).hexdigest(),
            resolution=resolution,
        )
        (job / "request").write_text(json.dumps(req))
    if not receipt or not receipt["observed_base"]:
        command(
            root / "bin/factory-reconcile",
            db,
            policy,
            root / "agents.toml",
            root / "repo",
            "protected",
            "-",
            job / "request",
            job / "full.bundle",
            job / "evidence",
        )
    s = state()
    if not s["reconciliations"][rid]["observed_base"] or not marker.exists() or not owns_hold(i, n):
        return
    if "Blocked" in s["issues"][str(i)]["tasks"][k]["status"]:
        control(s, "Resolve", i, k, n, "recheck")
    s = state()
    if i in s["paused"]:
        if not owns_hold(i, n):
            return
        control(s, "Resolve", i, None, n, "release")
    (job / "done").touch()


for n, q in conn.execute(
    "select run,question from service_questions where question like 'BASE_REFRESH %' or question like 'RESOLUTION %' order by run"
).fetchall():
    m = re.fullmatch(
        r"BASE_REFRESH ([0-9a-f]{40}) ([0-9a-f]{40}) ([0-9a-f]{64})", q.strip()
    )
    if not m:
        m = re.fullmatch(r"RESOLUTION ([0-9a-f]{40}) ([0-9a-f]{40}) ([0-9a-f]{64}) ([0-9a-f]{40})", q.strip())
    if not m:
        continue
    job = work / str(n)
    if (job / "done").exists() or (job / "stopped").exists():
        continue
    s = state()
    r = s["runs"][str(n)]
    i, k = r["issue"], r["key"]
    issue = s["issues"][str(i)]
    if (
        issue["phase"] != "Active"
        or issue["revision"] != r["revision"]
        or not (
            issue["tasks"][k]["spec"]["kind"] == "Integration"
            or (
                issue["tasks"][k]["spec"]["kind"] == "Code"
                and s["feedback"].get(str(r["parent"]), "").startswith(
                    "Conflict proposal v1\n" if q.startswith("RESOLUTION ") else "Automatic QA base refresh\n"
                )
                and (root / "private/automatic-recovery").is_file()
            )
        )
        or r["phase"] != {"Stopped": "blocked"}
        or r["quarantine"]
    ):
        continue
    try:
        refresh(i, k, n, *m.groups())
    except Exception as e:
        print("base refresh", n, type(e).__name__, flush=True)
        # Keep command output private. Expose only the bound run and fault class.
        with sqlite3.connect(f"file:{db.with_suffix('.health.sqlite')}?mode=rw", uri=True) as journal:
            journal.execute(
                "INSERT INTO history(at,scope,fault,strikes) VALUES(?,?,?,1)",
                (int(time.time()), f"run/{n}", "RefreshTimeout" if isinstance(e, subprocess.TimeoutExpired) else "RefreshFailed"),
            )
        if job.exists():
            attempts = job / "failures"
            with attempts.open("a") as f:
                print(str(e)[:400], file=f)
            if len(attempts.read_text().splitlines()) >= 4:
                (job / "stopped").touch()
