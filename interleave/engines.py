"""Host-only adapters for managed engine turns."""

import hashlib
import json
import os
import queue
import selectors
import shlex
import shutil
import stat
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections import deque
from contextlib import contextmanager
from functools import lru_cache
from pathlib import Path

from . import __version__
from .antigravity_worker import MODEL as ANTIGRAVITY_MODEL
from .antigravity_worker import SDK_VERSION
from .grok_worker import model_name

MAX_FRAME = 2 * 1024 * 1024
MAX_OUTPUT = 128 * 1024
MAX_SECONDS = 180
CODEX_SWITCHES = [
    "-c", 'web_search="disabled"',
    "-c", "mcp_servers={}",
    "-c", 'model_provider="openai"',
    "-c", "analytics.enabled=false",
    "-c", "project_doc_max_bytes=0",
    "-c", "features.skip_host_skill_discovery=true",
    "--disable", "shell_tool",
    "--disable", "unified_exec",
    "--disable", "view_image",
    "--disable", "apps",
    "--disable", "plugins",
    "--disable", "hooks",
    "--disable", "multi_agent",
    "--disable", "multi_agent_v2",
    "--disable", "image_generation",
    "--disable", "skill_search",
    "--disable", "skill_mcp_dependency_install",
]
PROTOCOL_FAILURE = "The engine returned an unsupported protocol message."


class _Cancelled(RuntimeError):
    pass


def _codex_profile():
    if os.environ.get("INTERLEAVE_CODEX_HOME"):
        return "dedicated"
    if os.environ.get("OPENAI_API_KEY"):
        return "api"
    return "cli"


def _anthropic_helper():
    configured = os.environ.get("INTERLEAVE_ANTHROPIC_KEY_HELPER")
    if configured:
        path = Path(configured)
        if path.is_absolute() and path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return None


def _claude_settings():
    configured = os.environ.get("INTERLEAVE_CLAUDE_SETTINGS")
    if not configured:
        return None
    path = Path(configured)
    if not path.is_absolute():
        return None
    try:
        metadata = path.stat()
    except OSError:
        return None
    if stat.S_ISREG(metadata.st_mode) and metadata.st_uid == os.getuid() and not metadata.st_mode & 0o022:
        return str(path)
    return None


def _provider_path():
    if os.name != "posix":
        return os.environ.get("PATH", os.defpath)
    inherited = os.environ.get("PATH", os.defpath).split(os.pathsep)
    home = Path.home()
    locations = [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
        str(home / ".local" / "bin"), str(home / "bin"),
        str(home / ".cargo" / "bin"), str(home / ".bun" / "bin"),
    ]
    return os.pathsep.join(dict.fromkeys(path for path in inherited + locations if os.path.isabs(path)))


def provider_executable(name):
    executable = shutil.which(name, path=_provider_path())
    return executable if executable and Path(executable).is_file() else None


def _codex_configured(profile):
    dedicated = Path(os.environ.get("INTERLEAVE_CODEX_HOME", ""))
    return profile == "api" or profile == "dedicated" and dedicated.is_absolute() and dedicated.is_dir()


def _claude_configured(settings):
    if os.environ.get("INTERLEAVE_CLAUDE_SETTINGS"):
        return settings is not None
    return bool(os.environ.get("ANTHROPIC_API_KEY") or _anthropic_helper())


def capabilities():
    profile = _codex_profile()
    codex_available = bool(provider_executable("codex")) and (profile == "cli" or _codex_configured(profile))
    explicit_settings = _claude_settings()
    claude_available = bool(provider_executable("claude")) and _claude_configured(explicit_settings)
    codex_detail = (
        "Send text through the Codex CLI. Set up a dedicated Codex profile to receive questions."
        if profile == "cli" else
        "Send text and reply to structured questions. Provider writes are disabled."
    )
    if not codex_available:
        codex_detail = "Install Codex and check the configured Codex profile directory."
    return [
        {
            "id": "codex",
            "name": "Codex",
            "available": codex_available,
            "detail": codex_detail,
            "account": "Codex CLI" if profile == "cli" else "Configured Codex profile",
        },
        {
            "id": "claude",
            "name": "Claude Code",
            "available": claude_available,
            "detail": (
                "Send text through Claude Code. This profile disables interactive requests and writes."
                if claude_available else
                "Install Claude Code and configure an API key, helper or trusted host settings file."
            ),
            "account": "Configured Claude endpoint" if explicit_settings else "Anthropic API key",
        },
        _grok_capability(),
        _antigravity_capability(),
    ]


