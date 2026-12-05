"""Contract tests for Interleave-owned Herdr terminals."""

import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import patch

from interleave.herdr import HerdrSessions

BINDING = "a" * 32


class HerdrAgentTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.project = Path(scratch.name).resolve()
        metadata = self.project.stat()
        executable = self.project / "codex"
        executable.write_text("#!/bin/sh\n", encoding="utf-8")
        executable.chmod(0o700)
        self.executable = executable
        self.prompt = "--help; $(literal)\nSecond line."
        self.terminal = {
            "address": "t1b", "created_ms": 9001, "state": "live",
            "labels": {"interleave-agent": BINDING},
            "argv": [str(executable), "--", self.prompt],
            "keep": False, "cwd": str(self.project), "pid": 290,
            "foreground": {"pid": 290, "cwd": str(self.project), "name": "codex"},
            "status": {"state": "idle"},
        }
        self.requests = []
        self.core_id = "first-core"
        self.commit_result = {"turn": 2}
        self.listed = [self.terminal]
        self.closed = dict(self.terminal, state="finished", foreground=None, exit_code=1)
        self.screen = "ready"
        self.reservations = 0
        self.enterContext(patch.object(HerdrSessions, "_connect", return_value=nullcontext(object())))
        self.enterContext(patch.object(HerdrSessions, "_request", side_effect=self.request))
        self.sessions = HerdrSessions(self.project / "test.sock", self.project, (metadata.st_dev, metadata.st_ino))
        self.binding_args = (BINDING, "t1b", "9001")

    def request(self, connection, request_id, method, params, **limits):
        self.requests.append((method, params))
        if method == "server.status":
            return {"core": {"id": self.core_id}}
        if method in ("terminal.run", "terminal.get"):
            return self.terminal
        if method == "terminal.send":
            if self.commit_result is None:
                raise TimeoutError("connection closed before confirmation")
            return self.commit_result
        if method == "terminal.list":
            return {"terminals": self.listed, "machines": []}
        if method == "terminal.read":
            return {"text": self.screen}
        if method == "terminal.kill":
            return self.closed
        self.fail(f"Unexpected method {method}")

    def reserve(self):
        self.reservations += 1
        return {"status": "uncertain", "receipt": "same-operation"}

    def test_launch_uses_literal_argv_and_no_parent(self):
        entry = self.sessions.launch_agent(self.executable, self.prompt, BINDING, self.reserve)
        self.assertEqual(self.reservations, 1)
        self.assertEqual(entry, {"terminal": "t1b", "created_ms": "9001", "state": "live",
                                 "reported_status": "idle", "can_send": True})
        params = self.requests[-1][1]
        self.assertEqual(params, {"argv": [str(self.executable), "--", self.prompt], "cwd": str(self.project),
                                  "no_parent": True, "labels": {"interleave-agent": BINDING}})
        with self.assertRaises(ValueError):
            self.sessions.launch_agent(self.project / "bash", "not allowed", BINDING, self.reserve)
        self.assertEqual(self.reservations, 1)

    def test_recovers_only_one_verified_matching_terminal(self):
        self.assertEqual(self.sessions.agent_session(BINDING, None, None)["terminal"], "t1b")
        self.listed.append(self.terminal.copy())
        with self.assertRaises(ValueError):
            self.sessions.agent_session(BINDING, None, None)
        self.listed.pop()
        self.terminal["keep"] = True
        with self.assertRaises(ValueError):
            self.sessions.agent_session(BINDING, None, None)

    def test_write_timeout_keeps_prepared_receipt_and_never_replays(self):
        self.assertEqual(self.sessions.send_agent(*self.binding_args, "Next step?", self.reserve),
                         {"status": "sent", "turn": "2"})
        self.assertEqual(self.requests[-1], ("terminal.send", {"terminal": "t1b", "text": "Next step?", "if": "idle"}))
        self.commit_result = None
        self.assertEqual(self.sessions.send_agent(*self.binding_args, "Check again", self.reserve),
                         {"status": "uncertain", "receipt": "same-operation"})
        self.assertEqual(self.reservations, 2)
        self.assertEqual([name for name, _ in self.requests].count("terminal.send"), 2)

    def test_refuses_a_different_identity_process_or_blocked_session(self):
        for args in (("b" * 32, "t1b", "9001"), (BINDING, "t1b", "9002"), (BINDING, "remote/t1b", "9001")):
            with self.assertRaises(ValueError):
                self.sessions.send_agent(*args, "Check", self.reserve)
        for foreground in (None, {"pid": 291, "cwd": str(self.project), "name": "codex"},
                           {"pid": 290, "cwd": str(self.project), "name": "sh"},
                           {"pid": 290, "cwd": "/", "name": "codex"}):
            with patch.dict(self.terminal, foreground=foreground):
                with self.assertRaises(ValueError):
                    self.sessions.send_agent(*self.binding_args, "Check", self.reserve)
        with patch.dict(self.terminal, status={"state": "blocked", "kind": "permission", "msg": "private"}):
            view = self.sessions.agent_session(*self.binding_args)
            self.assertEqual(view["reported_block_reason"], "permission")
            self.assertNotIn("private", str(view))
            with self.assertRaises(ValueError):
                self.sessions.send_agent(*self.binding_args, "Check", self.reserve)
        with patch.dict(self.terminal, records={"child": {"state": "blocked", "kind": "question"}}):
            view = self.sessions.agent_session(*self.binding_args)
            self.assertEqual(view["reported_status"], "blocked")
            self.assertEqual(view["reported_block_reason"], "question")
            with self.assertRaises(ValueError):
                self.sessions.send_agent(*self.binding_args, "Check", self.reserve)
        for text in ("/permissions", "!print a message", "Press escape\x1b"):
            with self.assertRaises(ValueError):
                self.sessions.send_agent(*self.binding_args, text, self.reserve)
        self.assertEqual(self.reservations, 0)
        self.assertNotIn("terminal.send", [name for name, _ in self.requests])

    def test_screen_is_bounded_plain_text_even_after_the_verified_agent_exits(self):
        self.terminal.update(self.closed)
        self.screen = "\n".join([f"old {n}" for n in range(31)]) + "\n\x1b]0;invisible\x07\x1b[31mresult\x1b[0m\x08"
        view = self.sessions.agent_session(*self.binding_args)
        self.assertFalse(view["can_send"])
        self.assertEqual(view["exit_code"], 1)
        screen = self.sessions.read_agent(*self.binding_args)["text"]
        self.assertEqual(len(screen.splitlines()), 30)
        self.assertTrue(screen.endswith("result"))
        self.assertNotIn("invisible", screen)
        self.assertIn(("terminal.read", {"terminal": "t1b", "lines": 0}), self.requests)
        for method in (self.sessions.attachment_agent, self.sessions.stop_agent):
            with self.assertRaises(ValueError):
                method(*self.binding_args)

    def test_generic_operations_refuse_agent_sessions(self):
        self.assertEqual(self.sessions.snapshot()["sessions"], [])
        with self.assertRaises(ValueError):
            self.sessions.attachment("t1b", "9001")
        with self.assertRaises(ValueError):
            self.sessions.change("t1b", "9001", self.reserve)
        self.assertEqual(self.reservations, 0)
        self.assertNotIn("terminal.kill", [name for name, _ in self.requests])

    def test_agent_attach_and_stop_verify_same_core_and_no_dependents(self):
        info = self.sessions.attachment_agent(*self.binding_args)
        self.assertEqual(info["terminal"], "t1b")
        self.listed.append({"address": "t1c", "parent": "t1b", "state": "live"})
        with self.assertRaises(ValueError):
            self.sessions.stop_agent(*self.binding_args, self.reserve)
        self.listed.pop()
        self.core_id = "different-core"
        with self.assertRaises(ValueError):
            self.sessions.stop_agent(*self.binding_args, self.reserve)
        self.assertEqual(self.reservations, 0)
        self.core_id = "first-core"
        self.assertEqual(self.sessions.stop_agent(*self.binding_args, self.reserve)["state"], "finished")
        self.assertEqual(self.reservations, 1)
