"""Offline provider stream tests using independent executable fixtures."""

import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

from interleave.engines import _CodexRequests, capabilities, run_engine

FAKE_CLI = r"""
import json, os, sys, time

def send(value):
    print(json.dumps(value), flush=True)

def receive():
    return json.loads(sys.stdin.readline())

if "app-server" in sys.argv:
    assert "--listen" in sys.argv
    assert os.environ["CODEX_HOME"]
    assert "OPENAI_API_KEY" not in os.environ
    initialize = receive()
    assert initialize["method"] == "initialize"
    assert initialize["params"]["capabilities"]["experimentalApi"]
    send({"id": initialize["id"], "result": {}})
    assert receive()["method"] == "initialized"
    thread = receive()
    assert thread["method"] == "thread/start"
    assert thread["params"]["environments"] == []
    assert thread["params"]["ephemeral"] is True
    assert thread["params"]["sandbox"] == "read-only"
    assert thread["params"]["cwd"] == os.getcwd()
    send({"id": thread["id"], "result": {
        "thread": {"id": "thread"},
        "model": "fake",
        "sandbox": {"type": "readOnly", "networkAccess": False}
    }})
    turn = receive()
    assert turn["method"] == "turn/start"
    assert turn["params"]["input"][0]["text"] == "synthetic prompt"
    assert turn["params"]["environments"] == []
    assert turn["params"]["sandboxPolicy"]["networkAccess"] is False
    send({"id": turn["id"], "result": {"turn": {"id": "turn"}}})
    binding = {"threadId": "thread", "turnId": "turn"}
    send({"method": "item/agentMessage/delta", "params": dict(binding, itemId="msg", delta="Hello")})
    send({"method": "item/tool/requestUserInput", "id": 5, "params": dict(binding, questions=[
        {"id": "visible", "question": "Which sample?", "options": [{"label":"Juniper","description":"Sample station"}]},
        {"id": "confirmation", "question": "Which station again?"},
        {"id": "secret", "question": "Password", "isSecret": True},
    ])})
    assert receive() == {"id": 5, "result": {"answers": {
        "visible": {"answers": ["Juniper"]}, "confirmation": {"answers": ["Juniper"]}
    }}}
    send({"method": "item/commandExecution/requestApproval", "id": 6,
          "params": dict(binding, command="proposed action")})
    assert receive() == {"id": 6, "result": {"decision": "decline"}}
    send({"method": "item/completed", "params": dict(binding, item={
        "type": "agentMessage", "id": "msg", "text": "Hello"
    })})
    send({"method": "turn/completed", "params": {
        "threadId": "thread", "turn": {"id": "turn", "status": "completed"}
    }})
elif "--restricted" in sys.argv:
    assert "--bare" in sys.argv
    assert "--strict-mcp-config" in sys.argv
    assert sys.argv[sys.argv.index("--tools")+1] == ""
    if "--settings" in sys.argv:
        path = sys.argv[sys.argv.index("--settings")+1]
        if path.startswith("/"):
            assert path == os.path.join(os.environ["HOME"], "claude-settings.json")
            assert "ANTHROPIC_API_KEY" not in os.environ
    else:
        assert os.environ["ANTHROPIC_API_KEY"] == "synthetic-not-a-key"
    assert "OPENAI_API_KEY" not in os.environ
    assert sys.stdin.read() == "synthetic prompt"
    send({"type":"stream_event","event":{"type":"message_start"}})
    send({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"H"}}})
    send({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"i"}}})
    send({"type":"assistant","message":{"content":[{"type":"text","text":"Hi"}]}})
    send({"type":"result","subtype":"success","result":"Hi","is_error":False})
else:
    assert "--ignore-user-config" in sys.argv and "--ignore-rules" in sys.argv
    assert "--ephemeral" in sys.argv and "read-only" in sys.argv
    assert "--disable" in sys.argv and "shell_tool" in sys.argv
    assert "OPENAI_API_KEY" not in os.environ
    assert sys.stdin.read() == "synthetic prompt"
    send({"type":"turn.started"})
    send({"type":"item.completed","item":{"type":"agent_message","text":"Hello"}})
    send({"type":"turn.completed"})
"""

