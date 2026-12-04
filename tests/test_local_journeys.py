from contextlib import contextmanager
import http.client
import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from uuid import uuid4


def request(port, token, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    headers = {"Authorization": f"Bearer {token}"}
    try:
        if body is None:
            connection.request("GET", "/api/state", headers=headers)
        else:
            headers.update({"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{port}"})
            connection.request("POST", "/api/command", body=json.dumps(body), headers=headers)
        response = connection.getresponse()
        return response.status, json.load(response)
    finally:
        connection.close()


class LocalJourneyTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.database = self.directory / "live.sqlite3"
        self.source = self.directory / "source"
        self.target = self.directory / "target"

    @staticmethod
    def launch_args(database):
        return [sys.executable, "-m", "interleave", "--demo", "--no-browser", "--db", str(database)]

    @contextmanager
    def open_host(self, state_dir, database):
        env = dict(os.environ, XDG_STATE_HOME=str(state_dir))
        with subprocess.Popen(self.launch_args(database), env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                with selectors.DefaultSelector() as ready:
                    ready.register(child.stdout, selectors.EVENT_READ)
                    self.assertTrue(ready.select(10), "The local host did not start.")
                    launch = child.stdout.readline().strip()
                origin, credential = launch.split("/#")
                self.assertTrue(origin.startswith("http://127.0.0.1:"))
                port = int(origin.rsplit(":", 1)[1])
                yield lambda body=None: request(port, credential, body)
            finally:
                if child.poll() is None:
                    child.send_signal(signal.SIGINT)
                try:
                    _, error = child.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.communicate(timeout=5)
                    raise
            self.assertEqual(child.returncode, 0, error)

    def command(self, client, action, *, op_id=None, status=200, **fields):
        code, result = client({"action": action, "op_id": op_id or uuid4().hex, **fields})
        self.assertEqual(code, status, result)
        return result.get("result") if status == 200 else result

    def state(self, client):
        code, snapshot = client()
        self.assertEqual(code, 200)
        return snapshot

    def wait_for(self, client, condition):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            snapshot = self.state(client)
            if condition(snapshot):
                return snapshot
            time.sleep(0.025)
        self.fail("The expected local host state did not appear.")

    def start(self, client, text):
        return self.command(client, "start", text=text, engine="fixture-approval", expected_account="Offline")

    def pending(self, client, run):
        snapshot = self.wait_for(client, lambda state: any(
            row["run_id"] == run["run_id"] and row["status"] == "pending" for row in state["requests"]
        ))
        return next(row for row in snapshot["requests"] if row["run_id"] == run["run_id"])

    @staticmethod
    def exact(row):
        return {key: row[key] for key in ("id", "run_id", "conversation_id", "digest")}

    def test_return_to_a_deferred_request_after_another_client_decides(self):
        with self.open_host(self.source, self.database) as client:
            first = self.start(client, "Review the station change")
            second = self.start(client, "Keep this request pending")
            reviewed = self.pending(client, first)
            other = self.pending(client, second)
            reopened = self.state(client)
            self.assertEqual(reopened["project"]["name"], "demo")
            self.assertIn(reviewed, reopened["requests"])
            self.assertIn(other, reopened["requests"])
            approval = dict(self.exact(reviewed), decision="approve")
            approved_operation = uuid4().hex
            result = self.command(client, "decide", op_id=approved_operation, **approval)
            self.assertEqual(result, {"id": reviewed["id"], "status": "submitted"})
            self.wait_for(client, lambda state: any(
                row["id"] == reviewed["id"] and row["status"] == "approved" for row in state["requests"]
            ))

            # This client had put the approval aside while a second connection acted.
            stale = self.command(client, "decide", status=409, **dict(approval, decision="deny"))
            self.assertIn("already been resolved", stale["error"])
            self.assertEqual(self.command(client, "operation_status", id=approved_operation),
                             {"status": "committed", "result": result})
            self.assertEqual(self.command(client, "decide", op_id=approved_operation, **approval), result)
            snapshot = self.state(client)
            self.assertIn(other, snapshot["requests"])
            receipts = [row for row in snapshot["receipts"] if row["kind"] == "decision"]
            self.assertEqual([row["status"] for row in receipts], ["queued", "accepted", "delivered"])
            self.assertEqual({(row["request_id"], row["run_id"]) for row in receipts},
                             {(reviewed["id"], first["run_id"])})

        station_file = self.source / "interleave" / "demo" / "station.json"
        self.assertEqual(json.loads(station_file.read_text()), {"station": "Juniper", "sample_count": 7})
        with self.open_host(self.source, self.database) as client:
            snapshot = self.state(client)
            statuses = {row["id"]: row["status"] for row in snapshot["requests"]}
            self.assertEqual(statuses, {reviewed["id"]: "approved", other["id"]: "withdrawn"})
            self.assertEqual([row for row in snapshot["receipts"] if row["kind"] == "decision"], receipts)

    def test_restore_and_delete_keep_independent_copies(self):
        with self.open_host(self.source, self.database) as client:
            run = self.start(client, "Review fixture token=ExampleSecret42")
            pending = self.pending(client, run)
            self.command(client, "delete", status=409, conversation_id=run["conversation_id"])
            self.command(client, "decide", **self.exact(pending), decision="deny")
            self.wait_for(client, lambda state: state["runs"][0]["status"] == "succeeded")
            conversation = run["conversation_id"]
            self.command(client, "enqueue", conversation_id=conversation, text="Hold this follow-up")
            self.command(client, "draft", conversation_id=conversation, expected_rev=0, text="Draft marker")
            recorded = self.state(client)
            self.assertTrue(recorded["receipts"])
            archive = self.command(client, "export", ids=[conversation], paths=["station.diff"])
            saved = self.directory / "export.json"
            saved.write_text(json.dumps(archive))
            self.assertNotIn("ExampleSecret42", saved.read_text())

        backup = self.directory / "backup.sqlite3"
        restored = self.directory / "restore-test.sqlite3"
        shutil.copy2(self.database, backup)
        shutil.copy2(backup, restored)
        with self.open_host(self.source, restored) as client:
            snapshot = self.state(client)
            for key in ("conversations", "runs", "events", "queue", "requests", "receipts"):
                self.assertEqual(snapshot[key], recorded[key], key)
            new_run = self.start(client, "Confirm the restored database accepts work")
            self.assertNotEqual(new_run["run_id"], run["run_id"])

        other_env = dict(os.environ, XDG_STATE_HOME=str(self.target))
        refused = subprocess.run(self.launch_args(restored), env=other_env, timeout=10,
                                 check=False, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 1)
        self.assertIn("different project directory", refused.stderr)

        backup_bytes = backup.read_bytes()
        archive_bytes = saved.read_bytes()
        artifact = self.source / "interleave" / "demo" / "station.diff"
        working_bytes = artifact.read_bytes()
        with self.open_host(self.source, self.database) as client:
            self.command(client, "delete", conversation_id=conversation)
            snapshot = self.state(client)
            for key in ("conversations", "runs", "events", "queue", "requests", "receipts"):
                self.assertEqual(snapshot[key], [], key)
        self.assertEqual(artifact.read_bytes(), working_bytes)
        self.assertEqual(saved.read_bytes(), archive_bytes)
        self.assertEqual(backup.read_bytes(), backup_bytes)

        with self.open_host(self.target, self.directory / "target.sqlite3") as client:
            imported = self.command(client, "import", archive=json.loads(archive_bytes))
            snapshot = self.state(client)
            self.assertEqual([row["status"] for row in snapshot["runs"]], ["imported"])
            imported_files = [item for item in snapshot["artifacts"] if item.get("imported")]
            self.assertEqual([item["kind"] for item in imported_files], ["diff"])
            self.assertEqual(snapshot["receipts"], [])
            self.assertEqual(snapshot["requests"], [])
            self.assertNotEqual(imported["conversation_id"], conversation)
            self.command(client, "enqueue", status=409, conversation_id=imported["conversation_id"],
                         text="Never dispatch an imported conversation")