def _grok_capability():
    model = model_name()
    available = model is not None and bool(os.environ.get("XAI_API_KEY"))
    return {
        "id": "grok",
        "name": "Grok",
        "available": available,
        "detail": (
            "Send text to xAI over HTTPS. Tools are disabled."
            if available else "Set XAI_API_KEY and select a valid Grok model on the host."
        ),
        "account": "xAI API",
        "model": model or "",
    }


def _antigravity_python():
    path = Path(os.environ.get("INTERLEAVE_ANTIGRAVITY_PYTHON", sys.executable))
    if path.is_absolute() and path.is_file() and os.access(path, os.X_OK):
        return str(path)
    return None


@lru_cache(maxsize=4)
def _antigravity_sdk_status(python):
    # Probe metadata without importing the SDK or passing it any credentials.
    # Restart the host after installing or changing its pinned environment.
    probe = (
        "import sys\n"
        "from importlib.metadata import PackageNotFoundError, version\n"
        "try:\n"
        "    installed = version('google-antigravity')\n"
        "except PackageNotFoundError:\n"
        "    sys.exit(10)\n"
        f"sys.exit(0 if installed == {SDK_VERSION!r} else 11)\n"
    )
    try:
        code = subprocess.run(
            [python, "-I", "-c", probe],
            env={"PATH": os.defpath},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
            check=False,
        ).returncode
    except (OSError, subprocess.TimeoutExpired):
        return "unavailable"
    return {0: "supported", 10: "missing", 11: "unsupported"}.get(code, "unavailable")


def _antigravity_detail(python):
    if not os.environ.get("GEMINI_API_KEY"):
        return "Set GEMINI_API_KEY on the host and restart Interleave."
    if not python:
        return "Set INTERLEAVE_ANTIGRAVITY_PYTHON to an absolute Python executable and restart Interleave."
    status = _antigravity_sdk_status(python)
    if status == "missing":
        return f"Install google-antigravity=={SDK_VERSION} in the selected Python environment and restart Interleave."
    if status == "unsupported":
        return f"The selected Python has an unsupported Antigravity SDK. Install version {SDK_VERSION} and restart Interleave."
    if status != "supported":
        return "Interleave could not check the selected Python environment for Antigravity. Check the executable and restart."
    return None


def _antigravity_capability():
    detail = _antigravity_detail(_antigravity_python())
    return {
        "id": "antigravity",
        "name": "Antigravity",
        "available": detail is None,
        "detail": detail or f"Send text through the Google Antigravity SDK {SDK_VERSION}. Tools are disabled.",
        "account": "Google Gemini API",
        "model": ANTIGRAVITY_MODEL,
    }


def _child_env():
    # Providers receive a short allowlist. In particular, inherited extension settings,
    # OpenAI endpoints, API credentials for other engines and proxy variables are excluded.
    allowed = ("HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR")
    return {"PATH": _provider_path(), **{key: os.environ[key] for key in allowed if key in os.environ}}


class _JsonLines:
    def __init__(self, process, cancel, deadline):
        self.process = process
        self.cancel = cancel
        self.deadline = deadline
        self.pending = deque()
        self.buffer = bytearray()
        self.read_fd = process.stdout.fileno()
        self.write_fd = process.stdin.fileno()
        os.set_blocking(self.read_fd, False)
        os.set_blocking(self.write_fd, False)
        self.reader = selectors.DefaultSelector()
        self.reader.register(self.read_fd, selectors.EVENT_READ)

    def check(self):
        if self.cancel.is_set():
            raise _Cancelled("The run was cancelled.")
        if time.monotonic() >= self.deadline:
            raise RuntimeError("The engine exceeded its time limit.")

    def write(self, data):
        with selectors.DefaultSelector() as writer:
            writer.register(self.write_fd, selectors.EVENT_WRITE)
            remaining = memoryview(data)
            while remaining:
                self.check()
                if not writer.select(0.1):
                    continue
                try:
                    written = os.write(self.write_fd, remaining)
                except BlockingIOError:
                    continue
                except OSError as error:
                    raise RuntimeError("The engine stopped accepting input.") from error
                remaining = remaining[written:]

    def send(self, message):
        self.write(json.dumps(message, ensure_ascii=True).encode("ascii") + b"\n")

    def read(self):
        self.check()
        newline = self.buffer.find(b"\n")
        while newline == -1:
            self.check()
            if not self.reader.select(0.1):
                return None
            try:
                chunk = os.read(self.read_fd, 16384)
            except BlockingIOError:
                continue
            if not chunk:
                raise RuntimeError("The engine disconnected before returning a result.")
            self.buffer.extend(chunk)
            if len(self.buffer) > MAX_FRAME:
                raise RuntimeError("The engine returned a message that exceeded the size limit.")
            newline = self.buffer.find(b"\n")
        raw = self.buffer[:newline]
        del self.buffer[:newline + 1]
        try:
            frame = json.loads(raw)
        except (ValueError, UnicodeError) as error:
            raise RuntimeError(PROTOCOL_FAILURE) from error
        if not isinstance(frame, dict):
            raise RuntimeError(PROTOCOL_FAILURE)
        return frame

    def request(self, request_id, method, params):
        self.send({"id": request_id, "method": method, "params": params})
        while True:
            frame = self.read()
            if frame is None:
                continue
            if frame.get("id") == request_id and "method" not in frame:
                result = frame.get("result")
                if not isinstance(result, dict):
                    raise RuntimeError(f"Codex could not complete {method}. Check its account and version.")
                return result
            if "method" in frame and "id" in frame:
                raise RuntimeError("Codex requested unsupported setup permissions.")
            if len(self.pending) >= 128:
                raise RuntimeError("Codex returned too many startup notifications.")
            self.pending.append(frame)


