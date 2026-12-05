"""Local workbench commands, run dispatch, and request correlation."""

import base64
import hashlib
import hmac
import json
import stat
import secrets
import threading
import time
from pathlib import Path
from uuid import uuid4

from . import artifacts, engines
from .fixtures import FIXTURE_ENGINES, run_fixture
from .herdr import HerdrObserver, HerdrSessions, default_endpoint
from .herdr_agent_tasks import HERDR_ENGINES, HerdrAgentTasks, HerdrTaskError
from .pdf_preview import MAX_PDF_PAGE, pdf_preview_fields
from .store import Database

ACTIVE_RUNS = ("starting", "running", "awaiting_input")
MAX_TEXT = 48_000
ACTIVE_RUN_QUERY = "status IN ('starting', 'running', 'awaiting_input')"


class CommandError(Exception):
    """A display-safe rejection of a workbench command."""

    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


def identifier():
    return uuid4().hex


def encoded(value):
    return json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":"))


def digest(value):
    return hashlib.sha256(encoded(value).encode("ascii")).hexdigest()


def required_text(body, key, *, limit=MAX_TEXT, blank=False):
    value = body.get(key)
    if not isinstance(value, str) or len(value) > limit or (not blank and not value.strip()):
        raise CommandError(f"Enter a valid {key.replace('_', ' ')}.")
    if any(0xD800 <= ord(character) <= 0xDFFF for character in value):
        raise CommandError(f"Enter valid Unicode in {key.replace('_', ' ')}.")
    return value


def selection(body, key, *, limit=30):
    values = body.get(key, [])
    if not isinstance(values, list) or len(values) > limit:
        raise CommandError(f"Select up to {limit} {key}.")
    if any(not isinstance(value, str) or not value or len(value) > 1024 for value in values):
        raise CommandError(f"Select valid {key}.")
    return list(dict.fromkeys(values))


