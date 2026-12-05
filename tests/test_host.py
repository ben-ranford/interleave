import concurrent.futures
import http.client
import json
from pathlib import Path
import selectors
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

from interleave.__main__ import LocalServer
from interleave.artifacts import MAX_TEXT as MAX_ARTIFACT_TEXT
from interleave.host import MAX_TEXT
from interleave.host import CommandError, Workbench


def operation(action, **fields):
    if action in {"start", "handoff_preview", "handoff_commit"} and fields.get("engine", "").startswith("fixture-"):
        fields.setdefault("expected_account", "Offline")
    return {"action": action, "op_id": uuid4().hex, **fields}


class HostTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name) / "station"
        self.root.mkdir()
        self.fixture = self.root / "station.json"
        self.fixture.write_text('{"station": "Juniper"}\n', encoding="utf-8")
        self.db = Path(self.scratch.name) / "host.sqlite3"
        self.now = time.time()
        self.workbench = Workbench(self.root, self.db, offline=True, clock=lambda: self.now)
        self.addCleanup(lambda: self.workbench.close())

    def command(self, action, **fields):
        return self.workbench.command(operation(action, **fields))

    def wait_for(self, predicate):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            state = self.workbench.state()
            if predicate(state):
                return state
            time.sleep(0.01)
        self.fail("The expected host transition did not appear.")

    def begin(self, engine="fixture-question", text="Summarize the station", **fields):
        return self.command("start", engine=engine, text=text, **fields)

    def request(self, run):
        state = self.wait_for(
            lambda state: any(row["run_id"] == run["run_id"] and row["status"] == "pending"
                              for row in state["requests"]),
        )
        return next(row for row in state["requests"] if row["run_id"] == run["run_id"])

    @staticmethod
    def exact(request):
        return {key: request[key] for key in ("id", "run_id", "conversation_id", "digest")}

    def finish(self, run):
        return self.wait_for(
            lambda state: any(row["id"] == run["run_id"] and row["status"] == "succeeded"
                              for row in state["runs"]),
        )

    def test_loopback_server_binds_without_resolving_a_hostname(self):
        with patch("socket.getfqdn", side_effect=AssertionError("unexpected reverse DNS")):
            with LocalServer(0, self.workbench) as server:
                self.assertEqual(server.server_name, "127.0.0.1")
                self.assertEqual(server.origin, f"http://127.0.0.1:{server.server_port}")

    def test_correlates_two_decisions_and_replay_without_affecting_project(self):
        before = self.fixture.read_bytes()
        first = self.begin()
        second = self.begin("fixture-approval", text="Inspect proposed change")
        question = self.request(first)
        approval = self.request(second)
        with self.assertRaises(CommandError) as error:
            self.command("decide", **self.exact(question), decision="approve")
        self.assertEqual(error.exception.status, 409)
        with self.assertRaises(CommandError):
            self.command("answer", **(self.exact(question) | {"digest": approval["digest"]}), text="Juniper")

        commands = [operation("answer", **self.exact(question), text=label)
                    for label in ("Juniper", "Teak")]

        def attempt(command):
            try:
                return self.workbench.command(command)
            except CommandError as exc:
                return exc.status

        with concurrent.futures.ThreadPoolExecutor() as pool:
            results = list(pool.map(attempt, commands))
        winner = next(i for i, result in enumerate(results) if isinstance(result, dict))
        self.assertEqual(results[1 - winner], 409)
        self.assertEqual(self.workbench.command(commands[winner]), results[winner])
        with self.assertRaises(CommandError):
            self.workbench.command(commands[winner] | {"text": "Changed reply"})
        state = self.finish(first)
        self.assertEqual(next(r for r in state["requests"] if r["id"] == approval["id"])["status"], "pending")
        self.command("decide", **self.exact(approval), decision="deny")
        state = self.finish(second)
        stages = [r["status"] for r in state["receipts"] if r["request_id"] == question["id"]]
        self.assertEqual(stages, ["queued", "accepted", "delivered"])
        self.assertEqual(self.fixture.read_bytes(), before)

    def test_handoff_preview_binds_revision_and_conversation(self):
        first = self.begin()
        with self.assertRaises(CommandError):
            self.command("handoff_preview", conversation_id=first["conversation_id"],
                         engine="fixture-approval", text="Selected context")
        self.command("answer", **self.exact(self.request(first)), text="Juniper")
        self.finish(first)
        context = {
            "conversation_id": first["conversation_id"], "engine": "fixture-approval",
            "text": "Selected context", "paths": ["station.json"],
        }
        preview = self.command("handoff_preview", **context)
        self.assertIn("Juniper", preview["text"])
        self.assertEqual(len(self.workbench.state()["runs"]), 1)
        self.fixture.write_text('{"station": "Oak"}\n', encoding="utf-8")
        with self.assertRaises(CommandError) as error:
            self.command("handoff_commit", **context, digest=preview["digest"])
        self.assertEqual(error.exception.status, 409)
        new_preview = self.command("handoff_preview", **context)
        second = self.command("handoff_commit", **context, digest=new_preview["digest"])
        self.assertEqual(first["conversation_id"], second["conversation_id"])
        self.assertNotEqual(first["run_id"], second["run_id"])
        approval = self.request(second)
        self.command("decide", **self.exact(approval), decision="deny")
        self.finish(second)

    def test_recovery_preserves_draft_and_refuses_automatic_replay(self):
        first = self.begin()
        self.command("answer", **self.exact(self.request(first)), text="Juniper")
        self.finish(first)
        cid = first["conversation_id"]
        self.command("draft", conversation_id=cid, text="Retain this", expected_rev=0)
        one = self.command("enqueue", conversation_id=cid, text="First")
        two = self.command("enqueue", conversation_id=cid, text="Second")
        self.command("queue_edit", id=two["id"], text="Edited")
        self.command("queue_move", id=two["id"], direction="up")
        with self.assertRaises(CommandError):
            self.command("dispatch", id=one["id"], expected_text="First",
                         expected_engine="fixture-question", expected_account="Offline")
        with patch.object(self.workbench, "_launch") as launch:
            interrupted = self.command("dispatch", id=two["id"], expected_text="Edited",
                                       expected_engine="fixture-question", expected_account="Offline")
            self.assertEqual(launch.call_count, 1)
        self.workbench.close()
        self.workbench = Workbench(self.root, self.db, offline=True)
        state = self.workbench.state()
        self.assertEqual([row["status"] for row in state["runs"]], ["succeeded", "interrupted"])
        self.assertEqual([row["status"] for row in state["queue"]], ["uncertain", "queued"])
        self.assertEqual(state["conversations"][0]["draft"], "Retain this")
        with self.assertRaises(CommandError):
            self.command("dispatch", id=one["id"], expected_text="First",
                         expected_engine="fixture-question", expected_account="Offline")
        self.command("reconcile", run_id=interrupted["run_id"])
        self.assertIn(
            "Review recorded. The host did not resend the task.",
            [event["text"] for event in self.workbench.state()["events"] if event["run_id"] == interrupted["run_id"]],
        )
        self.assertEqual(len(self.workbench.state()["runs"]), 2)
        self.command("queue_remove", id=one["id"])

    def test_host_killed_after_committed_dispatch_intent_preserves_uncertainty(self):
        run = self.begin()
        self.command("answer", **self.exact(self.request(run)), text="Juniper")
        self.finish(run)
        queued = self.command("enqueue", conversation_id=run["conversation_id"], text="Inspect sample")
        self.workbench.close()
        dispatch_child = """
from pathlib import Path
import sys
import threading
from interleave.host import Workbench

def stop_before_dispatch(*args):
    print("intent committed", flush=True)
    threading.Event().wait()

with Workbench(Path(sys.argv[1]), Path(sys.argv[2]), offline=True) as host:
    host._launch = stop_before_dispatch
    host.command({"action": "dispatch", "id": sys.argv[3], "op_id": "crash-test-dispatch",
                  "expected_text": "Inspect sample", "expected_engine": "fixture-question",
                  "expected_account": "Offline"})
"""
        child = subprocess.Popen(
            [sys.executable, "-c", dispatch_child, str(self.root), str(self.db), queued["id"]],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                self.assertTrue(selector.select(5), "Dispatch checkpoint timed out.")
            self.assertEqual(child.stdout.readline().strip(), "intent committed")
        finally:
            child.kill()
            child.communicate(timeout=5)
        self.workbench = Workbench(self.root, self.db, offline=True)
        state = self.workbench.state()
        self.assertEqual(state["queue"][0]["status"], "uncertain")
        interrupted = state["runs"][-1]
        self.assertEqual(interrupted["status"], "interrupted")
        self.assertEqual([r["status"] for r in state["receipts"] if r["run_id"] == interrupted["id"]],
                         ["queued", "uncertain"])
        self.assertEqual(len(self.workbench.state()["runs"]), 2)

    def test_provider_can_withdraw_request_from_independent_reader(self):
        release = threading.Event()
        responses = []

        def provider(engine, project, prompt, emit, cancel):
            emit("withdraw", {"id": "early"})
            responses.append(emit("question", {"id": "early", "text": "Already withdrawn"}))

            def withdraw():
                if release.wait(2):
                    emit("withdraw", {"id": "waiting"})

            reader = threading.Thread(target=withdraw)
            reader.start()
            responses.append(emit("question", {"id": "waiting", "text": "A question"}))
            reader.join(timeout=2)

        with patch("interleave.host.run_fixture", provider):
            run = self.begin()
            request = self.request(run)
            release.set()
            state = self.finish(run)
        self.assertEqual(responses, [None, None])
        self.assertEqual([row["status"] for row in state["requests"]], ["withdrawn"])
        with self.assertRaises(CommandError):
            self.command("answer", **self.exact(request), text="Late")

    def test_structured_choices_and_failed_transport_are_distinct(self):
        callbacks = []
        received = []

        def provider(engine, project, prompt, emit, cancel):
            callbacks.append(emit)
            received.append(emit("question", {
                "id": "structured",
                "text": "Choose a label.",
                "options": [{"label": "Juniper", "description": "Use the stored label."}, {"label": "Oak"}],
                "allow_other": False,
            }))
            raise RuntimeError("The decision transport closed.")

        with patch("interleave.host.run_fixture", provider):
            run = self.begin()
            request = self.request(run)
            self.assertEqual(request["options"][0], {"label": "Juniper", "description": "Use the stored label."})
            self.assertFalse(request["allow_other"])
            with self.assertRaises(CommandError):
                self.command("answer", **self.exact(request), text="Invalid")
            self.assertEqual(self.request(run)["status"], "pending")
            self.command("answer", **self.exact(request), text="Juniper")
            state = self.wait_for(lambda value: value["runs"][0]["status"] == "failed")
        self.assertEqual(received, ["Juniper"])
        self.assertEqual(state["requests"][0]["status"], "uncertain")
        callbacks[0]("decision_sent", {"id": "structured"})
        callbacks[0]("question", {"id": "late", "text": "This run has stopped."})
        state = self.workbench.state()
        self.assertEqual(state["runs"][0]["status"], "failed")
        self.assertEqual(len(state["requests"]), 1)
        self.assertEqual([row["status"] for row in state["receipts"] if row["kind"] == "decision"],
                         ["queued", "accepted", "uncertain"])

    def test_crash_after_claiming_decision_keeps_transport_uncertain(self):
        self.workbench.close()
        child_code = """
from pathlib import Path
import sys
import threading
import time
from unittest.mock import patch
from interleave.host import Workbench

def provider(engine, project, prompt, emit, cancel):
    emit("question", {"id": "ask", "text": "Choose a label"})
    print("decision claimed", flush=True)
    threading.Event().wait()

with patch("interleave.host.run_fixture", provider), Workbench(
    Path(sys.argv[1]), Path(sys.argv[2]), offline=True
) as host:
    host.command({"action": "start", "op_id": "start", "engine": "fixture-question", "text": "Read samples",
                  "expected_account": "Offline"})
    while not (requests := host.state()["requests"]):
        time.sleep(.01)
    exact = {key: requests[0][key] for key in ("id", "run_id", "conversation_id", "digest")}
    host.command({"action": "answer", "op_id": "answer", "text": "Juniper", **exact})
    threading.Event().wait()
"""
        child = subprocess.Popen(
            [sys.executable, "-c", child_code, str(self.root), str(self.db)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                self.assertTrue(selector.select(5), "Decision claim timed out.")
            self.assertEqual(child.stdout.readline().strip(), "decision claimed")
        finally:
            child.kill()
            child.communicate(timeout=5)
        self.workbench = Workbench(self.root, self.db, offline=True)
        state = self.workbench.state()
        self.assertEqual(state["runs"][0]["status"], "interrupted")
        self.assertEqual(state["requests"][0]["status"], "uncertain")
        self.assertEqual([row["status"] for row in state["receipts"] if row["kind"] == "decision"],
                         ["queued", "accepted", "uncertain"])

    def test_reviewed_followup_rejects_changed_text_engine_or_account(self):
        run = self.begin()
        self.command("answer", **self.exact(self.request(run)), text="Juniper")
        self.finish(run)
        cid = run["conversation_id"]
        self.command("draft", conversation_id=cid, text="Stale composer", expected_rev=0)
        queued = self.command("enqueue", conversation_id=cid, text="Old", expected_rev=1)
        self.assertEqual(self.workbench.state()["conversations"][0]["draft"], "")
        review = {"id": queued["id"], "expected_text": "Old", "expected_engine": "fixture-question",
                  "expected_account": "Offline"}
        self.command("queue_edit", id=queued["id"], text="Edited")
        with self.assertRaisesRegex(CommandError, "follow-up or engine settings changed"):
            self.command("dispatch", **review)
        with self.assertRaisesRegex(CommandError, "follow-up or engine settings changed"):
            self.command("dispatch", **(review | {"expected_text": "Edited", "expected_account": "Changed"}))

        self.command("draft", conversation_id=cid, text="Old handoff draft", expected_rev=2)
        handoff = {"conversation_id": cid, "engine": "fixture-approval", "text": "Switch and inspect"}
        preview = self.command("handoff_preview", **handoff)
        next_run = self.command("handoff_commit", **handoff, digest=preview["digest"])
        self.assertEqual(self.workbench.state()["conversations"][0]["draft"], "")
        self.command("decide", **self.exact(self.request(next_run)), decision="deny")
        self.finish(next_run)
        with self.assertRaisesRegex(CommandError, "follow-up or engine settings changed"):
            self.command("dispatch", **(review | {"expected_text": "Edited"}))
        self.assertEqual(len(self.workbench.state()["runs"]), 2)

    def test_uncommitted_start_recovery_rejects_a_destination_changed_across_restart(self):
        pending = operation("start", engine="fixture-question", text="Read", expected_model="old")
        self.workbench.close()
        self.workbench = Workbench(self.root, self.db, offline=True)
        original = self.workbench._available_engines
        with patch.object(self.workbench, "_available_engines", side_effect=lambda: [
            {**route, "model": "new"} if route["id"] == "fixture-question" else route
            for route in original()
        ]):
            self.assertEqual(self.command("operation_status", id=pending["op_id"]), {"status": "unknown"})
            with self.assertRaisesRegex(CommandError, "account or model changed"):
                self.workbench.command(pending)
            self.assertEqual(self.workbench.state()["runs"], [])
            run = self.begin(expected_model="new")
            self.request(run)

    def test_handoff_digest_rejects_a_different_target_model(self):
        first = self.begin()
        self.command("answer", **self.exact(self.request(first)), text="Juniper")
        self.finish(first)
        observed_model = "old"
        original = self.workbench._available_engines

        def revised_route():
            return [{**route, "model": observed_model} if route["id"] == "fixture-approval" else route
                    for route in original()]

        with patch.object(self.workbench, "_available_engines", side_effect=revised_route):
            context = {"conversation_id": first["conversation_id"], "engine": "fixture-approval",
                       "text": "Read", "expected_account": "Offline", "expected_model": "old"}
            preview = self.command("handoff_preview", **context)
            self.assertEqual((preview["account"], preview["model"]), ("Offline", "old"))
            observed_model = "new"
            with self.assertRaisesRegex(CommandError, "account or model changed"):
                self.command("handoff_commit", **context, digest=preview["digest"])
            with self.assertRaisesRegex(CommandError, "preview changed"):
                self.command("handoff_commit", **(context | {"expected_model": "new"}), digest=preview["digest"])
            self.assertEqual(len(self.workbench.state()["runs"]), 1)

    def test_operation_lookup_recovers_exact_result_without_writes(self):
        first = operation("start", engine="fixture-question", text="Show samples")
        result = self.workbench.command(first)
        self.request(result)
        prior = self.workbench.state()["cursor"]
        self.assertEqual(self.workbench.command({"action": "operation_status", "id": first["op_id"]}),
                         {"status": "committed", "result": result})
        self.assertEqual(self.workbench.command({"action": "operation_status", "id": "unknown"}),
                         {"status": "unknown"})
        self.assertEqual(self.workbench.state()["cursor"], prior)
        self.assertEqual(self.workbench.command(first), result)

    def test_deleted_run_cannot_replay_after_lost_response(self):
        command = operation("start", engine="fixture-question", text="Show samples")
        result = self.workbench.command(command)
        self.command("answer", **self.exact(self.request(result)), text="Juniper")
        self.finish(result)
        self.command("delete", conversation_id=result["conversation_id"])
        status = self.workbench.command({"action": "operation_status", "id": command["op_id"]})
        self.assertEqual(status, {"status": "committed", "result": {"retired": True}})
        self.assertEqual(self.workbench.command(command), {"retired": True})
        self.assertEqual(self.workbench.state()["runs"], [])

    @unittest.skipIf(sqlite3.sqlite_version_info < (3, 35, 0), "SQLite lacks DROP COLUMN for schema setup")
    def test_previous_request_schema_migrates_without_inventing_delivery(self):
        run = self.begin()
        self.command("answer", **self.exact(self.request(run)), text="Juniper")
        self.finish(run)
        self.workbench.close()
        with sqlite3.connect(self.db) as db:
            db.execute("ALTER TABLE requests DROP COLUMN allow_other")
            db.execute("ALTER TABLE requests DROP COLUMN options")
            db.execute("DELETE FROM receipts WHERE status = 'delivered'")
        self.workbench = Workbench(self.root, self.db, offline=True)
        request = self.workbench.state()["requests"][0]
        self.assertEqual(request["status"], "uncertain")
        self.assertEqual(request["options"], [])
        self.assertTrue(request["allow_other"])

    def test_project_replacement_and_artifact_errors_are_sanitized(self):
        with self.assertRaises(CommandError) as missing:
            self.command("artifact_read", path="missing.md")
        self.assertEqual(missing.exception.status, 404)
        self.assertIn("missing", str(missing.exception))
        with self.assertRaisesRegex(CommandError, "format is unavailable"):
            self.command("artifact_read", path="file.exe")
        revision = self.command("artifact_read", path="station.json")["revision"]
        self.fixture.write_text("changed", encoding="utf-8")
        with self.assertRaises(CommandError) as conflict:
            self.command("artifact_save", path="station.json", text="reviewed", revision=revision)
        self.assertEqual(conflict.exception.status, 409)
        self.root.rename(self.root.with_name("original"))
        self.root.mkdir()
        self.fixture.write_text("replacement", encoding="utf-8")
        state = self.workbench.state()
        self.assertEqual(state["artifacts"], [])
        self.assertFalse(state["project"]["available"])
        for command in [
            operation("artifact_read", path="station.json"),
            operation("artifact_save", path="station.json", text="reviewed", revision=revision),
            operation("start", engine="fixture-question", text="Read"),
        ]:
            with self.assertRaisesRegex(CommandError, "working folder changed"):
                self.workbench.command(command)
        self.assertEqual(self.fixture.read_text(encoding="utf-8"), "replacement")

    def test_archive_ownership_survives_reexport_and_blocks_live_handoff(self):
        first = self.begin(text="First source")
        second = self.begin(text="Second source")
        for run in (first, second):
            self.command("answer", **self.exact(self.request(run)), text="Juniper")
            self.finish(run)
        archive = self.command("export", ids=[first["conversation_id"], second["conversation_id"]],
                               paths=["station.json"])
        archive["artifacts"][0]["conversation_index"] = 1
        restored = self.command("import", archive=archive)["ids"]
        artifacts = self.workbench.state()["artifacts"]
        asset = next(item for item in artifacts if item.get("imported"))
        self.assertEqual(asset["conversation_id"], restored[1])
        with self.assertRaisesRegex(CommandError, "owns"):
            self.command("export", ids=[restored[0]], paths=[asset["path"]])
        result = self.command("export", ids=restored, paths=[asset["path"]])
        self.assertEqual(result["artifacts"][0]["conversation_index"], 1)
        with self.assertRaisesRegex(CommandError, "read-only"):
            self.command("handoff_preview", conversation_id=first["conversation_id"],
                         engine="fixture-approval", text="Switch and inspect", paths=[asset["path"]])
        self.command("delete", conversation_id=restored[0])
        self.assertIn(asset, self.workbench.state()["artifacts"])
        self.command("delete", conversation_id=restored[1])
        self.assertNotIn(asset, self.workbench.state()["artifacts"])

    def test_database_lock_and_project_binding(self):
        with self.assertRaisesRegex(RuntimeError, "already owns"):
            Workbench(self.root, self.db, offline=True)
        other = self.root.with_name("different")
        other.mkdir()
        self.workbench.close()
        with self.assertRaisesRegex(RuntimeError, "different project"):
            Workbench(other, self.db, offline=True)

    def test_expired_and_cancelled_requests_are_rejected(self):
        first = self.begin()
        question = self.request(first)
        self.now += 301
        with self.assertRaises(CommandError) as error:
            self.command("answer", **self.exact(question), text="Late")
        self.assertEqual(error.exception.status, 409)
        reopened = self.wait_for(lambda state: state["requests"][0]["status"] == "expired")
        self.assertEqual(self.exact(reopened["requests"][0]), self.exact(question))
        self.assertFalse(any(r["request_id"] == question["id"] for r in reopened["receipts"]))
        second = self.begin("fixture-approval")
        approval = self.request(second)
        self.command("stop", run_id=second["run_id"])
        state = self.wait_for(lambda state: any(row["status"] == "cancelled" for row in state["runs"]))
        self.assertEqual(state["requests"][-1]["status"], "withdrawn")
        with self.assertRaises(CommandError):
            self.command("decide", **self.exact(approval), decision="deny")
        self.assertFalse(any(r["request_id"] == approval["id"] for r in self.workbench.state()["receipts"]))

    def test_terminal_outcome_survives_waiting_callback_wake_after_cancel(self):
        called = threading.Event()
        result = []
        original_wait = self.workbench.condition.wait

        def wait_after_terminal(timeout=None):
            if threading.current_thread().name != "test-request-callback":
                return original_wait(timeout)
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                run = self.workbench.db.execute("SELECT status FROM runs").fetchone()
                if run is not None and run["status"] == "cancelled":
                    return True
                original_wait(timeout)
            return False

        def provider(engine, project, prompt, emit, cancel):
            def request():
                try:
                    result.append(emit("question", {"id": "late", "text": "Wait for operator"}))
                finally:
                    called.set()

            callback = threading.Thread(target=request, name="test-request-callback", daemon=True)
            callback.start()
            if not cancel.wait(3):
                raise RuntimeError("Test cancellation timed out.")

        with (patch("interleave.host.run_fixture", provider),
              patch.object(self.workbench.condition, "wait", side_effect=wait_after_terminal)):
            run = self.begin()
            waiting = self.request(run)
            self.command("stop", run_id=run["run_id"])
            self.assertTrue(called.wait(4))
        state = self.workbench.state()
        self.assertEqual(state["runs"][0]["status"], "cancelled")
        self.assertEqual(state["requests"][0]["id"], waiting["id"])
        self.assertEqual(state["requests"][0]["status"], "withdrawn")
        self.assertEqual(result, [None])

    def test_archive_round_trip_supports_many_events_and_full_artifact(self):
        run = self.begin(text="\n\n Preserve conversation contents")
        self.command("answer", **self.exact(self.request(run)), text="Juniper")
        self.finish(run)
        with self.workbench.condition, self.workbench.db:
            self.workbench.db.execute("DELETE FROM events WHERE run_id = ?", (run["run_id"],))
            self.workbench.db.executemany(
                "INSERT INTO events(run_id, kind, text, created) VALUES (?, 'message', ?, ?)",
                ((run["run_id"], f"Sample {i}", self.now) for i in range(5001)),
            )
        body = "a" * MAX_ARTIFACT_TEXT
        self.fixture.write_text(body, encoding="utf-8")
        archive = self.command("export", ids=[run["conversation_id"]], paths=["station.json"])
        self.assertEqual(len(archive["conversations"][0]["events"]), 5001)
        self.assertEqual(archive["artifacts"][0]["text"], body)
        restored = self.command("import", archive=archive)["ids"][0]
        state = self.workbench.state()
        restored_run = next(item["id"] for item in state["runs"] if item["conversation_id"] == restored)
        restored_events = [item["text"] for item in state["events"] if item["run_id"] == restored_run]
        self.assertEqual(restored_events, [f"Sample {i}" for i in range(5001)])
        imported = next(item for item in state["artifacts"] if item.get("conversation_id") == restored)
        self.assertEqual(self.command("artifact_read", path=imported["path"])["text"], body)

    def test_archive_rejects_selection_exceeding_import_size(self):
        run = self.begin()
        self.command("answer", **self.exact(self.request(run)), text="Juniper")
        self.finish(run)
        paths = [f"notes{i}.txt" for i in range(3)]
        for path in paths:
            (self.root / path).write_text("a" * MAX_ARTIFACT_TEXT, encoding="utf-8")
        with self.assertRaisesRegex(CommandError, "export is too large"):
            self.command("export", ids=[run["conversation_id"]], paths=paths)

    def test_provider_output_is_chunked_without_losing_text(self):
        content = "Run update. " * 11_000

        def provider(engine, project, prompt, emit, cancel):
            emit("message", {"text": content})

        with patch("interleave.host.run_fixture", provider):
            run = self.begin()
            state = self.finish(run)
        messages = [item["text"] for item in state["events"] if item["kind"] == "message"]
        self.assertTrue(all(len(message) <= MAX_TEXT for message in messages))
        self.assertEqual("".join(messages), content)
        archive = self.command("export", ids=[run["conversation_id"]])
        self.assertEqual("".join(item["text"] for item in archive["conversations"][0]["events"]
                                 if item["kind"] == "message"), content)

    def test_portable_archive_is_inert_and_invalid_restore_rolls_back(self):
        first = self.begin(text=f"Read {self.root} with token=abcd0123456789")
        second = self.begin(text="Only the first conversation is selected")
        for run in (first, second):
            self.command("answer", **self.exact(self.request(run)), text="Juniper")
            self.finish(run)
        archive = self.command("export", ids=[first["conversation_id"]], paths=["station.json"])
        serialized = json.dumps(archive)
        for forbidden in (str(self.root), "abcd0123456789", second["conversation_id"], first["run_id"]):
            self.assertNotIn(forbidden, serialized)
        self.assertEqual(len(archive["conversations"]), 1)
        self.assertIn("Juniper", archive["artifacts"][0]["text"])
        copied_project = self.root.with_name("fresh")
        copied_project.mkdir()
        with Workbench(copied_project, self.db.with_name("fresh.sqlite3"), offline=True) as fresh:
            restore = fresh.command(operation("import", archive=archive))
            state = fresh.state()
            self.assertEqual(state["runs"][0]["status"], "imported")
            self.assertEqual(state["requests"], [])
            self.assertEqual(state["queue"], [])
            restored_path = state["artifacts"][0]["path"]
            restored = fresh.command(operation("artifact_read", path=restored_path))
            self.assertIn("Juniper", restored["text"])
            self.assertTrue(restored["imported"])
            malformed = archive | {"artifacts": [{"name": "../unknown", "kind": "text"}]}
            with self.assertRaises(CommandError):
                fresh.command(operation("import", archive=malformed))
            self.assertEqual(len(fresh.state()["conversations"]), 1)
            fresh.command(operation("delete", conversation_id=restore["ids"][0]))
            final = fresh.state()
            self.assertEqual(final["conversations"], [])
            self.assertEqual(final["artifacts"], [])

    def test_fifty_sessions_share_one_projection(self):
        for i in range(50):
            self.begin("fixture-approval" if i % 2 else "fixture-question", text=f"Station run {i + 1}")
        state = self.wait_for(lambda state: len(state["requests"]) == 50)
        runs = {run["id"]: run for run in state["runs"]}
        self.assertEqual(len(runs), 50)
        self.assertEqual(
            {(request["run_id"], request["conversation_id"]) for request in state["requests"]},
            {(run["id"], run["conversation_id"]) for run in runs.values() if run["status"] == "awaiting_input"},
        )

    def test_api_requires_exact_host_origin_and_token(self):
        with LocalServer(0, self.workbench) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                def request(method, url, headers=None, body=None):
                    connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=3)
                    try:
                        connection.request(method, url, body=body, headers=headers or {})
                        response = connection.getresponse()
                        return response.status, json.load(response)
                    finally:
                        connection.close()

                auth = {"Authorization": f"Bearer {server.token}"}
                status, payload = request("GET", "/api/state")
                self.assertEqual(status, 401)
                self.assertNotIn("project", payload)
                self.assertEqual(request("GET", "/api/state", auth | {"Host": "other.invalid"})[0], 400)
                self.assertEqual(request("GET", "/api/state", auth | {"Origin": "https://other.invalid"})[0], 403)
                self.assertEqual(request("GET", "/api/state", auth)[0], 200)
                payload = json.dumps(operation("start", engine="fixture-question", text="Read station data"))
                meta = auth | {"Content-Type": "application/json"}
                self.assertEqual(request("POST", "/api/command", meta, body=payload)[0], 403)
                status, output = request("POST", "/api/command", meta | {"Origin": server.origin}, body=payload)
                self.assertEqual(status, 200)
                self.assertIn("run_id", output["result"])
            finally:
                server.shutdown()
                thread.join(timeout=2)
