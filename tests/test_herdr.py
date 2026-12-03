"""Test the read-only Herdr boundary with an isolated Unix socket."""

import json
import os
import socket
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

from interleave.__main__ import LocalServer
from interleave.herdr import HerdrObserver
from interleave.host import Workbench


@unittest.skipUnless(hasattr(socket, "AF_UNIX") and hasattr(os, "geteuid"), "requires a Unix host")
class HerdrTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="interleave-hc-", dir="/tmp")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        self.project = self.root / "project"
        self.project.mkdir()
        self.endpoint = self.root / "hc.sock"
        stat = self.project.stat()
        self.identity = (stat.st_dev, stat.st_ino)
        self.observer = HerdrObserver(self.endpoint, "t1b", self.project, self.identity)
        self.requests = []
        self.reply = {
            "address": "t1b",
            "created_ms": 1234,
            "cwd": str(self.project),
            "foreground": {"cwd": str(self.project), "argv": ["private argument"]},
            "state": "live",
            "status": {"state": "blocked", "kind": "question", "msg": "private message"},
            "title": "private title",
        }

    def serve(self, *, response_gate=None):
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.settimeout(0.05)
        listener.bind(str(self.endpoint))
        listener.listen()
        quit_now = threading.Event()

        def accept_once():
            try:
                connection, _ = listener.accept()
            except TimeoutError:
                return
            with connection:
                connection.settimeout(1)
                try:
                    with connection.makefile("rb") as reader:
                        payload = reader.readline(1024)
                    if payload:
                        self.requests.append(json.loads(payload))
                        if response_gate is not None:
                            response_gate.wait(1)
                        message = {"jsonrpc": "2.0", "id": 1, "result": self.reply}
                        connection.sendall(json.dumps(message).encode() + b"\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def run():
            while not quit_now.is_set():
                accept_once()

        worker = threading.Thread(target=run, daemon=True)
        worker.start()

        def stop():
            if quit_now.is_set():
                return
            quit_now.set()
            if response_gate is not None:
                response_gate.set()
            worker.join(2)
            listener.close()
            self.endpoint.unlink()

        self.addCleanup(stop)
        return stop

    def test_observes_only_the_configured_terminal_and_exports_known_status(self):
        self.serve()
        self.assertEqual(self.observer.snapshot(), {
            "terminal": "t1b", "state": "live",
            "reported_status": "blocked", "reported_block_reason": "question",
        })
        self.assertEqual(self.requests, [
            {"jsonrpc": "2.0", "id": 1, "method": "terminal.get", "params": {"terminal": "t1b"}},
        ])

    def test_reports_unknown_status_and_separate_terminal_completion(self):
        self.serve()
        self.reply["status"] = {"state": "done"}
        self.assertEqual(self.observer.snapshot()["reported_status"], "done")
        self.assertEqual(self.observer.snapshot()["state"], "live")
        self.reply["status"] = None
        self.assertEqual(self.observer.snapshot()["reported_status"], "unknown")
        self.reply.update(state="finished", foreground=None)
        self.assertEqual(self.observer.snapshot(), {"terminal": "t1b", "state": "finished"})

    def test_withholds_status_after_live_foreground_leaves_project(self):
        self.serve()
        self.assertEqual(self.observer.snapshot()["state"], "live")
        external = self.root / "project-other"
        external.mkdir()
        link = self.project / "external"
        link.symlink_to(external, target_is_directory=True)
        self.reply["foreground"] = {"cwd": str(link)}
        result = self.observer.snapshot()
        self.assertEqual(result["state"], "unavailable")
        self.assertNotIn("reported_status", result)
        self.assertNotIn(str(self.root), result["detail"])

    def test_rejects_replaced_identity_after_temporary_loss(self):
        stop = self.serve()
        self.assertEqual(self.observer.snapshot()["state"], "live")
        self.reply["address"] = "t8"
        self.assertEqual(self.observer.snapshot()["state"], "unavailable")
        self.reply["address"] = "t1b"
        self.assertEqual(self.observer.snapshot()["state"], "live")
        stop()
        self.assertEqual(self.observer.snapshot()["state"], "unavailable")
        self.serve()
        self.assertEqual(self.observer.snapshot()["state"], "live")
        self.reply["created_ms"] += 1
        self.assertIn("reused", self.observer.snapshot()["detail"])

    def test_checks_peer_uid_before_sending_a_request(self):
        self.serve()
        with patch("interleave.herdr._peer_uid", return_value=os.geteuid() + 1):
            self.assertIn("another account", self.observer.snapshot()["detail"])
        self.assertFalse(self.requests)

    def test_rejects_missing_symlink_and_regular_file_endpoints(self):
        self.assertEqual(self.observer.snapshot()["state"], "unavailable")
        self.endpoint.touch()
        self.assertIn("socket owned by this account", self.observer.snapshot()["detail"])
        self.endpoint.unlink()
        target = self.root / "other"
        target.touch()
        self.endpoint.symlink_to(target)
        self.assertEqual(self.observer.snapshot()["state"], "unavailable")

    def test_rejects_noncanonical_selection_and_oversized_reply(self):
        for terminal in ("t0", "remote/t5", "a-name", "t1l", "t1B", "t12345678"):
            with self.assertRaises(ValueError, msg=terminal):
                HerdrObserver(self.endpoint, terminal, self.project, self.identity)
        with self.assertRaises(ValueError):
            HerdrObserver(Path("relative.sock"), "t7", self.project, self.identity)
        self.serve()
        self.reply["title"] = "x" * (64 * 1024)
        self.assertEqual(self.observer.snapshot()["state"], "unavailable")

    def test_timeout_fails_closed(self):
        self.serve(response_gate=threading.Event())
        with patch("interleave.herdr._TIME_LIMIT", 0.05):
            self.assertEqual(self.observer.snapshot()["state"], "unavailable")
        self.assertEqual(len(self.requests), 1)

    def test_noise_free_workbench_api_and_scope(self):
        self.serve()
        with Workbench(self.project, self.root / "db", herdr=(self.endpoint, "t1b")) as workbench:
            with LocalServer(0, workbench) as server:
                worker = threading.Thread(target=server.serve_forever, daemon=True)
                worker.start()
                try:
                    with self.assertRaises(urllib.error.HTTPError) as denied:
                        urllib.request.urlopen(server.origin + "/api/state", timeout=2)
                    self.assertEqual(denied.exception.code, 401)
                    self.assertFalse(self.requests)
                    request = urllib.request.Request(
                        server.origin + "/api/state", headers={"Authorization": f"Bearer {server.token}"},
                    )
                    with urllib.request.urlopen(request, timeout=2) as response:
                        state = json.load(response)
                    self.assertEqual(state["observed_terminal"]["terminal"], "t1b")
                    self.assertNotIn("private", json.dumps(state))
                    self.assertFalse(state["runs"])
                    self.assertFalse(state["requests"])
                    self.assertNotIn("herdr", [engine["id"] for engine in state["engines"]])
                finally:
                    server.shutdown()
                    worker.join(2)


if __name__ == "__main__":
    unittest.main()
