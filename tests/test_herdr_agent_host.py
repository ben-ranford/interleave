"""Exercise durable Herdr task state with an isolated transport fixture."""

from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

from interleave.host import CommandError, Workbench


class Core:
    def __init__(self, endpoint):
        self.endpoint = endpoint
        self.core_id = "test-core"
        self.launches, self.replies, self.stops = [], [], []
        self.binding = None
        self.view = {}
        self.lose_launch = False
        self.lose_reply = False
        self.lose_stop = False

    def launch_agent(self, executable, prompt, binding, reserve):
        fallback = reserve()
        self.launches.append((executable, prompt, binding))
        self.binding = binding
        self.view = dict(terminal="t3", created_ms=str(len(self.launches)),
                         state="live", reported_status="idle", can_send=True)
        return fallback if self.lose_launch else self.view

    def agent_session(self, binding, terminal, created):
        if binding != self.binding or not self.view:
            raise ValueError("Herdr could not verify this task's terminal.")
        if terminal is not None and (terminal, created) != (self.view["terminal"], self.view["created_ms"]):
            raise ValueError("Herdr could not verify this task's terminal.")
        return self.view.copy()

    def send_agent(self, binding, terminal, created, text, reserve):
        view = self.agent_session(binding, terminal, created)
        if not view["can_send"]:
            raise ValueError("The coding tool is not ready for a follow-up.")
        fallback = reserve()
        self.replies.append(text)
        return fallback if self.lose_reply else {"status": "sent", "turn": str(len(self.replies))}

    def stop_agent(self, binding, terminal, created, reserve):
        self.agent_session(binding, terminal, created)
        fallback = reserve()
        self.stops.append(terminal)
        if self.lose_stop:
            return fallback
        self.view = dict(terminal=terminal, created_ms=created, state="finished", exit_code=143)
        return self.view

    def read_agent(self, binding, terminal, created):
        self.agent_session(binding, terminal, created)
        return {"text": "Fixture output only printed in the terminal"}

    def attachment_agent(self, binding, terminal, created):
        self.agent_session(binding, terminal, created)
        return dict(socket=str(self.endpoint), terminal=terminal, attach_command="hc attach t3")


class HerdrAgentHostTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.folder = root / "project"
        self.folder.mkdir()
        self.db = root / "tasks.sqlite"
        self.core = Core(root / "core.sock")
        self.addCleanup(patch.stopall)
        patch("interleave.herdr_agent_tasks.default_endpoint", return_value=self.core.endpoint).start()
        patch("interleave.herdr_agent_tasks.HerdrSessions", return_value=self.core).start()
        patch("interleave.herdr_agent_tasks.provider_executable", side_effect=lambda tool: "/tools/" + tool).start()
        patch("interleave.host.engines.capabilities", return_value=[]).start()

    def host(self, database=None):
        return Workbench(self.folder, database or self.db)

    @staticmethod
    def request(action, **extra):
        return dict(action=action, op_id=uuid4().hex, **extra)

    def start(self, **extra):
        return self.request("start", engine="herdr-codex", expected_account="Herdr",
                            text="Task — use $(this) literally.", **extra)

    @staticmethod
    def task(host):
        return host.state()["herdr_agent_tasks"][0]

    def test_recover_launch_without_duplicate_and_keep_reads_out_of_history(self):
        self.core.lose_launch = True
        request = self.start()
        with self.host() as host:
            created = host.command(request)
            self.assertEqual(len(self.core.launches), 1)
        with self.host() as host:
            self.assertEqual(host.command(request), created)
            self.assertEqual(len(self.core.launches), 1)
            view = self.task(host)
            self.assertEqual((view["status"], view["reported_status"], view["terminal"]), ("running", "idle", "t3"))
            self.assertTrue(all(view[name] for name in ("can_attach", "can_stop", "can_reply", "can_read")))
            run = created["run_id"]
            self.assertEqual(host.command({"action": "herdr_agent_attachment", "run_id": run})["terminal"], "t3")
            self.assertEqual(host.command({"action": "herdr_agent_output", "run_id": run}),
                             {"text": "Fixture output only printed in the terminal"})
            self.assertNotIn("Fixture output", str(host.state()["events"]))
            self.core.view.update(reported_status="blocked", reported_block_reason="permission", can_send=False)
            self.assertEqual(self.task(host)["status"], "awaiting_input")
            self.assertFalse(self.task(host)["can_reply"])
            with self.assertRaisesRegex(CommandError, "not ready"):
                host.command(self.request("herdr_agent_reply", run_id=run, text="Allow"))
            self.assertFalse(self.core.replies)

    def test_uncertain_reply_and_stop_are_never_replayed(self):
        with self.host() as host:
            created = host.command(self.start())
            run = created["run_id"]
            self.core.lose_reply = True
            message = self.request("herdr_agent_reply", run_id=run, text="Keep going.")
            self.assertEqual(host.command(message)["status"], "uncertain")
            self.assertEqual(host.command(message)["status"], "uncertain")
            self.assertEqual(self.core.replies, ["Keep going."])
            self.assertFalse(any(row["text"] == "Keep going." for row in host.state()["events"]))

            self.core.lose_stop = True
            stop = self.request("stop", run_id=run)
            self.assertEqual(host.command(stop)["status"], "uncertain")
            self.assertEqual(host.command(stop)["status"], "uncertain")
            self.assertEqual(self.core.stops, ["t3"])
            self.assertEqual(self.task(host)["status"], "running")

            self.core.lose_stop = False
            result = host.command(self.request("stop", run_id=run))
            self.assertEqual(result["state"], "finished")
            task = self.task(host)
            self.assertEqual(task["status"], "cancelled")
            self.assertFalse(task["can_stop"])
            self.assertTrue(task["can_read"])
            self.assertIn("Fixture output", host.command({"action": "herdr_agent_output", "run_id": run})["text"])

    def test_same_folder_and_database_copy_cannot_control_another_project_task(self):
        with self.host() as host:
            created = host.command(self.start())
            run_id = created["run_id"]
            with self.host(self.db.with_name("other.sqlite")) as other:
                with self.assertRaises(CommandError):
                    other.command(self.request("herdr_agent_reply", run_id=run_id, text="Wrong task"))
        copy = self.db.with_name("copy.sqlite")
        shutil.copy2(self.db, copy)
        with self.host(copy) as other:
            self.assertFalse(self.task(other)["can_reply"])
            with self.assertRaises(CommandError):
                other.command(self.request("herdr_agent_reply", run_id=run_id, text="Wrong database"))
        with self.host() as host:
            self.assertTrue(self.task(host)["can_reply"])
        self.assertFalse(self.core.replies)

    def test_different_core_cannot_receive_mutations_and_operator_can_review_lost_link(self):
        with self.host() as host:
            created = host.command(self.start())
            run_id = created["run_id"]
            self.core.view = {}
            self.assertEqual(self.task(host)["status"], "interrupted")
            with self.assertRaises(CommandError):
                host.command(self.request("delete", conversation_id=created["conversation_id"]))
            self.core.view = dict(terminal="t3", created_ms="1", state="live", can_send=True)
            with self.assertRaisesRegex(CommandError, "found the terminal again"):
                host.command(self.request("reconcile", run_id=run_id))
            self.core.core_id = "replacement-core"
            self.assertFalse(self.task(host)["can_stop"])
            with self.assertRaises(CommandError):
                host.command(self.request("stop", run_id=run_id))
            self.assertFalse(self.core.stops)
            host.command(self.request("reconcile", run_id=run_id))
            view = self.task(host)
            self.assertEqual(view["status"], "reconciled")
            self.assertIn("did not stop", view["detail"])
            self.assertTrue(host.command(self.request("delete", conversation_id=created["conversation_id"]))["deleted"])

    def test_ended_session_allows_dispatching_queued_follow_up_to_new_terminal(self):
        with self.host() as host:
            first = host.command(self.start())
            conversation = first["conversation_id"]
            queue = host.command(self.request("enqueue", conversation_id=conversation, text="Next task"))
            dispatch = self.request("dispatch", id=queue["id"], expected_text="Next task",
                                    expected_engine="herdr-codex", expected_account="Herdr")
            with self.assertRaises(CommandError):
                host.command(dispatch)
            self.core.view = dict(terminal="t3", created_ms="1", state="finished", exit_code=0)
            self.assertEqual(self.task(host)["status"], "ended")
            host.command(dispatch)
            self.assertEqual([launch[1] for launch in self.core.launches],
                             ["Task — use $(this) literally.", "Next task"])
            self.assertEqual(host.state()["queue"][0]["status"], "sent")

    def test_first_explicit_start_runs_hc_once_if_the_socket_is_missing(self):
        with patch("interleave.herdr_agent_tasks.HerdrSessions", side_effect=[
            FileNotFoundError(2, "missing"), self.core,
        ]) as connect, patch("interleave.herdr_agent_tasks.subprocess.run") as run, self.host() as host:
            self.assertTrue(next(row for row in host.state()["engines"] if row["id"] == "herdr-codex")["available"])
            run.assert_not_called()
            self.assertEqual(connect.call_count, 0)
            host.command(self.start())
            run.assert_called_once()
            self.assertEqual(run.call_args.args, (["/tools/hc", "server", "start"],))
            self.assertEqual(connect.call_count, 2)