@contextmanager
def _provider(command, cwd, env, cancel):
    if cancel.is_set():
        raise _Cancelled("The run was cancelled.")
    try:
        process = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as error:
        raise RuntimeError("Interleave could not start the provider executable.") from error
    stream = None
    try:
        stream = _JsonLines(process, cancel, time.monotonic() + MAX_SECONDS)
        yield stream
    finally:
        if stream is not None:
            stream.reader.close()
        process.stdin.close()
        process.stdout.close()
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except PermissionError:
            if process.poll() is None:
                process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except PermissionError:
                if process.poll() is None:
                    process.kill()
            process.wait()


class _Output:
    def __init__(self, emit):
        self.emit = emit
        self.size = 0
        self.accepted = False

    def acknowledge(self):
        if not self.accepted:
            self.emit("accepted", {"text": "The engine accepted the turn."})
            self.accepted = True

    def append(self, text):
        if not isinstance(text, str) or not text:
            return
        self.size += len(text.encode("utf-8", errors="replace"))
        if self.size > MAX_OUTPUT:
            raise RuntimeError("The engine exceeded its output limit.")
        self.emit("message", {"text": text})


def _claude(executable, scratch, prompt, output, cancel):
    env = _child_env()
    env.update({
        "CLAUDE_CONFIG_DIR": str(scratch / "claude"),
        "DISABLE_AUTOUPDATER": "1",
        "DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "DISABLE_TELEMETRY": "1",
    })
    key = os.environ.get("ANTHROPIC_API_KEY")
    helper = _anthropic_helper()
    configured_settings = _claude_settings()
    settings = []
    if os.environ.get("INTERLEAVE_CLAUDE_SETTINGS") and not configured_settings:
        raise RuntimeError("Select an absolute, user-owned Claude settings file with restricted write access.")
    if configured_settings:
        settings = ["--settings", configured_settings]
    elif key:
        env["ANTHROPIC_API_KEY"] = key
    elif helper:
        settings = ["--settings", json.dumps({"apiKeyHelper": shlex.quote(helper)})]
    else:
        raise RuntimeError("Configure an Anthropic API key for the host.")
    command = [
        executable,
        "--bare", "--restricted", "--tools", "", "--disable-slash-commands",
        "--no-chrome", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
        "--permission-mode", "dontAsk",
        "--permission-prompts", "none", "--no-session-persistence", "--verbose",
        "--output-format", "stream-json", "--include-partial-messages",
        "--max-budget-usd", "0.25", "--print",
        *settings,
    ]
    had_delta = False
    with _provider(command, scratch, env, cancel) as stream:
        stream.write(prompt.encode("utf-8"))
        stream.process.stdin.close()
        while True:
            message = stream.read()
            if message is None:
                continue
            kind = message.get("type")
            if kind == "stream_event":
                event = message.get("event")
                if not isinstance(event, dict):
                    raise RuntimeError(PROTOCOL_FAILURE)
                if event.get("type") == "message_start":
                    output.acknowledge()
                    had_delta = False
                delta = event.get("delta")
                if event.get("type") == "content_block_delta" and isinstance(delta, dict):
                    if delta.get("type") == "text_delta":
                        output.acknowledge()
                        output.append(delta.get("text"))
                        had_delta = True
            elif kind == "assistant" and not had_delta:
                output.acknowledge()
                assistant = message.get("message") or {}
                for block in assistant.get("content", []):
                    if isinstance(block, dict) and block.get("type") == "text":
                        output.append(block.get("text"))
            elif kind == "result":
                if message.get("is_error") or message.get("subtype") != "success":
                    raise RuntimeError("Claude Code could not finish the turn. Check API access and budget.")
                output.acknowledge()
                if not output.size:
                    output.append(message.get("result"))
                return


