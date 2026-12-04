"""Test Herdr observation and project session controls over an isolated Unix socket."""

import json
import os
import shlex
import socket
import sqlite3
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

from interleave.__main__ import LocalServer
from interleave.herdr import HerdrObserver, default_endpoint
from interleave.host import CommandError, Workbench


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

    def serve(self, *, response_gate=None, reply_to=None):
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
                        while payload := reader.readline(1024):
                            request = json.loads(payload)
                            self.requests.append(request)
                            if response_gate is not None:
                                response_gate.wait(1)
                            result = reply_to(request) if reply_to else self.reply
                            if result is None:
                                return
                            message = {"jsonrpc": "2.0", "id": request["id"], "result": result}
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

    def test_herdr_default_uses_runtime_custom_config_and_session(self):
        config_home = self.root / "config"
        with patch.dict(os.environ, {
            "XDG_CONFIG_HOME": str(config_home),
            "XDG_RUNTIME_DIR": str(self.root),
            "HC_SESSION": " other ",
        }, clear=True):
            self.assertEqual(default_endpoint(), self.root / "herdr-core" / "other.sock")
            config = config_home / "herdr-core" / "config.toml"
            config.parent.mkdir(parents=True)
            config.write_text(f'socket = "{self.endpoint}"\n')
            self.assertEqual(default_endpoint(), self.endpoint)
            os.environ["HC_SOCKET"] = str(self.root / "override.sock")
            self.assertEqual(default_endpoint(), self.root / "override.sock")

    def test_session_discovery_lists_only_verified_local_project_metadata(self):
        self.endpoint = self.root / "core space.sock"
        outside = self.root / "project-other"
        outside.mkdir()
        link = self.project / "external"
        link.symlink_to(outside, target_is_directory=True)
        terminals = [
            dict(self.reply, name="review-session", labels={"label": "private label"}, created_ms=2**64 - 1),
            dict(self.reply, address="desktop/t1b", name="remote"),
            dict(self.reply, address="t2", foreground={"cwd": str(link)}),
            dict(self.reply, address="t3", foreground=None),
            dict(self.reply, address="t4", cwd=str(outside)),
            dict(self.reply, address="t5", name="private title", state="finished", foreground=None),
        ]
        self.serve(reply_to=lambda request: {"core": {"id": "verified"}} if request["id"] == 1
                   else {"terminals": terminals, "hidden_finished": 0, "machines": []})
        with Workbench(self.project, self.root / "db") as workbench:
            with patch.dict(os.environ, {"HC_SOCKET": str(self.endpoint)}):
                response = workbench.command({"action": "herdr_connect", "op_id": "connect"})
            state = workbench.state()["herdr_sessions"]
            self.assertEqual(state["connection_id"], response["connection_id"])
            self.assertEqual(state["socket"], str(self.endpoint))
            self.assertEqual(state["state"], "connected")
            self.assertEqual(state["sessions"], [
                {
                    "terminal": "t1b", "created_ms": str(2**64 - 1), "state": "live", "name": "review-session",
                    "reported_status": "blocked", "reported_block_reason": "question",
                    "attach_command": f"env HC_SOCKET={shlex.quote(str(self.endpoint))} hc attach t1b",
                },
                {"terminal": "t5", "created_ms": "1234", "state": "finished"},
            ])
            disconnect = {"action": "herdr_disconnect", "connection_id": response["connection_id"], "op_id": "detach"}
            self.assertEqual(workbench.command(disconnect), {"state": "disconnected"})
            self.assertEqual(workbench.state()["herdr_sessions"], {"state": "disconnected", "sessions": []})

    def test_attachment_rechecks_live_project_identity_without_persisting_a_command(self):
        self.endpoint = self.root / "core space.sock"
        core = {"id": "verified"}

        def reply_to(request):
            return {
                "server.status": {"core": core},
                "terminal.get": self.reply,
            }[request["method"]]

        self.serve(reply_to=reply_to)
        with Workbench(self.project, self.root / "db", herdr_socket=self.endpoint) as workbench:
            attach = {"action": "herdr_attachment", "terminal": "t1b", "created_ms": "1234",
                      "connection_id": workbench.herdr_sessions.connection_id}
            result = workbench.command(attach)
            self.assertEqual(result, {
                "socket": str(self.endpoint), "terminal": "t1b",
                "attach_command": f"env HC_SOCKET={shlex.quote(str(self.endpoint))} hc attach t1b",
            })
            self.assertEqual(workbench.db.execute("SELECT COUNT(*) FROM operations").fetchone()[0], 0)
            self.assertEqual([request["method"] for request in self.requests],
                             ["server.status", "server.status", "terminal.get"])
            with self.assertRaisesRegex(CommandError, "connection changed"):
                workbench.command(dict(attach, connection_id="stale"))
            with self.assertRaisesRegex(CommandError, "Select a local"):
                workbench.command(dict(attach, terminal="remote/t"))
            with self.assertRaisesRegex(CommandError, "terminal changed"):
                workbench.command(dict(attach, created_ms="1235"))
            foreground = self.reply["foreground"]
            self.reply["foreground"] = {"cwd": str(self.root)}
            with self.assertRaisesRegex(CommandError, "terminal changed"):
                workbench.command(attach)
            self.reply.update(state="finished", foreground=foreground)
            with self.assertRaisesRegex(CommandError, "terminal changed"):
                workbench.command(attach)
            core["id"] = "replacement"
            with self.assertRaisesRegex(CommandError, "core changed"):
                workbench.command(attach)

    def test_mutations_check_connection_scope_identity_and_dependents(self):
        children = [{"address": "t2", "parent": "t1b", "state": "live", "die_with_parent": True}]
        machines = []
        core = {"id": "verified"}

        def reply_to(request):
            return {
                "server.status": {"core": core},
                "terminal.list": {"terminals": children, "machines": machines},
                "terminal.get": self.reply,
                "terminal.kill": dict(self.reply, state="finished"),
            }[request["method"]]

        self.serve(reply_to=reply_to)
        with Workbench(self.project, self.root / "db", herdr_socket=self.endpoint) as workbench:
            connection_id = workbench.herdr_sessions.connection_id
            stop = {"action": "herdr_stop", "terminal": "t1b", "created_ms": "1234",
                    "connection_id": "old", "op_id": "stop"}
            with self.assertRaisesRegex(CommandError, "connection changed"):
                workbench.command(stop)
            stop["connection_id"] = connection_id
            with self.assertRaisesRegex(CommandError, "dependent"):
                workbench.command(stop)
            children[0]["parent"] = "peer/t1b"
            with self.assertRaisesRegex(CommandError, "dependent"):
                workbench.command(stop)
            children[0]["address"] = "remote/t2"
            with self.assertRaisesRegex(CommandError, "remote machines"):
                workbench.command(stop)
            children.clear()
            machines.append({"name": "other", "state": "unreachable"})
            with self.assertRaisesRegex(CommandError, "remote machines"):
                workbench.command(stop)
            machines.clear()
            stop["created_ms"] = "1235"
            with self.assertRaisesRegex(CommandError, "terminal changed"):
                workbench.command(stop)
            stop["created_ms"] = "1234"
            foreground = self.reply["foreground"]
            self.reply["foreground"] = {"cwd": str(self.root)}
            with self.assertRaisesRegex(CommandError, "terminal changed"):
                workbench.command(stop)
            self.reply["foreground"] = foreground
            core["id"] = "replacement"
            with self.assertRaisesRegex(CommandError, "core changed"):
                workbench.command(stop)
            self.assertEqual(workbench.state()["herdr_sessions"]["state"], "unavailable")
            core["id"] = "verified"
            self.assertNotIn("terminal.kill", [request["method"] for request in self.requests])
            result = workbench.command(stop)
            self.assertEqual(result, {"terminal": "t1b", "created_ms": "1234", "state": "finished"})
            self.assertEqual(workbench.command(stop), result)
            self.assertEqual([request["method"] for request in self.requests].count("terminal.kill"), 1)

    def test_start_reserves_before_send_and_never_replays_after_lost_reply(self):
        database = self.root / "db"
        reserved = []

        def reply_to(request):
            if request["method"] == "server.status":
                return {"core": {"id": "verified"}}
            if request["method"] == "terminal.run":
                with sqlite3.connect(database) as connection:
                    row = connection.execute("SELECT result FROM operations WHERE id = 'start'").fetchone()
                reserved.append(json.loads(row[0])["status"] if row else None)
            # Drop the write reply after Herdr has received it.
            return None

        self.serve(reply_to=reply_to)
        with Workbench(self.project, database, herdr_socket=self.endpoint) as workbench:
            start = {"action": "herdr_start", "op_id": "start", "connection_id": workbench.herdr_sessions.connection_id,
                     "line": "ignored", "argv": ["ignored"], "on": "ignored", "cwd": str(self.root)}
            result = workbench.command(start)
            self.assertEqual(result["status"], "uncertain")
            self.assertEqual(workbench.command(start), result)
        with Workbench(self.project, database) as workbench:
            self.assertEqual(workbench.command(start), result)
            receipt = workbench.command({"action": "operation_status", "id": start["op_id"]})
            self.assertEqual(receipt, {"status": "committed", "result": result})
        start_requests = [request for request in self.requests if request["method"] == "terminal.run"]
        self.assertEqual([request["params"] for request in start_requests], [
            {"cwd": str(self.project), "no_parent": True},
        ])
        self.assertEqual(reserved, ["uncertain"])

    def test_demo_never_contacts_herdr(self):
        self.serve()
        with Workbench(self.project, self.root / "db", offline=True, herdr_socket=self.endpoint) as workbench:
            self.assertFalse(workbench.state()["herdr_sessions"]["enabled"])
            with self.assertRaisesRegex(CommandError, "Open a project"):
                workbench.command({"action": "herdr_connect", "socket": str(self.endpoint), "op_id": "connect"})
        self.assertFalse(self.requests)


if __name__ == "__main__":
    unittest.main()
