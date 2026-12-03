"""Offline tests for the Grok transport and optional Antigravity worker."""

import asyncio
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import uuid4

from interleave import antigravity_worker, engines, grok_worker
from interleave.host import Workbench


def sse(*frames):
    return b"".join(b"data: " + json.dumps(frame).encode() + b"\r\n\r\n" for frame in frames)


class FakeResponse(io.BytesIO):
    status = 200

    def getheader(self, _name, _default=None):
        return "text/event-stream; charset=utf-8"


class GrokTest(unittest.TestCase):
    def stream(self, body, status=200, capture_failure=False):
        response = FakeResponse(body)
        response.status = status
        sent = []
        with patch.object(grok_worker.http.client, "HTTPSConnection") as connect:
            connection = connect.return_value
            connection.getresponse.return_value = response
            failure = None
            try:
                grok_worker.stream_text("fixture text", "fixture-auth", "grok-4.7", lambda *event: sent.append(event))
            except RuntimeError as error:
                if not capture_failure:
                    raise
                failure = str(error)
            connect.assert_called_once_with("api.x.ai", timeout=30)
            connection.request.assert_called_once()
            connection.close.assert_called_once()
        return sent, connection.request.call_args, failure

    def test_sends_one_text_only_post_and_streams_public_deltas(self):
        body = sse(
            {"type": "response.created"},
            {"type": "response.reasoning_summary_text.delta", "delta": "private reasoning"},
            {"type": "response.output_item.added", "item": {"type": "function_call"}},
            {"type": "response.output_text.delta", "delta": "Juniper"},
            {"type": "response.output_text.delta", "delta": " station"},
            {"type": "response.completed", "response": {"status": "completed", "output": ["Juniper station"]}},
        )
        events, request, failure = self.stream(body)
        self.assertEqual(events, [("accepted",), ("message", "Juniper"), ("message", " station")])
        self.assertIsNone(failure)
        self.assertEqual(request.args, ("POST", "/v1/responses"))
        self.assertEqual(request.kwargs["headers"]["Authorization"], "Bearer fixture-auth")
        self.assertEqual(json.loads(request.kwargs["body"]), {
            "model": "grok-4.7", "input": "fixture text", "stream": True,
            "store": False, "tools": [], "tool_choice": "none", "max_output_tokens": 4096,
        })

    def test_retains_partial_text_on_failed_incomplete_or_disconnected_response(self):
        visible = sse({"type": "response.output_text.delta", "delta": "Partial"})
        for trailer in (
            b"",
            sse({"type": "response.failed", "error": "fixture-auth"}),
            sse({"type": "response.incomplete"}),
            sse({"type": "response.completed", "response": {"status": "failed"}}),
            b"data: {\r\n\r\n",
        ):
            with self.subTest(trailer=trailer):
                events, _, failure = self.stream(visible + trailer, capture_failure=True)
                self.assertEqual(events, [("accepted",), ("message", "Partial")])
                self.assertIsNotNone(failure)
                self.assertNotIn("fixture-auth", failure)

    def test_http_errors_are_redacted_and_redirect_is_never_followed(self):
        for status in (307, 401, 403, 429, 503):
            with self.subTest(status=status):
                events, _, failure = self.stream(b"fixture-auth", status, capture_failure=True)
                self.assertEqual(events, [])
                self.assertIsNotNone(failure)
                self.assertNotIn("fixture-auth", failure)

    def test_stream_frame_has_a_size_limit(self):
        events, _, failure = self.stream(b"data: " + b"a" * grok_worker.MAX_LINE, capture_failure=True)
        self.assertEqual(events, [])
        self.assertIn("stream limit", failure)