def _codex_cli(executable, scratch, prompt, output, cancel):
    command = [
        executable, "-a", "never", *CODEX_SWITCHES,
        "exec", "--ignore-user-config", "--ignore-rules", "--ephemeral",
        "--sandbox", "read-only", "--skip-git-repo-check", "--json", "-",
    ]
    env = _child_env()
    with _provider(command, scratch, env, cancel) as stream:
        stream.write(prompt.encode("utf-8"))
        stream.process.stdin.close()
        while True:
            message = stream.read()
            if message is None:
                continue
            kind = message.get("type")
            if kind == "turn.started":
                output.acknowledge()
            elif kind == "item.completed":
                item = message.get("item") or {}
                if item.get("type") == "agent_message":
                    output.append(item.get("text"))
            elif kind == "turn.completed":
                output.acknowledge()
                return
            elif kind in {"turn.failed", "error"}:
                raise RuntimeError("Codex could not finish the turn. Check CLI access and account status.")


_QUESTIONS = "item/tool/requestUserInput"
_APPROVALS = {
    "item/commandExecution/requestApproval": "Command execution",
    "item/fileChange/requestApproval": "File change",
    "item/permissions/requestApproval": "Expanded permissions",
}
_NO_PERMISSION = {"permissions": {}, "scope": "turn"}


def _request_label(request_id):
    if isinstance(request_id, str):
        encoded = request_id.encode("utf-8", errors="surrogatepass")
        return "text-request-" + hashlib.sha256(encoded).hexdigest()
    return f"request-{request_id}"


def _question_options(value):
    if not isinstance(value, list):
        return []
    options = []
    for option in value[:10]:
        if not isinstance(option, dict):
            continue
        label = option.get("label")
        if not isinstance(label, str) or not label or len(label) > 300:
            continue
        description = option.get("description")
        options.append({
            "label": label,
            "description": description[:1000] if isinstance(description, str) else "",
        })
    return options


def _question_answers(params, request_id, emit, cancelled):
    answers = {}
    sent_ids = []
    questions = params.get("questions")
    if not isinstance(questions, list) or not 1 <= len(questions) <= 6:
        return {"answers": answers}, sent_ids
    for position, question in enumerate(questions):
        if cancelled.is_set():
            break
        if not isinstance(question, dict) or question.get("isSecret"):
            continue
        question_id, prompt = question.get("id"), question.get("question")
        if (
            not isinstance(question_id, str) or question_id in answers
            or not isinstance(prompt, str) or len(prompt) > 16000
        ):
            continue
        options = _question_options(question.get("options"))
        labels = {option["label"] for option in options}
        allow_other = bool(question.get("isOther")) or not options
        request_label = f"{_request_label(request_id)}/{position}"
        answer = emit("question", {
            "id": request_label,
            "text": prompt,
            "target": "Codex",
            "scope": "Answer only",
            "options": options,
            "allow_other": allow_other,
        })
        if (
            isinstance(answer, str) and 0 < len(answer) <= 16000
            and (allow_other or answer in labels)
        ):
            answers[question_id] = {"answers": [answer]}
            sent_ids.append(request_label)
    return {"answers": answers}, sent_ids


def _answer_request(method, params, request_id, emit, cancelled):
    if method == _QUESTIONS:
        return _question_answers(params, request_id, emit, cancelled)
    authority = _APPROVALS[method]
    command = params.get("command")
    reason = params.get("reason")
    presentation = "\n".join(part for part in (authority, reason, command) if isinstance(part, str))
    label = _request_label(request_id)
    decision = emit("approval", {
        "id": label,
        "text": presentation[:16000],
        "target": authority,
        "scope": "Read-only provider. You can deny this request.",
        "approvable": False,
    })
    sent_ids = [label] if decision == "deny" else []
    if method == "item/permissions/requestApproval":
        return _NO_PERMISSION, sent_ids
    return {"decision": "decline"}, sent_ids


