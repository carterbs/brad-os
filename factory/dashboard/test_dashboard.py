import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import server


class Dashboard(unittest.TestCase):
    def test_executor_health_requires_a_recent_heartbeat(self):
        with tempfile.TemporaryDirectory() as root:
            db = Path(root) / "test.sqlite"
            check = lambda at: server.observer_health(db, at, [None])[0]
            self.assertEqual(check(1), "Unknown")
            c = sqlite3.connect(db)
            self.addCleanup(c.close)
            c.executescript("CREATE TABLE health(id,data); CREATE TABLE history(seq,at,scope,fault);")
            c.execute("INSERT INTO health VALUES(1,?)", (json.dumps(dict(heartbeat=10, issues={})),))
            c.commit()
            self.assertEqual(check(129), "Running")
            self.assertEqual(check(130), "Stalled")
            fault = dict(fault="HistoryLimit", isolated=True, pause=False)
            c.execute("UPDATE health SET data=?", (json.dumps(dict(heartbeat=130, issues={"run/91": fault})),))
            c.commit()
            self.assertEqual(check(131), "Degraded")

    def test_route(self):
        def route(status, q="", paused=False, active=None):
            return server.route(
                {"last": 10, "status": status}, q, paused, False, active
            )

        self.assertEqual(route({"Ready": {}}), ("Ready", "Resume"))
        self.assertEqual(route({"Backoff": 12})[0], "Automatic")
        self.assertEqual(route({"Blocked": "x"}, "MAC_QA"), ("QA", "Mac QA"))
        self.assertEqual(route({"Blocked": "x"}, "Provider safety flag")[0], "Owner")
        self.assertEqual(route({"Blocked": "x"}, "CoreSimulator", paused=True)[0], "Held")
        self.assertEqual(route({"Blocked": "x"}, "Need scope clarification")[0], "Foreman")
        self.assertEqual(route("Waiting", paused=True)[0], "Held")
        self.assertEqual(route("Waiting"), (None, None))
        self.assertEqual(
            route({"Assigned": 10}, active={"status": "Escalated"})[0], "Foreman"
        )
        request = "BASE_REFRESH " + "a" * 40 + " " + "b" * 40 + " " + "c" * 64
        with (
            tempfile.TemporaryDirectory() as root,
            patch.object(server, "ROOT", Path(root)),
        ):
            self.assertEqual(route({"Blocked": "x"}, request)[0], "Automatic")
            job = Path(root) / "private/base-refresh/10"
            job.mkdir(parents=True)
            (job / "stopped").touch()
            self.assertEqual(route({"Blocked": "x"}, request)[0], "Foreman")

    def test_foreman_clock_ignores_holds_maintenance_and_rejected_requests(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""create table events(seq,at,summary);
        insert into events values(1,10,'run 1 blocked: needs QA'),(2,120,'run 2 blocked: test failed');
        create table service_ingress(seq integer primary key,request,consumed,rejection,source);""")
        for at, action, key, error in [
            (20, "Hold", None, None),
            (60, "Resolve", None, None),
            (70, "RecoverTask", "bad", "rejected"),
            (80, "RecoverTask", "maint-end-1", None),
            (90, "RecoverTask", "qa", None),
            (91, "RecoverTask", "duplicate", None),
        ]:
            e = dict(
                id=key or action,
                source="foreman-mcp",
                at=at,
                command={action: dict(issue=3, key=key, run=1)},
            )
            db.execute(
                "insert into service_ingress values(?,?,1,?,'foreman-mcp')",
                (at, json.dumps(e), error),
            )
        rows, m, _, elapsed = server.performance(
            db,
            {
                "runs": {
                    "1": {"issue": 3, "parent": None},
                    "2": {"issue": 3, "parent": 1, "phase": {"Stopped": "blocked"}},
                }
            },
            200,
            {1: "MAC_QA"},
        )
        self.assertEqual(m["responses"], 0)
        self.assertIsNone(m["median"])
        self.assertEqual(m["again"], 0)
        m = m["qa"]
        self.assertEqual(m["responses"], 1)
        self.assertEqual(m["median"], 40)
        self.assertEqual(m["again"], 1)
        self.assertEqual(elapsed(3, 10, 200), 150)
        self.assertEqual(sum(row["category"] == "Maintenance" for row in rows), 3)

    def test_only_public_updates_for_bound_turn(self):
        with (
            tempfile.TemporaryDirectory() as root,
            patch.object(server, "ROOT", Path(root)),
            patch.object(server, "cache", {}),
        ):
            folder = Path(root) / "home/sessions/2026/01/01"
            folder.mkdir(parents=True)
            thread = "a" * 36
            path = folder / f"rollout-{thread}.jsonl"
            run = {"session": json.dumps(dict(thread=thread, turn="new"))}

            def emit(kind, **kwargs):
                with path.open("a") as f:
                    print(
                        json.dumps(
                            dict(
                                timestamp="2026-01-01T00:00:00Z",
                                payload=dict(type=kind, **kwargs),
                            )
                        ),
                        file=f,
                    )

            emit("task_started", turn_id="old")
            emit(
                "message",
                role="assistant",
                phase="commentary",
                content=[dict(text="private")],
            )
            emit("task_started", turn_id="new")
            emit("custom_tool_call", call_id=1, input="cargo test private")
            emit("custom_tool_call", call_id=2, input="git diff")
            emit("custom_tool_call_output", call_id=1, output="private")
            emit(
                "message",
                role="assistant",
                phase="commentary",
                content=[dict(text="Testing")],
            )
            view = server.session(run)
            self.assertNotIn("private", json.dumps(view))
            self.assertEqual(view["ongoing"], ["Reviewing changes"])
            self.assertEqual(view["note"], "Testing")
            emit("task_complete", error="private")
            view = server.session(run)
            self.assertEqual(view["terminal"], "Turn failed")
            self.assertEqual(len(view["history"]), 2)
            self.assertEqual(view["ongoing"], [])

    def test_only_confirmed_merge_receipts_count(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""create table events(seq,at,summary);
          insert into events values (1,20,'issue 1 merged'),(2,50,'issue 2 merged');""")

        def item(phase, pr):
            return dict(phase=phase, pr=pr, intent=dict(outcome="demo"))

        state = {
            "issues": {
                "1": item({"Merged": "a" * 40}, "10"),
                "2": item({"Merged": "b" * 40}, "11"),
                "3": item("Verified", "12"),
                "4": item("Candidate", "13"),
                "5": item({"Merged": "c" * 40}, None),
            }
        }
        rows = server.merged_prs(db, state)
        self.assertEqual([(r["pr"], r["at"]) for r in rows], [(11, 50), (10, 20)])