class AntigravityTest(unittest.TestCase):
    def test_sdk_stream_requires_a_completed_root_assistant_step(self):
        class Response:
            stop_reason = "UNSPECIFIED"
            tokens = ["Juniper", " station"]

            async def __aiter__(self):
                for token in self.tokens:
                    yield token

            @property
            def thoughts(self):
                raise AssertionError("Reasoning is outside the visible stream")

        final = SimpleNamespace(
            is_complete_response=True, depth=0, parent_trajectory_id="", source="MODEL",
            target="USER", status="DONE", content="Juniper station", error="",
        )
        captured = []

        class Agent:
            history = [final]
            idle = True

            def __init__(self, config):
                self.config = config
                self.conversation = SimpleNamespace(history=self.history, is_idle=self.idle)
                captured.append(config)

            async def __aenter__(self):
                return self

            async def chat(self, prompt):
                if prompt != "fixture":
                    raise AssertionError("Unexpected prompt")
                return Response()

            async def __aexit__(self, *_):
                self.config.closed = True

        sdk = ModuleType("google.antigravity")
        sdk.Agent = Agent
        for name in (
            "CapabilitiesConfig", "LocalAgentConfig", "ModelAPIRetryConfig",
            "ModelOutputRetryConfig", "RetryConfig",
        ):
            setattr(sdk, name, SimpleNamespace)
        fake_google = {
            "google": ModuleType("google"),
            "google.antigravity": sdk,
            "google.antigravity.hooks": SimpleNamespace(policy=SimpleNamespace(deny_all=lambda: "deny all")),
            "google.antigravity.types": SimpleNamespace(
                AgentBehavior=SimpleNamespace(MINIMAL="minimal"), BudgetConfig=SimpleNamespace,
                StepStatus=SimpleNamespace(ERROR="ERROR", CANCELED="CANCELED", WAITING_FOR_USER="WAITING", DONE="DONE"),
                StepSource=SimpleNamespace(MODEL="MODEL"), StepTarget=SimpleNamespace(USER="USER"),
                StopReason=SimpleNamespace(UNSPECIFIED="UNSPECIFIED"),
            ),
        }
        with patch.dict(sys.modules, fake_google):
            def stream(sent):
                asyncio.run(antigravity_worker.stream_text("fixture", "fixture-key", lambda *event: sent.append(event)))

            sent = []
            stream(sent)
            self.assertEqual(sent, [("accepted",), ("message", "Juniper"), ("message", " station"), ("done",)])
            config = captured[0]
            self.assertTrue(config.closed)
            self.assertEqual(config.model, "gemini-4-hydrogen")
            self.assertEqual(config.capabilities.enabled_tools, [])
            self.assertFalse(config.capabilities.enable_subagents)
            self.assertEqual(config.policies, ["deny all"])
            self.assertEqual(config.mcp_servers, [])
            self.assertEqual(config.skills_paths, [])
            self.assertEqual(config.retry_config.api_retry.max_retries, 0)
            self.assertEqual(config.retry_config.model_output_retry.max_retries, 0)
            self.assertEqual(config.budget_config.max_model_calls, 1)
            for tokens, steps, reason, expected in (
                ([], [], "UNSPECIFIED", []),
                (["Partial"], [], "UNSPECIFIED", [("accepted",), ("message", "Partial")]),
                ([], [SimpleNamespace(error="fixture-key", status="ERROR")], "UNSPECIFIED", []),
                (["Partial"], [final], "UNSPECIFIED", [("accepted",), ("message", "Partial")]),
                (["Juniper station"], [final], "QUOTA_EXHAUSTED", [("accepted",), ("message", "Juniper station")]),
            ):
                with self.subTest(tokens=tokens, reason=reason):
                    Response.tokens, Agent.history, Response.stop_reason = tokens, steps, reason
                    sent.clear()
                    with self.assertRaises(RuntimeError) as error:
                        stream(sent)
                    self.assertEqual(sent, expected)
                    self.assertNotIn("fixture-key", str(error.exception))
                    self.assertTrue(captured[-1].closed)

            Response.tokens, Agent.history, Response.stop_reason = [], [final], "UNSPECIFIED"
            sent.clear()
            stream(sent)
            self.assertEqual(sent, [("accepted",), ("message", "Juniper station"), ("done",)])

            Agent.idle = False
            Response.tokens = ["Juniper station"]
            sent.clear()
            with self.assertRaises(RuntimeError):
                stream(sent)
            self.assertEqual(sent, [("accepted",), ("message", "Juniper station")])

    def test_antigravity_setup_reports_distinct_safe_hints(self):
        with patch.dict(os.environ, {}, clear=True):
            capability = engines._antigravity_capability()
            self.assertFalse(capability["available"])
            self.assertIn("Set GEMINI_API_KEY", capability["detail"])
            with patch.dict(os.environ, {"GEMINI_API_KEY": "fixture", "INTERLEAVE_ANTIGRAVITY_PYTHON": "relative"}):
                self.assertIn("absolute Python", engines._antigravity_capability()["detail"])
            os.environ["GEMINI_API_KEY"] = "fixture"
            for status, phrase in (
                ("missing", "Install google-antigravity==0.1.24"),
                ("unsupported", "unsupported Antigravity SDK"),
                ("unavailable", "could not check"),
            ):
                with patch.object(engines, "_antigravity_sdk_status", return_value=status):
                    capability = engines._antigravity_capability()
                    self.assertFalse(capability["available"])
                    self.assertIn(phrase, capability["detail"])
                    self.assertIn("restart", capability["detail"])


class HostTextProviderTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name) / "project"
        self.root.mkdir()
        self.environment = {
            "GEMINI_API_KEY": "fixture-google", "XAI_API_KEY": "fixture-xai",
            "HTTPS_PROXY": "http://fixture.invalid", "OPENAI_API_KEY": "unrelated-secret",
        }
        self.patch_env = patch.dict(os.environ, self.environment, clear=True)
        self.patch_env.start()
        self.addCleanup(self.patch_env.stop)

    def test_model_choices_resolve_to_distinct_routes_through_host(self):
        provider = engines._provider
        started = []
        env_patch = patch.object(engines, "_antigravity_sdk_status", return_value="supported")

        def fake_backend(command, cwd, env, cancel):
            started.append((Path(command[-1]).stem, dict(env), cwd))
            script = """
import json, os, sys
assert sys.stdin.read() == 'fixture prompt'
for kind, value in [('accepted', ''), ('message', 'Juniper'), ('done', '')]:
    print(json.dumps({'type': kind, 'text': value}), flush=True)
"""
            return provider([sys.executable, "-I", "-c", script], cwd, env, cancel)

        with env_patch, patch.object(engines, "_provider", fake_backend), Workbench(
            self.root, self.root.parent / "database.sqlite",
        ) as host:
            capabilities = {item["id"]: item for item in host.state()["engines"]}
            self.assertEqual((capabilities["grok"]["account"], capabilities["grok"]["model"]), ("xAI API", "grok-4.7"))
            self.assertEqual(capabilities["antigravity"]["account"], "Google Gemini API")
            self.assertTrue(capabilities["grok"]["available"] and capabilities["antigravity"]["available"])
            for engine in ("grok", "antigravity"):
                route = capabilities[engine]
                host.command({
                    "action": "start", "op_id": uuid4().hex, "engine": engine, "text": "fixture prompt",
                    "expected_account": route["account"], "expected_model": route["model"],
                })
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                state = host.state()
                if all(run["status"] == "succeeded" for run in state["runs"]):
                    break
                time.sleep(0.01)
            self.assertEqual(len(state["runs"]), 2)
            self.assertEqual({run["status"] for run in state["runs"]}, {"succeeded"})
            self.assertEqual([event["text"] for event in state["events"] if event["kind"] == "message"], ["Juniper"] * 2)

        for worker, environment, cwd in started:
            self.assertNotEqual(cwd, self.root)
            self.assertFalse(cwd.exists())
            self.assertEqual(environment.pop("PATH"), os.defpath)
            self.assertEqual(environment.pop("TMPDIR"), str(cwd))
            if worker == "grok_worker":
                self.assertEqual(environment, {"XAI_API_KEY": "fixture-xai", "INTERLEAVE_GROK_MODEL": "grok-4.7"})
            else:
                self.assertEqual(worker, "antigravity_worker")
                self.assertEqual(environment, {"GEMINI_API_KEY": "fixture-google"})

    def test_cancellation_closes_text_worker(self):
        cancel = threading.Event()
        provider = engines._provider
        streams = []

        def mock_worker(_command, cwd, env, token):
            script = "import sys,time;sys.stdin.read();print('{\"type\":\"accepted\"}',flush=True);time.sleep(20)"
            worker = provider([sys.executable, "-I", "-c", script], cwd, env, token)

            from contextlib import contextmanager

            @contextmanager
            def track():
                with worker as stream:
                    streams.append(stream)
                    yield stream

            return track()

        with patch.object(engines, "_provider", mock_worker):
            with self.assertRaisesRegex(RuntimeError, "cancelled"):
                engines.run_engine("grok", self.root, "fixture", lambda *_: cancel.set(), cancel)
        self.assertIsNotNone(streams[0].process.poll())

    def test_worker_deadline_terminates_a_stalled_turn(self):
        provider = engines._provider

        def mock_worker(_command, cwd, env, token):
            script = "import time;time.sleep(20)"
            return provider([sys.executable, "-I", "-c", script], cwd, env, token)

        with patch.object(engines, "MAX_SECONDS", 0.05), patch.object(engines, "_provider", mock_worker):
            with self.assertRaisesRegex(RuntimeError, "time limit"):
                engines.run_engine("grok", self.root, "fixture", lambda *_: None, threading.Event())

    def test_unexpected_worker_eof_and_output_limit_fail(self):
        provider = engines._provider
        cases = (
            ('print(\'{"type":"accepted"}\',flush=True)', "disconnected"),
            ('print(\'{"type":"accepted"}\');print(json.dumps({"type":"message","text":"a"*131073}),flush=True)', "output limit"),
        )
        for statement, error in cases:
            with self.subTest(error=error):
                def mock_worker(_command, cwd, env, token):
                    script = "import json,sys;sys.stdin.read();" + statement
                    return provider([sys.executable, "-I", "-c", script], cwd, env, token)

                with patch.object(engines, "_provider", mock_worker):
                    with self.assertRaisesRegex(RuntimeError, error):
                        engines.run_engine("grok", self.root, "fixture", lambda *_: None, threading.Event())


if __name__ == "__main__":
    unittest.main()