class Workbench:
    def __init__(self, project: Path, database: Path, *, offline=False, clock=time.time, herdr=None, herdr_socket=None):
        self.project_input = project.absolute()
        self.project = project.resolve(strict=True)
        if not self.project.is_dir():
            raise RuntimeError("Choose a project directory.")
        project_stat = self.project.stat()
        self.project_identity = (project_stat.st_dev, project_stat.st_ino)
        self.herdr = HerdrObserver(*herdr, self.project, self.project_identity) if herdr and not offline else None
        self.herdr_sessions = (
            HerdrSessions(herdr_socket, self.project, self.project_identity) if herdr_socket and not offline else None
        )
        self.clock = clock
        self.offline = offline
        self.condition = threading.Condition(threading.RLock())
        self.handles = {}
        self.withdrawals = {}
        self.closed = False
        self.preview_key = secrets.token_bytes(32)
        database = database.resolve()
        if database.is_relative_to(self.project):
            raise RuntimeError("Choose a state database outside the project directory.")
        self.store = Database(database, self.project)
        self.db = self.store.connection
        self.herdr_agent_tasks = HerdrAgentTasks(self, database)
        try:
            with self.db:
                self.db.execute("INSERT OR IGNORE INTO metadata VALUES ('cursor', '0')")
                self.db.execute("INSERT OR IGNORE INTO metadata VALUES ('project_id', ?)", (identifier(),))
                self.project_id = self.db.execute(
                    "SELECT value FROM metadata WHERE key = 'project_id'"
                ).fetchone()["value"]
                self._recover()
        except BaseException:
            self.store.close()
            raise
        self.handlers = {
            "start": self._start,
            "stop": self._stop,
            "answer": self._answer,
            "decide": self._decide,
            "draft": self._draft,
            "enqueue": self._enqueue,
            "queue_edit": self._queue_edit,
            "queue_move": self._queue_move,
            "queue_remove": self._queue_remove,
            "dispatch": self._dispatch,
            "handoff_preview": self._handoff_preview,
            "handoff_commit": self._handoff_commit,
            "artifact_read": self._artifact_read,
            "artifact_save": self._artifact_save,
            "export": self._export,
            "import": self._import,
            "delete": self._delete,
            "reconcile": self._reconcile,
            "operation_status": self._operation_status,
            "herdr_connect": self._herdr_connect,
            "herdr_disconnect": self._herdr_disconnect,
            "herdr_attachment": self._herdr_attachment,
            "herdr_agent_attachment": self._herdr_agent_attachment,
            "herdr_agent_output": self._herdr_agent_output,
        }

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def close(self):
        with self.condition:
            if self.closed:
                return
            self.closed = True
            handles = tuple(self.handles.values())
            for cancel, _thread in handles:
                cancel.set()
            self.condition.notify_all()
        for _, thread in handles:
            thread.join(timeout=2)
        with self.condition:
            self.store.close()

    def _tick(self):
        self.db.execute("UPDATE metadata SET value = CAST(value AS INTEGER) + 1 WHERE key = 'cursor'")

    def _rows(self, query, arguments=()):
        return [dict(row) for row in self.db.execute(query, arguments)]

    def _lookup(self, table, item_id, message):
        row = self.db.execute(f"SELECT * FROM {table} WHERE id = ?", (item_id,)).fetchone()
        if row is None:
            raise CommandError(message, 404)
        return row

    def _conversation(self, body):
        return self._lookup("conversations", required_text(body, "conversation_id", limit=80),
                            "This conversation no longer exists.")

    def _run(self, body):
        return self._lookup("runs", required_text(body, "run_id", limit=80), "This run no longer exists.")

    def _queue_entry(self, body):
        return self._lookup("queue", required_text(body, "id", limit=80), "This follow-up no longer exists.")

    def _event(self, run_id, kind, text):
        self.db.execute(
            "INSERT INTO events(run_id, kind, text, created) VALUES (?, ?, ?, ?)",
            (run_id, kind, text, self.clock()),
        )
        self._tick()

    def _receipt(self, run_id, status, text, kind="dispatch", request_id=None):
        self.db.execute(
            "INSERT INTO receipts VALUES (?, ?, ?, ?, ?, ?, ?)",
            (identifier(), run_id, status, text, kind, request_id, self.clock()),
        )

    def _recover(self):
        self.herdr_agent_tasks.recover()
        for row in self.db.execute(
            f"SELECT id FROM runs WHERE {ACTIVE_RUN_QUERY} AND id NOT IN (SELECT run_id FROM herdr_agent_tasks)"
        ).fetchall():
            run_id = row["id"]
            self.db.execute(
                "UPDATE runs SET status = 'interrupted', updated = ? WHERE id = ?", (self.clock(), run_id),
            )
            self.db.execute(
                "UPDATE queue SET status = 'uncertain' WHERE run_id = ? AND status IN ('dispatching', 'sent')",
                (run_id,),
            )
            self._settle_requests(run_id)
            self._receipt(run_id, "uncertain", "The host stopped before an outcome was recorded.")
            self._event(run_id, "status", "The previous host stopped. Review this run before dispatching again.")

    def _available_engines(self):
        choices = list(FIXTURE_ENGINES)
        if not self.offline:
            choices.extend(engines.capabilities())
            choices.extend(self.herdr_agent_tasks.capabilities())
        return choices

    def state(self):
        observed = self.herdr.snapshot() if self.herdr else None
        connection = self.herdr_sessions
        sessions = connection.snapshot() if connection else None
        with self.condition:
            if connection is not self.herdr_sessions:
                connection = self.herdr_sessions
                sessions = connection.snapshot() if connection else None
            if sessions is None:
                sessions = {"state": "disconnected", "sessions": []}
                if self.offline:
                    sessions["enabled"] = False
            imported = self._rows("SELECT path, body, conversation_id FROM imported_artifacts ORDER BY path")
            imported = [dict(path=item["path"], kind=json.loads(item["body"])["kind"], imported=True,
                             conversation_id=item["conversation_id"]) for item in imported]
            requests = self._rows(
                """SELECT id, run_id, conversation_id, kind, text, target, scope, digest, status,
                   expires, created, approvable, options, allow_other FROM requests ORDER BY created, rowid""",
            )
            for request in requests:
                request["options"] = json.loads(request["options"])
                request["allow_other"] = bool(request["allow_other"])
            try:
                project_artifacts = artifacts.list_artifacts(self.project, identity=self.project_identity)
                project_available = True
            except artifacts.ProjectChangedError:
                project_artifacts = []
                project_available = False
                if observed:
                    observed = {"terminal": observed["terminal"], "state": "unavailable"}
                if connection:
                    sessions = {"state": "unavailable", "connection_id": connection.connection_id,
                                "sessions": [], "detail": "Reopen the workbench to verify the selected project."}
            agent_tasks = self.herdr_agent_tasks.snapshot(project_available)
            return {
                "cursor": int(self.db.execute("SELECT value FROM metadata WHERE key = 'cursor'").fetchone()[0]),
                "project": {
                    "id": self.project_id, "name": self.project.name, "host": "This device",
                    "available": project_available,
                },
                "observed_terminal": observed,
                "herdr_sessions": sessions,
                "herdr_agent_tasks": agent_tasks,
                "engines": self._available_engines(),
                "conversations": self._rows("SELECT * FROM conversations ORDER BY created, rowid"),
                "runs": self._rows("SELECT * FROM runs ORDER BY created, rowid"),
                "events": self._rows("SELECT * FROM events ORDER BY id"),
                "requests": requests,
                "queue": self._rows("SELECT * FROM queue ORDER BY conversation_id, position, id"),
                "artifacts": project_artifacts + imported,
                "receipts": self._rows("SELECT * FROM receipts ORDER BY created, rowid"),
            }

    def command(self, body):
        if not isinstance(body, dict):
            raise CommandError("Send a command object.")
        action = required_text(body, "action", limit=40)
        handler = self.handlers.get(action)
        changes_herdr_terminal = action in ("herdr_start", "herdr_stop")
        if handler is None and not changes_herdr_terminal and action != "herdr_agent_reply":
            raise CommandError("This command is unavailable.", 404)
        if action == "artifact_read":
            result, _, _ = handler(body)
            return result
        if action in ("handoff_preview", "export", "operation_status", "herdr_attachment",
                      "herdr_agent_attachment", "herdr_agent_output"):
            with self.condition:
                result, _, _ = handler(body)
                return result
        op_id = required_text(body, "op_id", limit=128)
        signature = digest(body)
        with self.condition:
            prior = self.db.execute("SELECT * FROM operations WHERE id = ?", (op_id,)).fetchone()
            if prior is not None:
                if prior["digest"] != signature:
                    raise CommandError("This operation was already used for another command.", 409)
                return json.loads(prior["result"])
            if changes_herdr_terminal:
                return self._herdr_change(body, op_id, signature)
            if action == "herdr_agent_reply" or action == "stop" and self._run(body)["engine"] in HERDR_ENGINES:
                run = self._run(body)
                message = required_text(body, "text") if action == "herdr_agent_reply" else None
                try:
                    return self.herdr_agent_tasks.change(run["id"], run["conversation_id"], message, op_id, signature)
                except HerdrTaskError as exc:
                    raise CommandError(str(exc), 409) from exc
            with self.db:
                result, conversation_id, effect = handler(body)
                self.db.execute(
                    "INSERT INTO operations VALUES (?, ?, ?, ?)",
                    (op_id, signature, conversation_id, encoded(result)),
                )
                self._tick()
            if effect is not None:
                effect()
            self.condition.notify_all()
        return result

    def _herdr_connect(self, body):
        if self.offline:
            raise CommandError("Open a project to connect Herdr.", 409)
        path = required_text(body, "socket", limit=4096, blank=True) if "socket" in body else ""
        try:
            endpoint = Path(path) if path else default_endpoint()
            self.herdr_sessions = HerdrSessions(endpoint, self.project, self.project_identity)
        except ValueError as exc:
            raise CommandError(str(exc), 409) from exc
        except OSError as exc:
            raise CommandError("Could not connect to Herdr. Run hc server start or check the socket path.", 409) from exc
        return {"state": "connected", "connection_id": self.herdr_sessions.connection_id}, None, None

    def _herdr_connection(self, body):
        identifier = required_text(body, "connection_id", limit=64)
        if self.herdr_sessions is None or self.herdr_sessions.connection_id != identifier:
            raise CommandError("The Herdr connection changed. Refresh the session list.", 409)
        return self.herdr_sessions

    def _herdr_disconnect(self, body):
        self._herdr_connection(body)
        self.herdr_sessions = None
        return {"state": "disconnected"}, None, None

    def _herdr_attachment(self, body):
        connection = self._herdr_connection(body)
        terminal = required_text(body, "terminal", limit=8)
        created = required_text(body, "created_ms", limit=20)
        try:
            attachment = connection.attachment(terminal, created)
        except ValueError as exc:
            raise CommandError(str(exc), 409) from exc
        except OSError as exc:
            raise CommandError("The Herdr socket is unavailable. Check that Herdr Core is running.", 409) from exc
        return attachment, None, None

    def _herdr_change(self, body, op_id, signature):
        connection = self._herdr_connection(body)
        terminal, created = None, None
        if body["action"] == "herdr_stop":
            terminal = required_text(body, "terminal", limit=8)
            created = required_text(body, "created_ms", limit=20)
        # Commit a marker before sending anything that can change a Herdr terminal.
        # A dropped reply or a host restart must never replay a start or stop.
        def reserve():
            result = {"status": "uncertain", "detail": "Herdr did not confirm the change. Check the session list."}
            with self.db:
                self.db.execute("INSERT INTO operations VALUES (?, ?, NULL, ?)", (op_id, signature, encoded(result)))
                self._tick()
            return result

        try:
            result = connection.change(terminal, created, reserve)
        except ValueError as exc:
            raise CommandError(str(exc), 409) from exc
        except OSError as exc:
            raise CommandError("The Herdr socket is unavailable. Check that Herdr Core is running.", 409) from exc
        with self.db:
            self.db.execute("UPDATE operations SET result = ? WHERE id = ?", (encoded(result), op_id))
        self.condition.notify_all()
        return result

    def _herdr_agent_read(self, body, method):
        try:
            result = self.herdr_agent_tasks.read(required_text(body, "run_id", limit=80), method)
        except HerdrTaskError as exc:
            raise CommandError(str(exc), 409) from exc
        return result, None, None

    def _herdr_agent_attachment(self, body):
        return self._herdr_agent_read(body, "attachment_agent")

    def _herdr_agent_output(self, body):
        return self._herdr_agent_read(body, "read_agent")

    def _operation_status(self, body):
        op_id = required_text(body, "id", limit=128)
        row = self.db.execute("SELECT result FROM operations WHERE id = ?", (op_id,)).fetchone()
        if row is None:
            return {"status": "unknown"}, None, None
        return {"status": "committed", "result": json.loads(row["result"])}, None, None

    def _route_option(self, body):
        engine = required_text(body, "engine", limit=80)
        for entry in self._available_engines():
            if entry["id"] == engine:
                if entry["available"]:
                    return entry
                raise CommandError(entry.get("detail") or "Set up this engine before starting.", 409)
        raise CommandError("This engine is unavailable.", 409)

    def _reviewed_route(self, body):
        route = self._route_option(body)
        expected = body.get("expected_account"), body.get("expected_model", "")
        if expected != (route.get("account") or "", route.get("model") or ""):
            raise CommandError("The account or model changed. Review your selection before sending.", 409)
        return route

    def _new_conversation(self, title, engine, *, imported=False):
        conversation_id = identifier()
        self.db.execute(
            "INSERT INTO conversations(id, title, engine, created, imported) VALUES (?, ?, ?, ?, ?)",
            (conversation_id, title, engine, self.clock(), int(imported)),
        )
        return conversation_id

    def _ensure_boundary(self, conversation_id, *, queue=False):
        latest = self.db.execute(
            "SELECT * FROM runs WHERE conversation_id = ? ORDER BY created DESC, rowid DESC LIMIT 1",
            (conversation_id,),
        ).fetchone()
        if latest is None:
            return
        if latest["status"] in ACTIVE_RUNS:
            raise CommandError("This conversation still has an active run.", 409)
        if latest["status"] == "interrupted":
            raise CommandError("Review the interrupted run before starting another one.", 409)
        if queue and latest["status"] in ("failed", "cancelled"):
            raise CommandError("Review the previous outcome before sending this follow-up.", 409)

    def _start(self, body):
        engine = self._reviewed_route(body)["id"]
        prompt = required_text(body, "text")
        if body.get("conversation_id"):
            conversation = self._conversation(body)
            if conversation["imported"]:
                raise CommandError("Imported conversations are read-only.", 409)
            if conversation["engine"] != engine:
                raise CommandError("Review what to send before starting with a different engine.", 409)
            conversation_id = conversation["id"]
            self._ensure_boundary(conversation_id)
            self._consume_draft(body, conversation, prompt)
        else:
            conversation_id = self._new_conversation(prompt.lstrip().splitlines()[0][:100], engine)
        return self._schedule(conversation_id, engine, prompt)

    def _schedule(self, conversation_id, engine, prompt, queue_id=None):
        self._verify_project()
        run_id = identifier()
        now = self.clock()
        self.db.execute(
            "INSERT INTO runs VALUES (?, ?, ?, 'starting', ?, ?)", (run_id, conversation_id, engine, now, now),
        )
        if queue_id is not None:
            self.db.execute("UPDATE queue SET status = 'dispatching', run_id = ? WHERE id = ?", (run_id, queue_id))
        self._receipt(run_id, "queued", "Task saved for dispatch.")
        self._event(run_id, "user", prompt)
        if engine in HERDR_ENGINES:
            self.herdr_agent_tasks.schedule(run_id)
            effect = lambda: self.herdr_agent_tasks.launch(run_id, engine, prompt)
        else:
            effect = lambda: self._launch(run_id, engine, prompt)
        return {"run_id": run_id, "conversation_id": conversation_id}, conversation_id, effect

    def _launch(self, run_id, engine, prompt):
        cancel = threading.Event()
        thread = threading.Thread(target=self._worker, args=(run_id, engine, prompt, cancel), daemon=True)
        self.handles[run_id] = (cancel, thread)
        self.withdrawals[run_id] = set()
        try:
            thread.start()
        except RuntimeError:
            self.handles.pop(run_id, None)
            self.withdrawals.pop(run_id, None)
            self._finish(run_id, "failed", "The host could not launch a run worker.")

    def _acknowledge(self, run_id):
        self.db.execute(
            "UPDATE runs SET status = 'running', updated = ? WHERE id = ? AND status = 'starting'",
            (self.clock(), run_id),
        )
        self.db.execute("UPDATE queue SET status = 'sent' WHERE run_id = ?", (run_id,))
        self._receipt(run_id, "accepted", "The engine accepted this run.")

    def _worker(self, run_id, engine, prompt, cancel):
        acknowledged = False

        def emit(kind, payload):
            nonlocal acknowledged
            with self.condition:
                if self.closed or cancel.is_set():
                    return None
                run = self.db.execute("SELECT status FROM runs WHERE id = ?", (run_id,)).fetchone()
                if run is None or run["status"] not in ACTIVE_RUNS or run_id not in self.handles:
                    return None
                if kind in ("withdraw", "decision_sent"):
                    if kind == "withdraw":
                        self._withdraw(run_id, payload)
                    else:
                        self._decision_sent(run_id, payload)
                    return None
                if not acknowledged:
                    with self.db:
                        self._acknowledge(run_id)
                        self._tick()
                    acknowledged = True
                if kind in ("question", "approval"):
                    return self._await_request(run_id, kind, payload, cancel)
                if kind in ("message", "artifact"):
                    message = payload.get("text")
                    if isinstance(message, str):
                        safe_message = self._safe_text(message, len(message))
                        with self.db:
                            for cursor in range(0, len(safe_message), MAX_TEXT):
                                self._event(run_id, kind, safe_message[cursor:cursor + MAX_TEXT])
                return None

        runner = run_fixture if any(item["id"] == engine for item in FIXTURE_ENGINES) else engines.run_engine
        try:
            self._verify_project()
            runner(engine, self.project, prompt, emit, cancel)
            self._finish(run_id, "cancelled" if cancel.is_set() else "succeeded",
                         "Run cancelled." if cancel.is_set() else "The engine finished the run.")
        except RuntimeError as exc:
            self._finish(run_id, "cancelled" if cancel.is_set() else "failed",
                         "Run cancelled." if cancel.is_set() else self._safe_text(str(exc), 1000))
        except Exception:
            self._finish(run_id, "failed", "The engine did not complete the run.")
        finally:
            with self.condition:
                self.handles.pop(run_id, None)
                self.withdrawals.pop(run_id, None)
                self.condition.notify_all()

    @staticmethod
    def _safe_text(text, limit):
        return text[:limit].encode("utf-8", "replace").decode("utf-8")

    def _finish(self, run_id, status, message):
        with self.condition:
            if self.closed:
                return
            run = self.db.execute("SELECT status FROM runs WHERE id = ?", (run_id,)).fetchone()
            if run is None or run["status"] not in ACTIVE_RUNS:
                return
            with self.db:
                self.db.execute("UPDATE runs SET status = ?, updated = ? WHERE id = ?",
                                (status, self.clock(), run_id))
                self.db.execute(
                    "UPDATE queue SET status = 'uncertain' WHERE run_id = ? AND status = 'dispatching'",
                    (run_id,),
                )
                self._settle_requests(run_id)
                self._receipt(run_id, status, message)
                self._event(run_id, "status", message)
            self.condition.notify_all()

    def _settle_requests(self, run_id):
        rows = self._rows(
            """SELECT id FROM requests WHERE run_id = ? AND status IN ('claimed', 'submitted')""",
            (run_id,),
        )
        for row in rows:
            self._decision_uncertain(run_id, row["id"])
        self.db.execute(
            "UPDATE requests SET status = 'withdrawn' WHERE run_id = ? AND status = 'pending'",
            (run_id,),
        )

    def _decision_uncertain(self, run_id, request_id):
        self.db.execute("UPDATE requests SET status = 'uncertain' WHERE id = ?", (request_id,))
        self._receipt(run_id, "uncertain", "Interleave could not confirm delivery of your response.",
                      "decision", request_id)

    def _withdraw(self, run_id, payload):
        provider_id = str(payload.get("id", ""))
        withdrawn = self.withdrawals.get(run_id)
        if withdrawn is not None and len(withdrawn) < 1000:
            withdrawn.add(provider_id)
        with self.db:
            row = self.db.execute("SELECT id, status FROM requests WHERE run_id = ? AND provider_id = ?",
                                  (run_id, provider_id)).fetchone()
            if row is not None and row["status"] in ("pending", "submitted", "claimed"):
                if row["status"] == "pending":
                    self.db.execute("UPDATE requests SET status = 'withdrawn' WHERE id = ?", (row["id"],))
                else:
                    self._decision_uncertain(run_id, row["id"])
                self._request_resolved(run_id)
                self._tick()
        self.condition.notify_all()

    def _decision_sent(self, run_id, payload):
        with self.db:
            row = self.db.execute(
                """SELECT id, kind, response, expires FROM requests WHERE run_id = ? AND provider_id = ?
                   AND status = 'claimed'""",
                (run_id, str(payload.get("id", ""))),
            ).fetchone()
            if row is None:
                return
            if self.clock() >= row["expires"]:
                self._decision_uncertain(run_id, row["id"])
                self._tick()
                return
            status = "answered" if row["kind"] == "question" else (
                "approved" if row["response"] == "approve" else "denied"
            )
            self.db.execute("UPDATE requests SET status = ? WHERE id = ?", (status, row["id"]))
            self._receipt(run_id, "delivered", "The adapter wrote your response to the provider connection.",
                          "decision", row["id"])
            self._event(run_id, "decision", f"Request {status}.")
            self._request_resolved(run_id)

    def _question_choices(self, payload):
        options = []
        raw_options = payload.get("options")
        if isinstance(raw_options, list):
            for raw_option in raw_options[:10]:
                if isinstance(raw_option, str):
                    raw_option = {"label": raw_option}
                if not isinstance(raw_option, dict):
                    continue
                label = raw_option.get("label")
                if not isinstance(label, str) or not label.strip() or len(label) > 300:
                    continue
                description = raw_option.get("description")
                options.append({
                    "label": self._safe_text(label, 300),
                    "description": self._safe_text(description, 2000) if isinstance(description, str) else "",
                })
        return options, not options or payload.get("allow_other") is True

    def _await_request(self, run_id, kind, payload, cancel):
        provider_id = str(payload.get("id", ""))
        if not provider_id or len(provider_id) > 256 or provider_id in self.withdrawals.get(run_id, ()):
            return None
        if self.db.execute(
            "SELECT 1 FROM requests WHERE run_id = ? AND provider_id = ?", (run_id, provider_id),
        ).fetchone():
            return None
        run = self._lookup("runs", run_id, "This run no longer exists.")
        request_id = identifier()
        expires = self.clock() + 300
        deadline = payload.get("expires")
        if isinstance(deadline, (int, float)):
            expires = min(expires, deadline)
        text = self._safe_text(str(payload.get("text", "")), 12_000)
        target = self._safe_text(str(payload.get("target", "")), 2000)
        scope = self._safe_text(str(payload.get("scope", "")), 4000)
        approvable = int(kind == "approval" and payload.get("approvable", run["engine"] == "fixture-approval"))
        choices, allow_other = self._question_choices(payload) if kind == "question" else ([], False)
        signature = digest([run_id, provider_id, kind, text, target, scope, expires, approvable, choices, allow_other])
        with self.db:
            self.db.execute(
                """INSERT INTO requests (
                    id, run_id, conversation_id, provider_id, kind, text, target, scope,
                    digest, status, response, expires, created, approvable, options, allow_other
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', NULL, ?, ?, ?, ?, ?)""",
                (request_id, run_id, run["conversation_id"], provider_id, kind,
                 text, target, scope, signature, expires, self.clock(), approvable, encoded(choices), allow_other),
            )
            self.db.execute("UPDATE runs SET status = 'awaiting_input', updated = ? WHERE id = ?",
                            (self.clock(), run_id))
            self._event(run_id, kind, text)
        while not self.closed and not cancel.is_set():
            row = self._lookup("requests", request_id, "This request no longer exists.")
            if row["status"] not in ("pending", "submitted"):
                return None
            if self.clock() >= expires:
                break
            if row["status"] == "submitted":
                with self.db:
                    self.db.execute("UPDATE requests SET status = 'claimed' WHERE id = ?", (request_id,))
                    self._receipt(run_id, "accepted", "The adapter accepted your response for delivery.",
                                  "decision", request_id)
                    self._event(run_id, "decision", "The adapter accepted your response for delivery.")
                    self._request_resolved(run_id)
                return row["response"]
            self.condition.wait(min(0.2, max(0.0, expires - self.clock())))

        if not self.closed:
            row = self._lookup("requests", request_id, "This request no longer exists.")
            with self.db:
                if row["status"] == "submitted":
                    self._decision_uncertain(run_id, request_id)
                elif row["status"] == "pending":
                    status = "withdrawn" if cancel.is_set() else "expired"
                    self.db.execute("UPDATE requests SET status = ? WHERE id = ?", (status, request_id))
                    self._event(run_id, "status", f"Request {status}.")
                self._request_resolved(run_id)
        return None

    def _request_resolved(self, run_id):
        self.db.execute(
            f"""UPDATE runs SET status = CASE WHEN EXISTS (
                   SELECT 1 FROM requests WHERE run_id = ? AND status IN ('pending', 'submitted')
               ) THEN 'awaiting_input' ELSE 'running' END, updated = ?
               WHERE id = ? AND {ACTIVE_RUN_QUERY}""",
            (run_id, self.clock(), run_id),
        )

    def _stop(self, body):
        run = self._run(body)
        handle = self.handles.get(run["id"])
        if run["status"] not in ACTIVE_RUNS or handle is None:
            raise CommandError("This run has already stopped.", 409)
        self._receipt(run["id"], "queued", "Stop requested.", "cancellation")
        return {"run_id": run["id"]}, run["conversation_id"], handle[0].set

    def _answer(self, body):
        return self._submit(body, "question", required_text(body, "text", limit=8000))

    def _decide(self, body):
        decision = required_text(body, "decision", limit=12)
        if decision not in ("approve", "deny"):
            raise CommandError("Choose approve or deny.")
        return self._submit(body, "approval", decision)

    def _submit(self, body, expected_kind, response):
        row = self._lookup("requests", required_text(body, "id", limit=80), "This request no longer exists.")
        run_id = required_text(body, "run_id", limit=80)
        conversation_id = required_text(body, "conversation_id", limit=80)
        exact = (row["run_id"], row["conversation_id"], row["kind"], row["digest"])
        if exact != (run_id, conversation_id, expected_kind, body.get("digest")):
            raise CommandError("This decision does not match the displayed request.", 409)
        handle = self.handles.get(run_id)
        if row["status"] != "pending" or row["expires"] <= self.clock() or handle is None or handle[0].is_set():
            raise CommandError("This request has changed, expired, or already been resolved.", 409)
        if expected_kind == "approval" and response == "approve" and not row["approvable"]:
            raise CommandError("You can only deny this request.", 409)
        if expected_kind == "question" and not row["allow_other"]:
            options = {option["label"] for option in json.loads(row["options"])}
            if response not in options:
                raise CommandError("Choose one of the options shown for this question.")
        self.db.execute("UPDATE requests SET status = 'submitted', response = ? WHERE id = ?",
                        (response, row["id"]))
        self._receipt(run_id, "queued", "Response saved for delivery.", "decision", row["id"])
        return {"id": row["id"], "status": "submitted"}, conversation_id, None

    def _draft(self, body):
        conversation = self._conversation(body)
        if conversation["imported"]:
            raise CommandError("Imported conversations are read-only.", 409)
        self._check_draft_revision(body, conversation)
        value = required_text(body, "text", blank=True)
        revision = conversation["draft_rev"] + 1
        self.db.execute("UPDATE conversations SET draft = ?, draft_rev = ? WHERE id = ?",
                        (value, revision, conversation["id"]))
        return {"draft_rev": revision}, conversation["id"], None

    @staticmethod
    def _check_draft_revision(body, conversation):
        expected = body.get("expected_rev")
        if type(expected) is not int or expected != conversation["draft_rev"]:
            raise CommandError("The draft changed in another window. Refresh and try again.", 409)

    def _consume_draft(self, body, conversation, text):
        if "expected_rev" in body:
            self._check_draft_revision(body, conversation)
        if "expected_rev" in body or conversation["draft"] == text:
            self.db.execute("UPDATE conversations SET draft = '', draft_rev = draft_rev + 1 WHERE id = ?",
                            (conversation["id"],))

    def _enqueue(self, body):
        conversation = self._conversation(body)
        if conversation["imported"]:
            raise CommandError("Imported conversations are read-only.", 409)
        value = required_text(body, "text")
        highest = self.db.execute(
            "SELECT COALESCE(MAX(position), 0) FROM queue WHERE conversation_id = ?", (conversation["id"],)
        ).fetchone()[0]
        queue_id = identifier()
        self.db.execute("INSERT INTO queue VALUES (?, ?, ?, ?, 'queued', NULL)",
                        (queue_id, conversation["id"], value, highest + 1))
        self._consume_draft(body, conversation, value)
        return {"id": queue_id}, conversation["id"], None

    @staticmethod
    def _ensure_queued(row):
        if row["status"] != "queued":
            raise CommandError("This follow-up has already been sent or needs review.", 409)

    def _queue_edit(self, body):
        row = self._queue_entry(body)
        self._ensure_queued(row)
        value = required_text(body, "text")
        if "expected_text" in body and body["expected_text"] != row["text"]:
            raise CommandError("This follow-up has changed. Refresh and try again.", 409)
        self.db.execute("UPDATE queue SET text = ? WHERE id = ?", (value, row["id"]))
        return {"id": row["id"]}, row["conversation_id"], None

    def _queue_move(self, body):
        row = self._queue_entry(body)
        self._ensure_queued(row)
        direction = body.get("direction")
        if direction not in ("up", "down"):
            raise CommandError("Choose which direction to move the follow-up.")
        order = ("<", "DESC") if direction == "up" else (">", "ASC")
        neighbor = self.db.execute(
            f"""SELECT id, position FROM queue WHERE conversation_id = ? AND status = 'queued'
                AND position {order[0]} ? ORDER BY position {order[1]} LIMIT 1""",
            (row["conversation_id"], row["position"]),
        ).fetchone()
        if neighbor is not None:
            self.db.execute("UPDATE queue SET position = ? WHERE id = ?", (neighbor["position"], row["id"]))
            self.db.execute("UPDATE queue SET position = ? WHERE id = ?", (row["position"], neighbor["id"]))
        return {"id": row["id"]}, row["conversation_id"], None

    def _queue_remove(self, body):
        row = self._queue_entry(body)
        self._ensure_queued(row)
        self.db.execute("DELETE FROM queue WHERE id = ?", (row["id"],))
        return {"id": row["id"]}, row["conversation_id"], None

    def _dispatch(self, body):
        row = self._queue_entry(body)
        self._ensure_queued(row)
        conversation_id = row["conversation_id"]
        self._ensure_boundary(conversation_id, queue=True)
        earlier = self.db.execute(
            """SELECT 1 FROM queue WHERE conversation_id = ? AND position < ?
                AND status IN ('queued', 'dispatching', 'uncertain')""",
            (conversation_id, row["position"]),
        ).fetchone()
        if earlier is not None:
            raise CommandError("Send the first follow-up or move this item to the front.", 409)
        conversation = self._lookup("conversations", conversation_id, "This conversation no longer exists.")
        route = self._route_option({"engine": conversation["engine"]})
        expected = (body.get("expected_text"), body.get("expected_engine"),
                    body.get("expected_account"), body.get("expected_model", ""))
        exact = (row["text"], route["id"], route.get("account") or "", route.get("model") or "")
        if expected != exact:
            raise CommandError("The follow-up or engine settings changed. Review them before sending.", 409)
        return self._schedule(conversation_id, route["id"], row["text"], row["id"])

    def _handoff_data(self, body):
        conversation = self._conversation(body)
        if conversation["imported"]:
            raise CommandError("Imported conversations are read-only.", 409)
        route = self._reviewed_route(body)
        engine = route["id"]
        if engine == conversation["engine"]:
            raise CommandError("Choose a different engine.")
        self._ensure_boundary(conversation["id"])
        text = required_text(body, "text", limit=24_000)
        selected = [self._read(path, allow_imported=False) for path in selection(body, "paths", limit=10)]
        sections = [text]
        for artifact in selected:
            sections.append(f"Artifact: {artifact['path']} (revision {artifact['revision']})")
            excerpt = artifact.get("text")
            if isinstance(excerpt, str):
                sections.append(excerpt[:1800])
        prepared = "\n\n".join(sections)
        if len(prepared) > MAX_TEXT:
            raise CommandError("The message is too large. Choose fewer file excerpts.")
        preview = {
            "engine": engine, "source_engine": conversation["engine"], "text": prepared,
            "account": route.get("account") or "", "model": route.get("model") or "",
            "exclusions": ["Earlier transcript", "Pending permissions", "Provider session and credentials",
                           "Binary artifact contents and text beyond the displayed excerpt"],
        }
        source_runs = self._rows(
            "SELECT id, status, updated FROM runs WHERE conversation_id = ? ORDER BY rowid",
            (conversation["id"],),
        )
        preview["digest"] = self._preview_digest([
            conversation["id"], conversation["draft_rev"], source_runs, preview,
        ])
        return conversation, preview

    def _preview_digest(self, payload):
        return hmac.digest(self.preview_key, encoded(payload).encode("ascii"), "sha256").hex()

    def _handoff_preview(self, body):
        _, preview = self._handoff_data(body)
        return preview, None, None

    def _handoff_commit(self, body):
        conversation, preview = self._handoff_data(body)
        if body.get("digest") != preview["digest"]:
            raise CommandError("The preview changed. Review it again before switching engines.", 409)
        conversation_id = conversation["id"]
        self.db.execute(
            "UPDATE conversations SET engine = ?, draft = '', draft_rev = draft_rev + 1 WHERE id = ?",
            (preview["engine"], conversation_id),
        )
        return self._schedule(conversation_id, preview["engine"], preview["text"])

    def _verify_project(self):
        try:
            item = self.project.lstat()
        except OSError as exc:
            raise CommandError("The working folder is unavailable. Reopen it in Interleave.", 409) from exc
        if not stat.S_ISDIR(item.st_mode) or (item.st_dev, item.st_ino) != self.project_identity:
            raise CommandError("The working folder changed. Reopen it in Interleave.", 409)

    @staticmethod
    def _artifact_error(error, action):
        if isinstance(error, artifacts.ProjectChangedError):
            return CommandError("The working folder changed. Reopen it in Interleave.", 409)
        if isinstance(error, artifacts.ConflictError):
            return CommandError("The file changed. Open its latest revision to compare.", 409)
        if isinstance(error, FileNotFoundError) or isinstance(error.__cause__, FileNotFoundError):
            return CommandError("This artifact is missing. Refresh the list.", 404)
        if str(error) in {
            "This file format is unavailable in the workbench.",
            "The file is too large to preview.",
            "This file is not UTF-8 text.",
            "This file is not plain text.",
            "The file content does not match its advertised format.",
            "Only plain text files can be saved in the workbench.",
            "The new file content is too large.",
        }:
            return CommandError(str(error))
        return CommandError(f"This artifact cannot be {action} in the selected project.")

    def _read(self, path, *, allow_imported=True):
        archived = self.db.execute(
            "SELECT body, conversation_id FROM imported_artifacts WHERE path = ?", (path,)
        ).fetchone()
        if archived is not None:
            if not allow_imported:
                raise CommandError("Imported artifacts belong to read-only history.", 409)
            return json.loads(archived["body"]) | {"conversation_id": archived["conversation_id"]}
        try:
            return artifacts.read_artifact(self.project, path, identity=self.project_identity)
        except (artifacts.ProjectChangedError, ValueError, OSError) as exc:
            raise self._artifact_error(exc, "opened") from exc

    def _artifact_read(self, body):
        path = required_text(body, "path", limit=1024)
        page = body.get("page", 1)
        if type(page) is not int or not 1 <= page <= MAX_PDF_PAGE:
            raise CommandError(f"Choose a PDF page from 1 to {MAX_PDF_PAGE}.")
        with self.condition:
            artifact = self._read(path)
        if artifact["kind"] == "pdf":
            artifact.update(pdf_preview_fields(base64.b64decode(artifact["data"]), page))
        return artifact, None, None

    def _artifact_save(self, body):
        path = required_text(body, "path", limit=1024)
        if self.db.execute("SELECT 1 FROM imported_artifacts WHERE path = ?", (path,)).fetchone():
            raise CommandError("Imported artifacts are read-only.", 409)
        revision = required_text(body, "revision", limit=128)
        value = required_text(body, "text", limit=256_000, blank=True)
        try:
            updated = artifacts.save_artifact(self.project, path, value, revision, identity=self.project_identity)
        except (artifacts.ProjectChangedError, ValueError, OSError) as exc:
            raise self._artifact_error(exc, "saved") from exc
        return {key: updated[key] for key in ("path", "kind", "revision")}, None, None

    def _export(self, body):
        from .archive import build_archive

        if not selection(body, "ids"):
            raise CommandError("Select at least one conversation to export.")
        return build_archive(self, body), None, None

    def _import(self, body):
        from .archive import restore_archive

        restored = restore_archive(self, body.get("archive"))
        return {"ids": restored, "conversation_id": restored[0]}, restored[0], None

    def _delete(self, body):
        conversation = self._conversation(body)
        conversation_id = conversation["id"]
        if self.db.execute(
            f"SELECT 1 FROM runs WHERE conversation_id = ? AND {ACTIVE_RUN_QUERY}", (conversation_id,),
        ).fetchone():
            raise CommandError("Stop the active run before deleting its conversation.", 409)
        if self.herdr_agent_tasks.has_unconfirmed(conversation_id):
            raise CommandError("Check this terminal in Herdr before deleting the conversation.", 409)
        # Keep the operation identity to prevent a lost browser response from
        # making a deleted run dispatchable again. Remove the retained result.
        self.db.execute(
            "UPDATE operations SET conversation_id = NULL, result = ? WHERE conversation_id = ?",
            (encoded({"retired": True}), conversation_id),
        )
        self.db.execute("DELETE FROM conversations WHERE id = ?", (conversation_id,))
        return {"deleted": True}, None, None

    def _reconcile(self, body):
        run = self._run(body)
        run_id = run["id"]
        if self.herdr_agent_tasks.is_unconfirmed(run_id):
            try:
                self.herdr_agent_tasks.review_unavailable(run_id)
            except HerdrTaskError as exc:
                raise CommandError(str(exc), 409) from exc
            self.db.execute("UPDATE queue SET status = 'reconciled' WHERE run_id = ? AND status IN ('dispatching', 'uncertain')",
                            (run_id,))
            return {"run_id": run_id}, run["conversation_id"], None
        changed = self.db.execute(
            "UPDATE queue SET status = 'reconciled' WHERE run_id = ? AND status = 'uncertain'", (run_id,),
        ).rowcount
        if not changed and run["status"] not in ("interrupted", "failed", "cancelled"):
            raise CommandError("This run does not need review.", 409)
        self.db.execute("UPDATE runs SET status = 'reconciled', updated = ? WHERE id = ?",
                        (self.clock(), run_id))
        self._receipt(run_id, "reconciled", "You reviewed the previous outcome.")
        self._event(run_id, "status", "Review recorded. The host did not resend the task.")
        return {"run_id": run_id}, run["conversation_id"], None