class _CodexRequests:
    """Keep reading the provider stream while the operator decides."""

    def __init__(self, stream, emit, thread_id, turn_id):
        self.stream = stream
        self.emit = emit
        self.thread_id = thread_id
        self.turn_id = turn_id
        self.active = {}
        self.seen = set()
        self.answers = queue.SimpleQueue()

    def receive(self, frame):
        request_id, method = frame.get("id"), frame.get("method")
        params = frame.get("params")
        if not isinstance(request_id, (int, str)) or isinstance(request_id, bool):
            raise RuntimeError(PROTOCOL_FAILURE)
        if request_id in self.seen:
            return
        if len(self.seen) >= 64:
            raise RuntimeError("Codex exceeded the decision request limit.")
        self.seen.add(request_id)
        if (
            not isinstance(params, dict)
            or params.get("threadId") != self.thread_id
            or params.get("turnId") != self.turn_id
            or method not in {*_APPROVALS, _QUESTIONS}
        ):
            self.stream.send({
                "id": request_id,
                "error": {"code": -32601, "message": "Request is unavailable in this profile"},
            })
            return
        if len(self.active) >= 8:
            raise RuntimeError("Codex exceeded the simultaneous request limit.")
        stopped = threading.Event()
        self.active[request_id] = (stopped, method)

        def operator_decision():
            try:
                answer = _answer_request(method, params, request_id, self.emit, stopped)
                self.answers.put((request_id, answer))
            except Exception:
                self.answers.put((request_id, None))

        threading.Thread(target=operator_decision, daemon=True).start()

    def flush(self):
        while not self.answers.empty():
            request_id, resolved = self.answers.get()
            if request_id not in self.active:
                continue
            if resolved is None:
                raise RuntimeError("The host could not resolve a provider request.")
            answer, decision_ids = resolved
            self.stream.send({"id": request_id, "result": answer})
            self.active.pop(request_id)
            for decision_id in decision_ids:
                self.emit("decision_sent", {"id": decision_id})

    def withdraw(self, request_id):
        pending = self.active.pop(request_id, None)
        if pending is None:
            return
        stopped, method = pending
        stopped.set()
        label = _request_label(request_id)
        if method == _QUESTIONS:
            for position in range(6):
                self.emit("withdraw", {"id": f"{label}/{position}"})
        else:
            self.emit("withdraw", {"id": label})

    def close(self):
        for request_id in list(self.active):
            self.withdraw(request_id)


def _codex_turn(stream, prompt, output, scratch):
    stream.request(1, "initialize", {
        "clientInfo": {"name": "interleave", "version": __version__},
        "capabilities": {"experimentalApi": True},
    })
    stream.send({"method": "initialized"})
    if _codex_profile() == "api":
        stream.request(2, "account/login/start", {
            "type": "apiKey",
            "apiKey": os.environ["OPENAI_API_KEY"],
        })
    thread = stream.request(3, "thread/start", {
        "cwd": str(scratch.resolve()),
        "approvalPolicy": "on-request",
        "approvalsReviewer": "user",
        "sandbox": "read-only",
        "ephemeral": True,
        "allowProviderModelFallback": False,
        "environments": [],
    })
    policy = thread.get("sandbox")
    if policy != {"type": "readOnly", "networkAccess": False}:
        raise RuntimeError("Codex did not confirm the read-only, restricted network policy.")
    thread_id = (thread.get("thread") or {}).get("id")
    model = thread.get("model")
    if not isinstance(thread_id, str) or not isinstance(model, str):
        raise RuntimeError(PROTOCOL_FAILURE)
    response = stream.request(4, "turn/start", {
        "threadId": thread_id,
        "environments": [],
        "sandboxPolicy": {"type": "readOnly", "networkAccess": False},
        "input": [{"type": "text", "text": prompt, "text_elements": []}],
        "collaborationMode": {
            "mode": "plan",
            "settings": {
                "model": model,
                "reasoning_effort": None,
                "developer_instructions": (
                    "Work from the supplied text only. Ask the operator for missing facts if needed."
                ),
            },
        },
    })
    turn_id = (response.get("turn") or {}).get("id")
    if not isinstance(turn_id, str):
        raise RuntimeError(PROTOCOL_FAILURE)
    output.acknowledge()
    requests = _CodexRequests(stream, output.emit, thread_id, turn_id)
    streamed_items = set()
    try:
        while True:
            frame = stream.pending.popleft() if stream.pending else stream.read()
            if frame is not None:
                method = frame.get("method")
                params = frame.get("params", {})
                if not isinstance(params, dict):
                    raise RuntimeError(PROTOCOL_FAILURE)
                if method and "id" in frame:
                    requests.receive(frame)
                elif params.get("threadId") == thread_id:
                    if method == "serverRequest/resolved":
                        resolved = params.get("requestId")
                        if isinstance(resolved, (int, str)):
                            requests.withdraw(resolved)
                    elif method == "item/agentMessage/delta" and params.get("turnId") == turn_id:
                        streamed_items.add(params.get("itemId"))
                        output.append(params.get("delta"))
                    elif method == "item/completed" and params.get("turnId") == turn_id:
                        item = params.get("item") or {}
                        if item.get("type") == "agentMessage" and item.get("id") not in streamed_items:
                            output.append(item.get("text"))
                    elif method == "turn/completed":
                        turn = params.get("turn") or {}
                        if turn.get("id") == turn_id:
                            if turn.get("status") != "completed":
                                raise RuntimeError("Codex did not finish the turn successfully.")
                            return
            requests.flush()
    finally:
        requests.close()


