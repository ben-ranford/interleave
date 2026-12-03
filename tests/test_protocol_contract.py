"""Platform-independent Codex App Server request and transport contracts."""

import threading
import unittest

from interleave.engines import _CodexRequests


class Transport:
    def __init__(self):
        self.frames = []

    def send(self, frame):
        self.frames.append(frame)


class ProtocolContractTests(unittest.TestCase):
    def setUp(self):
        self.transport = Transport()
        self.events = []
        self.requests = _CodexRequests(self.transport, self.operator, "thread-A", "turn-A")
        self.addCleanup(self.requests.close)
        self.answer = "Station A"

    def operator(self, kind, payload):
        self.events.append((kind, payload))
        return self.answer

    def send(self, method, *, request_id=10, thread_id="thread-A", turn_id="turn-A", **params):
        self.requests.receive({
            "id": request_id,
            "method": method,
            "params": {"threadId": thread_id, "turnId": turn_id, **params},
        })

    def settle(self):
        answer = self.requests.answers.get(timeout=3)
        self.requests.answers.put(answer)
        self.requests.flush()

    def test_question_options_and_reply_preserve_exact_request_binding(self):
        self.send(
            "item/tool/requestUserInput",
            questions=[
                {"id": "station", "question": "Select a station", "options": [
                    {"label": "Station A", "description": "Primary"},
                    {"label": "Station B", "description": "Secondary"},
                ]},
                {"id": "private", "question": "Enter a secret", "isSecret": True},
            ],
        )
        self.settle()
        self.assertEqual(self.transport.frames, [{
            "id": 10,
            "result": {"answers": {"station": {"answers": ["Station A"]}}},
        }])
        _, question = self.events[0]
        self.assertEqual(question["options"][0], {"label": "Station A", "description": "Primary"})
        self.assertFalse(question["allow_other"])
        self.assertEqual(self.events[1:], [("decision_sent", {"id": question["id"]})])

    def test_rejects_requests_from_another_turn_before_showing_them(self):
        self.send("item/tool/requestUserInput", turn_id="turn-B", questions=[])
        self.assertEqual(self.events, [])
        self.assertIn("error", self.transport.frames[0])

    def test_withdrawal_discards_late_operator_answer(self):
        rendered = threading.Event()
        withdrawn = threading.Event()

        def operator(kind, payload):
            self.events.append((kind, payload))
            if kind == "question":
                rendered.set()
                withdrawn.wait(timeout=3)
                return "Late"
            if kind == "withdraw":
                withdrawn.set()
            return None

        self.requests.emit = operator
        self.send("item/tool/requestUserInput", questions=[{"id": "late", "question": "Reply?"}])
        self.assertTrue(rendered.wait(timeout=3))
        self.requests.withdraw(10)
        self.settle()
        self.assertEqual(self.transport.frames, [])
        self.assertNotIn("decision_sent", [kind for kind, _ in self.events])

    def test_explicit_denial_is_sent_and_never_grants_write_access(self):
        self.answer = "deny"
        self.send("item/fileChange/requestApproval", reason="Synthetic edit")
        self.settle()
        self.assertFalse(self.events[0][1]["approvable"])
        self.assertEqual(self.transport.frames, [{"id": 10, "result": {"decision": "decline"}}])
        self.assertEqual(self.events[1], ("decision_sent", {"id": "request-10"}))


if __name__ == "__main__":
    unittest.main()
