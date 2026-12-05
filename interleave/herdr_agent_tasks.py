"""Bind an Interleave run to the Herdr terminal it explicitly started."""

import errno
import json
import subprocess
from pathlib import Path
from uuid import uuid4

from .engines import provider_executable
from .herdr import HerdrSessions, default_endpoint

HERDR_ENGINES = {
    "herdr-codex": ("codex", "Codex in Herdr"),
    "herdr-claude": ("claude", "Claude Code in Herdr"),
}
_UNAVAILABLE = "Herdr could not verify this terminal. Check that its original Core is running."
_UNCERTAIN = "Herdr did not confirm the change. Check the terminal in Herdr before trying again."


class HerdrTaskError(ValueError):
    """A message the client can display."""


class HerdrAgentTasks:
    def __init__(self, workbench, database):
        self.workbench = workbench
        self.db = workbench.db
        self.owner = str(database)
        self.closed_reads = {}

    def capabilities(self):
        try:
            available = self.workbench.herdr_sessions is not None or (
                default_endpoint().is_socket() or bool(provider_executable("hc"))
            )
        except (OSError, ValueError):
            available = False
        choices = []
        for engine, (tool, name) in HERDR_ENGINES.items():
            installed = bool(provider_executable(tool))
            if not installed:
                detail = f"Install {'Codex' if tool == 'codex' else 'Claude Code'} to start this task in Herdr."
            elif not available:
                detail = "Install Herdr Core or connect to it in Herdr Sessions."
            else:
                detail = "Start this task in a Herdr terminal. Review any permissions in the coding tool."
            choices.append(dict(id=engine, name=name, available=installed and available,
                                detail=detail, account="Herdr", model=""))
        return choices

    def _connection(self, endpoint):
        return HerdrSessions(endpoint, self.workbench.project, self.workbench.project_identity)

    def _for_launch(self):
        if self.workbench.herdr_sessions is not None:
            return self.workbench.herdr_sessions
        endpoint = default_endpoint()
        try:
            return self._connection(endpoint)
        except OSError as exc:
            if exc.errno not in (errno.ENOENT, errno.ECONNREFUSED):
                raise
        executable = provider_executable("hc")
        if executable is None:
            raise HerdrTaskError("Start Herdr Core to run this task.")
        try:
            subprocess.run(
                [executable, "server", "start"],
                cwd=Path.home(), stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=4,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise HerdrTaskError("Herdr Core did not start. Open Herdr and check its connection.") from exc
        return self._connection(endpoint)

    def _for_binding(self, task):
        endpoint, core = task["endpoint"], task["core"]
        if not endpoint or not core or task["owner"] != self.owner:
            raise HerdrTaskError(_UNAVAILABLE)
        connection = self.workbench.herdr_sessions
        if (connection is None or str(connection.endpoint) != endpoint or connection.core_id != core):
            connection = self._connection(Path(endpoint))
        if connection.core_id != core:
            raise HerdrTaskError(_UNAVAILABLE)
        return connection

    def schedule(self, run_id):
        self.db.execute(
            "INSERT INTO herdr_agent_tasks(run_id, binding, owner, phase) VALUES (?, ?, ?, 'scheduled')",
            (run_id, uuid4().hex, self.owner),
        )

    def recover(self):
        for row in self.db.execute("SELECT run_id FROM herdr_agent_tasks WHERE phase = 'scheduled'").fetchall():
            self._set_status(row["run_id"], "interrupted", "Interleave closed before it sent this task to Herdr.",
                             phase="failed", receipt="failed")
            self._queue_after_unsent(row["run_id"])

    def _queue_after_unsent(self, run_id):
        self.db.execute("UPDATE queue SET status = 'queued', run_id = NULL WHERE run_id = ? AND status = 'dispatching'",
                        (run_id,))

    def _set_status(self, run_id, status, detail, *, phase=None, receipt=None):
        self.db.execute("UPDATE runs SET status = ?, updated = ? WHERE id = ? AND status <> ?",
                        (status, self.workbench.clock(), run_id, status))
        self.db.execute("UPDATE herdr_agent_tasks SET phase = COALESCE(?, phase), detail = ? WHERE run_id = ?",
                        (phase, detail, run_id))
        if receipt:
            self.workbench._receipt(run_id, receipt, detail)
            self.workbench._event(run_id, "status", detail)
        else:
            self.workbench._tick()

    def launch(self, run_id, engine, prompt):
        task = self._task(run_id)
        reserved = False

        def reserve():
            nonlocal reserved
            with self.db:
                self.db.execute(
                    "UPDATE herdr_agent_tasks SET endpoint = ?, core = ?, phase = 'sending' WHERE run_id = ?",
                    (str(connection.endpoint), connection.core_id, run_id),
                )
            reserved = True
            return {"status": "uncertain"}

        try:
            self.workbench._verify_project()
            executable = provider_executable(HERDR_ENGINES[engine][0])
            if not executable:
                raise HerdrTaskError("This coding tool is unavailable. Check Coding Tools.")
            connection = self._for_launch()
            view = connection.launch_agent(executable, prompt, task["binding"], reserve)
            if view.get("status") == "uncertain":
                raise HerdrTaskError(_UNCERTAIN)
        except (OSError, ValueError) as exc:
            detail = _UNCERTAIN if reserved else self._error_message(exc)
            with self.db:
                self._set_status(run_id, "interrupted" if reserved else "failed", detail,
                                 phase="sending" if reserved else "failed", receipt="uncertain" if reserved else "failed")
                if reserved:
                    self.db.execute("UPDATE queue SET status = 'uncertain' WHERE run_id = ? AND status = 'dispatching'",
                                    (run_id,))
                else:
                    self._queue_after_unsent(run_id)
        else:
            with self.db:
                self._apply_view(task, view, receipt="accepted")

    @staticmethod
    def _error_message(error):
        return str(error) if isinstance(error, ValueError) else _UNAVAILABLE

    def _apply_view(self, task, view, *, receipt=None):
        terminal = view["terminal"]
        created = view["created_ms"]
        reported = view.get("reported_status", "")
        if view["state"] == "finished":
            code = view.get("exit_code")
            detail = "The Herdr terminal ended." if type(code) is not int else f"The Herdr terminal exited with code {code}."
            status = "failed" if type(code) is int and code != 0 else "ended"
            phase = "finished"
        elif view.get("reported_status") == "blocked":
            reason = view.get("reported_block_reason")
            detail = {
                "question": "The coding tool has a question.",
                "permission": "Review the permission request in the terminal.",
                "auth": "Sign in to the coding tool in the terminal.",
            }.get(reason, "The coding tool needs input. Check the terminal.")
            status, phase = "awaiting_input", "bound"
        else:
            detail = {
                "done": "The coding tool reports it is done. The terminal remains open.",
                "idle": "The terminal is open and the coding tool is idle.",
                "working": "The coding tool reports it is working.",
                "error": "The coding tool reported an error. Check the terminal.",
            }.get(view.get("reported_status"), "The Herdr terminal is open. Open it in Terminal to check progress or reply.")
            status, phase = "running", "bound"
        previous = (task["status"], task["phase"], task["terminal"], task["created_ms"],
                    task["reported_status"], task["detail"])
        if previous != (status, phase, terminal, created, reported, detail):
            self.db.execute("UPDATE queue SET status = 'sent' WHERE run_id = ? AND status IN ('dispatching', 'uncertain')",
                            (task["run_id"],))
            self.db.execute(
                "UPDATE herdr_agent_tasks SET terminal = ?, created_ms = ?, reported_status = ? WHERE run_id = ?",
                (terminal, created, reported, task["run_id"]),
            )
            self._set_status(task["run_id"], status, detail, phase=phase,
                             receipt=receipt or ("accepted" if task["phase"] == "sending" else None))
        return {
            "run_id": task["run_id"], "terminal": terminal, "created_at_ms": created,
            "status": status, "detail": detail, "can_reply": bool(view.get("can_send")) and phase == "bound",
            "can_attach": phase == "bound", "can_stop": phase == "bound", "can_read": True,
            "reported_status": reported,
        }

    def snapshot(self, project_available):
        tasks = self.workbench._rows(
            """SELECT t.*, r.status FROM herdr_agent_tasks t JOIN runs r ON r.id = t.run_id ORDER BY r.created""",
        )
        connections = {}
        output = []
        for task in tasks:
            if project_available and task["phase"] in ("sending", "bound"):
                key = task["owner"], task["endpoint"], task["core"]
                try:
                    if key not in connections:
                        connections[key] = None
                        connections[key] = self._for_binding(task)
                    connection = connections[key]
                    if connection is None:
                        raise HerdrTaskError(_UNAVAILABLE)
                    view = connection.agent_session(task["binding"], task["terminal"] or None,
                                                    task["created_ms"] or None)
                    with self.db:
                        output.append(self._apply_view(task, view))
                    continue
                except (OSError, ValueError):
                    detail = _UNCERTAIN if task["phase"] == "sending" else _UNAVAILABLE
                    if (task["status"], task["detail"]) != ("interrupted", detail):
                        with self.db:
                            self._set_status(task["run_id"], "interrupted", detail)
                    task.update(status="interrupted", detail=detail)
            can_read = False
            if project_available and task["phase"] == "finished" and task["terminal"]:
                can_read = self._closed_screen_available(task, connections)
                if not can_read:
                    task["detail"] += " The terminal screen is unavailable."
            output.append(dict(run_id=task["run_id"], terminal=task["terminal"], created_at_ms=task["created_ms"],
                               status=task["status"], reported_status=task["reported_status"], detail=task["detail"],
                               can_reply=False, can_attach=False, can_stop=False, can_read=can_read))
        return output

    def _closed_screen_available(self, task, connections):
        run_id = task["run_id"]
        now = self.workbench.clock()
        checked, available = self.closed_reads.get(run_id, (float("-inf"), False))
        if now - checked < 15:
            return available
        try:
            key = task["owner"], task["endpoint"], task["core"]
            if key not in connections:
                connections[key] = None
                connections[key] = self._for_binding(task)
            connection = connections[key]
            if connection is None:
                raise HerdrTaskError(_UNAVAILABLE)
            view = connection.agent_session(task["binding"], task["terminal"], task["created_ms"])
            available = view["state"] == "finished"
        except (OSError, ValueError):
            available = False
        self.closed_reads[run_id] = now, available
        return available

    def _task(self, run_id):
        task = self.db.execute(
            """SELECT t.*, r.status FROM herdr_agent_tasks t JOIN runs r ON r.id = t.run_id WHERE t.run_id = ?""",
            (run_id,),
        ).fetchone()
        if task is None:
            raise HerdrTaskError("This task has no Herdr terminal.")
        return task

    def _live_task(self, run_id):
        self.workbench._verify_project()
        task = self._task(run_id)
        if task["phase"] != "bound":
            raise HerdrTaskError("This Herdr terminal is unavailable.")
        return task

    def read(self, run_id, method):
        self.workbench._verify_project()
        task = self._task(run_id)
        if task["phase"] != "bound" and (method != "read_agent" or task["phase"] != "finished"):
            raise HerdrTaskError("This Herdr terminal is unavailable.")
        try:
            connection = self._for_binding(task)
            return getattr(connection, method)(task["binding"], task["terminal"], task["created_ms"])
        except (OSError, ValueError) as exc:
            if task["phase"] == "finished":
                self.closed_reads[run_id] = self.workbench.clock(), False
                raise HerdrTaskError("The finished terminal screen is unavailable in Herdr.") from exc
            raise HerdrTaskError(self._error_message(exc)) from exc

    def change(self, run_id, conversation_id, text, op_id, signature):
        task = self._live_task(run_id)
        uncertain = dict(status="uncertain", detail=_UNCERTAIN)

        def reserve():
            with self.db:
                self.db.execute("INSERT INTO operations VALUES (?, ?, ?, ?)",
                                (op_id, signature, conversation_id, json.dumps(uncertain)))
                self.workbench._tick()
            return uncertain

        try:
            connection = self._for_binding(task)
            args = (task["binding"], task["terminal"], task["created_ms"])
            result = connection.stop_agent(*args, reserve) if text is None else connection.send_agent(*args, text, reserve)
        except (OSError, ValueError) as exc:
            if self.db.execute("SELECT 1 FROM operations WHERE id = ?", (op_id,)).fetchone() is None:
                raise HerdrTaskError(self._error_message(exc)) from exc
            result = uncertain

        with self.db:
            self.db.execute("UPDATE operations SET result = ? WHERE id = ?", (json.dumps(result), op_id))
            if result.get("status") == "uncertain":
                self.workbench._receipt(run_id, "uncertain", _UNCERTAIN)
                self.workbench._event(run_id, "status", _UNCERTAIN)
            elif text is None:
                self._set_status(run_id, "cancelled", "Herdr stopped the terminal.", phase="finished", receipt="accepted")
                self.db.execute("UPDATE herdr_agent_tasks SET reported_status = '' WHERE run_id = ?", (run_id,))
                self.closed_reads[run_id] = self.workbench.clock(), True
            else:
                self.workbench._receipt(run_id, "delivered", "Herdr accepted the message.")
                self.workbench._event(run_id, "user", text)
        self.workbench.condition.notify_all()
        return result

    def is_unconfirmed(self, run_id):
        return self.db.execute(
            "SELECT 1 FROM herdr_agent_tasks WHERE run_id = ? AND phase IN ('scheduled', 'sending', 'bound')",
            (run_id,),
        ).fetchone() is not None

    def review_unavailable(self, run_id):
        task = self._task(run_id)
        if task["status"] != "interrupted":
            raise HerdrTaskError("Wait for this task to end before reviewing it.")
        try:
            connection = self._for_binding(task)
            connection.agent_session(task["binding"], task["terminal"] or None, task["created_ms"] or None)
        except (OSError, ValueError):
            self._set_status(run_id, "reconciled", "You reviewed the lost terminal link. Interleave did not stop the terminal.",
                             phase="retired", receipt="reconciled")
            return
        raise HerdrTaskError("Interleave found the terminal again. Refresh the Board to see its status.")

    def has_unconfirmed(self, conversation_id):
        return self.db.execute(
            """SELECT 1 FROM herdr_agent_tasks t JOIN runs r ON r.id = t.run_id
               WHERE r.conversation_id = ? AND t.phase IN ('scheduled', 'sending', 'bound') LIMIT 1""",
            (conversation_id,),
        ).fetchone() is not None