def _codex_app_server(executable, scratch, prompt, output, cancel):
    env = _child_env()
    home = os.environ.get("INTERLEAVE_CODEX_HOME")
    if not home:
        home = str(scratch / "codex")
        Path(home).mkdir(mode=0o700)
    elif not Path(home).is_absolute() or not Path(home).is_dir():
        raise RuntimeError("Configure an existing absolute Codex profile directory.")
    env["CODEX_HOME"] = home
    command = [executable, "app-server", "--listen", "stdio://", *CODEX_SWITCHES]
    if _codex_profile() == "api":
        command += ["-c", 'cli_auth_credentials_store="file"']
    with _provider(command, scratch, env, cancel) as stream:
        _codex_turn(stream, prompt, output, scratch)


def _text_worker(engine, scratch, prompt, output, cancel):
    if engine == "grok":
        if not _grok_capability()["available"]:
            raise RuntimeError("Configure a Grok model and XAI_API_KEY on the host.")
        python, worker = sys.executable, "grok_worker.py"
        env = {"XAI_API_KEY": os.environ["XAI_API_KEY"], "INTERLEAVE_GROK_MODEL": model_name()}
    else:
        python, worker = _antigravity_python(), "antigravity_worker.py"
        detail = _antigravity_detail(python)
        if detail:
            raise RuntimeError(detail)
        env = {"GEMINI_API_KEY": os.environ["GEMINI_API_KEY"]}
    env.update(PATH=os.defpath, TMPDIR=str(scratch))
    script = Path(__file__).resolve().with_name(worker)
    with _provider([python, "-I", str(script)], scratch, env, cancel) as stream:
        stream.write(prompt.encode("utf-8"))
        stream.process.stdin.close()
        while True:
            frame = stream.read()
            if frame is None:
                continue
            kind = frame.get("type")
            if kind == "accepted":
                output.acknowledge()
            elif kind == "message" and output.accepted:
                output.append(frame.get("text"))
            elif kind == "done" and output.accepted:
                return
            elif kind == "error" and isinstance(frame.get("text"), str):
                raise RuntimeError(frame["text"])
            else:
                raise RuntimeError(PROTOCOL_FAILURE)


def run_engine(engine: str, project: Path, prompt: str, emit, cancel: threading.Event):
    """Run one explicit turn using only the supplied text. The project stays on the host."""
    if engine not in {"codex", "claude", "grok", "antigravity"}:
        raise RuntimeError("This engine is unavailable.")
    try:
        if not isinstance(prompt, str) or len(prompt.encode("utf-8")) > MAX_OUTPUT:
            raise RuntimeError("The input to the engine is too large.")
    except UnicodeEncodeError as error:
        raise RuntimeError("The engine input must be UTF-8 text.") from error
    output = _Output(emit)
    with tempfile.TemporaryDirectory(prefix="interleave-engine-") as temporary:
        scratch = Path(temporary)
        if engine in {"grok", "antigravity"}:
            _text_worker(engine, scratch, prompt, output, cancel)
            return
        executable = provider_executable(engine)
        if executable is None:
            raise RuntimeError("The provider executable is missing. Install it to continue.")
        if engine == "claude":
            _claude(executable, scratch, prompt, output, cancel)
        elif _codex_profile() == "cli":
            _codex_cli(executable, scratch, prompt, output, cancel)
        else:
            _codex_app_server(executable, scratch, prompt, output, cancel)