WITHDRAW_APP_CLI = r"""
import json, os, sys, time
from pathlib import Path
def receive():
    return json.loads(sys.stdin.readline())
def send(value):
    print(json.dumps(value), flush=True)
init = receive()
send({"id": init["id"], "result": {}})
receive()
thread = receive()
send({"id": thread["id"], "result": {
    "thread": {"id": "thread"}, "model": "fake",
    "sandbox": {"type": "readOnly", "networkAccess": False}
}})
turn = receive()
send({"id": turn["id"], "result": {"turn": {"id": "turn"}}})
send({"method":"item/tool/requestUserInput","id":8,"params":{
    "threadId":"thread","turnId":"turn","questions":[{"id":"question","question":"Which?"}]
}})
deadline = time.monotonic() + 3
visible = Path(os.environ["HOME"]) / "question-visible"
while not visible.exists() and time.monotonic() < deadline:
    time.sleep(0.01)
assert visible.exists()
send({"method":"serverRequest/resolved","params":{"threadId":"thread","requestId":8}})
send({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"turn","status":"completed"}}})
"""

SANDBOX_CLI = r"""
import json, sys
init = json.loads(sys.stdin.readline())
print(json.dumps({"id": init["id"], "result": {}}), flush=True)
sys.stdin.readline()
thread = json.loads(sys.stdin.readline())
print(json.dumps({"id": thread["id"], "result": {
    "thread": {"id": "thread"}, "model": "fake",
    "sandbox": {"type": "dangerFullAccess"}
}}), flush=True)
raise SystemExit("The adapter must reject this sandbox before dispatch")
"""


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.codex_home = self.root / "codex-home"
        self.codex_home.mkdir()
        self.environment = {"PATH": str(self.root), "HOME": str(self.root)}
        self.env_patch = patch.dict(os.environ, self.environment, clear=True)
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)

    def install(self, name, script=FAKE_CLI):
        executable = self.root / name
        executable.write_text(f"#!{sys.executable}\n{script}")
        executable.chmod(0o700)

    def run_provider(self, engine, emit=None):
        events = []

        def capture(kind, payload):
            events.append((kind, payload))
            if emit is not None:
                return emit(kind, payload)
            if kind == "question":
                return "Juniper"
            if kind == "approval":
                return "approve"  # Live adapter cannot grant it.
            return None

        run_engine(engine, self.root, "synthetic prompt", capture, threading.Event())
        return events

    def test_text_only_codex_profile(self):
        self.install("codex")
        events = self.run_provider("codex")
        self.assertEqual([kind for kind, _ in events], ["accepted", "message"])
        self.assertEqual(events[-1][1]["text"], "Hello")

    def test_app_server_correlates_questions_and_refuses_requested_writes(self):
        self.install("codex")
        os.environ["INTERLEAVE_CODEX_HOME"] = str(self.codex_home)
        events = self.run_provider("codex")
        self.assertEqual(
            [kind for kind, _ in events],
            ["accepted", "message", "question", "question", "decision_sent", "decision_sent", "approval"],
        )
        self.assertEqual(events[2][1]["id"], "request-5/0")
        self.assertEqual(events[2][1]["options"], [{"label": "Juniper", "description": "Sample station"}])
        self.assertFalse(events[2][1]["allow_other"])
        self.assertTrue(events[3][1]["allow_other"])
        self.assertEqual([events[4][1]["id"], events[5][1]["id"]], ["request-5/0", "request-5/1"])
        self.assertFalse(events[-1][1]["approvable"])

    def test_failed_transport_leaves_decision_without_a_sent_receipt(self):
        recorded = []

        class BrokenStream:
            def send(self, response):
                recorded.append(("attempt", response))
                raise RuntimeError("connection closed")

        def operator(kind, payload):
            recorded.append((kind, payload))
            if kind == "approval":
                return "deny"
            return None

        requests = _CodexRequests(BrokenStream(), operator, "thread", "turn")
        requests.receive({
            "method": "item/commandExecution/requestApproval",
            "id": 17,
            "params": {"threadId": "thread", "turnId": "turn"},
        })
        requests.answers.put(requests.answers.get(timeout=3))
        with self.assertRaisesRegex(RuntimeError, "connection closed"):
            requests.flush()
        requests.close()
        self.assertEqual([kind for kind, _ in recorded], ["approval", "attempt", "withdraw"])

    def test_provider_withdrawal_unblocks_a_waiting_question(self):
        self.install("codex", WITHDRAW_APP_CLI)
        os.environ["INTERLEAVE_CODEX_HOME"] = str(self.codex_home)
        withdrawn = threading.Event()

        def operator(kind, payload):
            if kind == "question":
                (self.root / "question-visible").touch()
                withdrawn.wait(3)
            if kind == "withdraw" and payload["id"] == "request-8/0":
                withdrawn.set()
            return None

        events = self.run_provider("codex", operator)
        self.assertTrue(withdrawn.is_set())
        self.assertEqual(events[1][0], "question")

    def test_rejects_unverified_app_server_sandbox(self):
        self.install("codex", SANDBOX_CLI)
        os.environ["INTERLEAVE_CODEX_HOME"] = str(self.codex_home)
        with self.assertRaisesRegex(RuntimeError, "did not confirm"):
            self.run_provider("codex")

    def test_claude_requires_key_and_reconciles_delta_with_final_text(self):
        self.install("claude")
        self.assertFalse(capabilities()[1]["available"])
        with self.assertRaisesRegex(RuntimeError, "Anthropic API key"):
            self.run_provider("claude")
        os.environ["ANTHROPIC_API_KEY"] = "synthetic-not-a-key"
        os.environ["OPENAI_API_KEY"] = "excluded"
        self.assertTrue(capabilities()[1]["available"])
        events = self.run_provider("claude")
        self.assertEqual([kind for kind, _ in events], ["accepted", "message", "message"])
        self.assertEqual("".join(payload["text"] for kind, payload in events if kind == "message"), "Hi")

    def test_explicit_claude_settings_require_a_restricted_user_owned_file(self):
        self.install("claude")
        settings = self.root / "claude-settings.json"
        settings.write_text("{}")
        settings.chmod(0o666)
        os.environ["INTERLEAVE_CLAUDE_SETTINGS"] = str(settings)
        self.assertFalse(capabilities()[1]["available"])
        with self.assertRaisesRegex(RuntimeError, "settings file"):
            self.run_provider("claude")
        settings.chmod(0o600)
        self.assertTrue(capabilities()[1]["available"])
        self.assertEqual(capabilities()[1]["account"], "Configured Claude endpoint")
        self.assertEqual(self.run_provider("claude")[-1], ("message", {"text": "i"}))

    def test_provider_diagnostics_are_not_propagated_on_failure(self):
        self.install("codex", "import sys\nprint('sensitive debug output', file=sys.stderr)\nsys.exit(1)\n")
        with self.assertRaisesRegex(RuntimeError, "disconnected") as context:
            self.run_provider("codex")
        self.assertNotIn("sensitive debug output", str(context.exception))

    def test_cancellation_stops_a_waiting_provider(self):
        self.install("codex", "import time\ntime.sleep(10)\n")
        cancel = threading.Event()
        timer = threading.Timer(0.15, cancel.set)
        timer.start()
        self.addCleanup(timer.cancel)
        with self.assertRaisesRegex(RuntimeError, "cancelled"):
            run_engine("codex", self.root, "synthetic prompt", lambda *_: None, cancel)


if __name__ == "__main__":
    unittest.main()
