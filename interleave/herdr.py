"""Connect to Herdr Core and scope terminal access to the open project."""

import ctypes
import json
import os
import re
import shlex
import socket
import stat
import struct
import sys
import threading
import time
import tomllib
import unicodedata
from contextlib import contextmanager
from pathlib import Path
from uuid import uuid4

_TERMINAL = re.compile(r"t[1-9][0-9bcdfghjkmnpqrstvwxyz]{0,6}")
_STATUSES = ("idle", "working", "done", "blocked", "error")
_BLOCK_REASONS = ("permission", "question", "auth")
_RESPONSE_LIMIT = 64 * 1024
_TIME_LIMIT = 0.75
_SESSION_LIST_LIMIT = 2 * 1024 * 1024
_LIST_TIME_LIMIT = 4
_WRITE_TIME_LIMIT = 4
_NAME = re.compile(r"[a-z0-9_.-]{1,32}")
_AGENT_LABEL = "interleave-agent"
_AGENT_BINDING = re.compile(r"[0-9a-f]{32}")
_AGENT_NAMES = ("codex", "claude")
_AGENT_TEXT_LIMIT = 48_000
_AGENT_RESPONSE_LIMIT = 512 * 1024
_AGENT_SCREEN_LIMIT = 16_000
_AGENT_SCREEN_LINES = 30
_AGENT_SEND_TIME_LIMIT = 8
_TERMINAL_ESCAPE = re.compile(
    r"\x1b(?:\][^\x1b\x07]*(?:\x07|\x1b\\|$)|[PX^_][^\x1b]*(?:\x1b\\|$)"
    r"|\[[0-?]*[ -/]*[@-~]|[ -/]*[@-~])"
)


def default_endpoint(*, read_config=True):
    if not hasattr(os, "getuid"):
        raise ValueError("Use a local Unix socket to connect to Herdr.")
    override = os.environ.get("HC_SOCKET")
    if override:
        return Path(override)
    if read_config:
        config_home = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
        try:
            with (config_home / "herdr-core" / "config.toml").open("rb") as config:
                configured = tomllib.load(config).get("socket")
            if isinstance(configured, str):
                return Path(configured)
        except (OSError, ValueError, RecursionError):
            pass
    session = os.environ.get("HC_SESSION", "").strip() or "default"
    if session in (".", "..") or not session.isprintable() or set(session) & set('/\\:*?"<>|'):
        raise ValueError("Set a valid Herdr session name or choose its socket.")
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if runtime:
        return Path(runtime) / "herdr-core" / f"{session}.sock"
    user_runtime = Path("/run/user") / str(os.getuid())
    if user_runtime.is_dir():
        return user_runtime / "herdr-core" / f"{session}.sock"
    state_home = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state_home / "herdr-core" / session / f"{session}.sock"


def _peer_uid(connection):
    if sys.platform == "linux":
        credentials = struct.Struct("iII")
        _, uid, _ = credentials.unpack(
            connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, credentials.size),
        )
        return uid
    if sys.platform == "darwin":
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        getpeereid = ctypes.CDLL(None).getpeereid
        getpeereid.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)]
        getpeereid.restype = ctypes.c_int
        if getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid)) == 0:
            return uid.value
    return None


class HerdrProject:
    def __init__(self, endpoint: Path, project: Path, project_identity):
        if not endpoint.is_absolute() or not str(endpoint).isprintable():
            raise ValueError("Enter an absolute path to the Herdr socket.")
        self.endpoint = endpoint
        self.project = project
        self.project_identity = project_identity

    @contextmanager
    def _connect(self):
        if not hasattr(socket, "AF_UNIX") or not hasattr(os, "geteuid"):
            raise ValueError("Use a local Unix socket to connect to Herdr.")
        uid = os.geteuid()
        entry = self.endpoint.lstat()
        parent = self.endpoint.parent.stat()
        if (not stat.S_ISSOCK(entry.st_mode) or entry.st_uid != uid or parent.st_uid != uid
                or parent.st_mode & (stat.S_IWGRP | stat.S_IWOTH)):
            raise ValueError("Choose a Herdr socket owned by this account in a protected directory.")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(_TIME_LIMIT)
            connection.connect(os.fspath(self.endpoint))
            if _peer_uid(connection) != uid:
                raise ValueError("The Herdr connection belongs to another account or cannot be verified.")
            checked = self.endpoint.lstat()
            if (entry.st_dev, entry.st_ino) != (checked.st_dev, checked.st_ino):
                raise ValueError("The Herdr socket changed. Connect again before managing terminals.")
            yield connection

    @staticmethod
    def _request(connection, request_id, method, params, *, limit=_RESPONSE_LIMIT, timeout=None):
        request = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}
        timeout = _TIME_LIMIT if timeout is None else timeout
        deadline = time.monotonic() + timeout
        connection.settimeout(timeout)
        connection.sendall(json.dumps(request).encode("ascii") + b"\n")
        response = bytearray()
        while len(response) <= limit:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            connection.settimeout(remaining)
            chunk = connection.recv(min(4096, limit + 1 - len(response)))
            line, found, _ = chunk.partition(b"\n")
            response.extend(line)
            if len(response) > limit or not chunk:
                break
            if found:
                try:
                    message = json.loads(response)
                except (UnicodeError, ValueError, RecursionError):
                    break
                if (isinstance(message, dict) and message.get("jsonrpc") == "2.0"
                        and type(message.get("id")) is int and message["id"] == request_id
                        and "error" not in message and isinstance(message.get("result"), dict)):
                    return message["result"]
                break
        raise ValueError("Herdr did not return a valid response.")

    def _project_matches(self):
        entry = self.project.lstat()
        return stat.S_ISDIR(entry.st_mode) and self.project_identity == (entry.st_dev, entry.st_ino)

    def _in_project(self, directory):
        if not isinstance(directory, str) or not Path(directory).is_absolute():
            return False
        try:
            resolved = Path(directory).resolve(strict=True)
            return resolved.is_dir() and resolved.is_relative_to(self.project)
        except (OSError, RuntimeError, ValueError):
            return False

    def _in_scope(self, terminal):
        foreground = terminal.get("foreground")
        return (
            self._in_project(terminal.get("cwd"))
            and (terminal.get("state") == "finished" or (
                isinstance(foreground, dict) and self._in_project(foreground.get("cwd"))
            ))
        )


def _managed_terminal(terminal):
    labels = terminal.get("labels")
    return isinstance(labels, dict) and _AGENT_LABEL in labels


def _agent_text(text):
    if (not isinstance(text, str) or not text.strip() or len(text) > _AGENT_TEXT_LIMIT
            or any(unicodedata.category(char) in ("Cc", "Cs") and char not in "\n\t" for char in text)):
        raise ValueError("Enter a task in plain text.")


def _uncertain_agent_write():
    return {"status": "uncertain"}


def _terminal_identity(terminal):
    if not isinstance(terminal, dict):
        raise ValueError("Herdr did not verify the terminal's identity.")
    address = terminal.get("address")
    created = terminal.get("created_ms")
    phase = terminal.get("state")
    if (not isinstance(address, str) or not _TERMINAL.fullmatch(address)
            or type(created) is not int or not 0 <= created < 2**64
            or phase not in ("live", "finished")):
        raise ValueError("Herdr did not verify the terminal's identity.")
    return address, str(created), phase


def _status(terminal, view):
    if view["state"] == "live":
        report = terminal.get("status")
        status = report.get("state") if isinstance(report, dict) else None
        view["reported_status"] = status if status in _STATUSES else "unknown"
        if status == "blocked" and report.get("kind") in _BLOCK_REASONS:
            view["reported_block_reason"] = report["kind"]
    return view


class HerdrObserver(HerdrProject):
    """Bind the first in-scope observation to the terminal's creation time."""

    def __init__(self, endpoint: Path, terminal: str, project: Path, project_identity):
        super().__init__(endpoint, project, project_identity)
        if not _TERMINAL.fullmatch(terminal):
            raise ValueError("Use a local terminal ID such as t7.")
        self.terminal = terminal
        self.created = None
        self.lock = threading.Lock()

    def _read(self):
        with self._connect() as connection:
            return self._request(connection, 1, "terminal.get", {"terminal": self.terminal})

    def _project_view(self, terminal):
        address, created, phase = _terminal_identity(terminal)
        if address != self.terminal:
            raise ValueError("Herdr did not verify the selected terminal's identity.")
        if self.created is not None and self.created != created:
            raise ValueError("Herdr reused this terminal ID. Reopen the workbench to select it again.")
        if not self._project_matches() or not self._in_scope(terminal):
            raise ValueError("The selected terminal's working directory could not be verified inside this project.")
        self.created = created
        return _status(terminal, {"terminal": self.terminal, "state": phase})

    def snapshot(self):
        """Return only display-safe state for the selected terminal."""
        if not self.lock.acquire(blocking=False):
            return self._unavailable("Herdr status is being checked.")
        try:
            if not self._project_matches():
                return self._unavailable("Reopen the workbench to verify the selected project.")
            return self._project_view(self._read())
        except ValueError as exc:
            return self._unavailable(str(exc))
        except OSError:
            return self._unavailable("The selected Herdr terminal is unavailable.")
        finally:
            self.lock.release()

    def _unavailable(self, detail):
        return {"terminal": self.terminal, "state": "unavailable", "detail": detail}


class HerdrSessions(HerdrProject):
    """Manage local terminals on the core selected for this open project."""

    def __init__(self, endpoint: Path, project: Path, project_identity):
        super().__init__(endpoint, project, project_identity)
        self.connection_id = uuid4().hex
        with self._connect() as connection:
            self.core_id = self._core(connection)

    def _check_project(self):
        if not self._project_matches():
            raise ValueError("Reopen the workbench to verify the selected project.")

    def _core(self, connection):
        self._check_project()
        status = self._request(connection, 1, "server.status", {})
        core = status.get("core")
        identifier = core.get("id") if isinstance(core, dict) else None
        if not isinstance(identifier, str) or not identifier or len(identifier) > 128:
            raise ValueError("Herdr did not report the core's identity.")
        return identifier

    def _check_core(self, connection):
        if self._core(connection) != self.core_id:
            raise ValueError("The Herdr core changed. Connect again before managing terminals.")

    def _list(self, connection, request_id, *, include_finished=True, labels=None):
        params = {"all": include_finished}
        if labels is not None:
            params["labels"] = labels
        result = self._request(
            connection, request_id, "terminal.list", params,
            limit=_SESSION_LIST_LIMIT, timeout=_LIST_TIME_LIMIT,
        )
        terminals = result.get("terminals")
        if not isinstance(terminals, list) or any(not isinstance(item, dict) for item in terminals):
            raise ValueError("Herdr did not return a valid terminal list.")
        machines = result.get("machines")
        if not isinstance(machines, list):
            raise ValueError("Herdr did not return a valid machine list.")
        return terminals, machines

    def _attach_command(self, terminal):
        return f"env HC_SOCKET={shlex.quote(str(self.endpoint))} hc attach {terminal}"

    def _verify_live(self, connection, request_id, terminal, created):
        if not isinstance(terminal, str) or not _TERMINAL.fullmatch(terminal):
            raise ValueError("Select a local Herdr terminal.")
        current = self._request(connection, request_id, "terminal.get", {"terminal": terminal})
        if _terminal_identity(current) != (terminal, created, "live") or not self._in_scope(current):
            raise ValueError("The terminal changed. Refresh the session list.")
        if _managed_terminal(current):
            raise ValueError("Open this terminal from its Interleave task.")
        self._check_project()

    def attachment(self, terminal, created):
        with self._connect() as connection:
            self._check_core(connection)
            self._verify_live(connection, 2, terminal, created)
        return {"socket": str(self.endpoint), "terminal": terminal, "attach_command": self._attach_command(terminal)}

    def snapshot(self):
        snapshot = {"state": "unavailable", "connection_id": self.connection_id, "sessions": []}
        try:
            with self._connect() as connection:
                self._check_core(connection)
                terminals, _ = self._list(connection, 2)
            self._check_project()
            sessions = []
            for terminal in terminals:
                if _managed_terminal(terminal):
                    continue
                try:
                    address, created, phase = _terminal_identity(terminal)
                except ValueError:
                    continue
                if not self._in_scope(terminal):
                    continue
                view = _status(terminal, {"terminal": address, "created_ms": created, "state": phase})
                name = terminal.get("name")
                if isinstance(name, str) and _NAME.fullmatch(name):
                    view["name"] = name
                if phase == "live":
                    view["attach_command"] = self._attach_command(address)
                sessions.append(view)
            if not sessions and terminals:
                snapshot["detail"] = "Herdr reports no terminals with a verified working directory in this project."
            snapshot.update(state="connected", socket=str(self.endpoint), sessions=sessions)
        except ValueError as exc:
            snapshot["detail"] = str(exc)
        except OSError:
            snapshot["detail"] = "The Herdr socket is unavailable. Check that Herdr Core is running."
        return snapshot

    def _check_stop_dependents(self, connection, request_id, terminal):
        live, machines = self._list(connection, request_id, include_finished=False)
        # Herdr can end remote dependents even if they are missing from this list.
        if machines or any("/" in str(item.get("address", "")) for item in live):
            raise ValueError("This Herdr core has remote machines. Stop the terminal in Herdr.")
        if any(
            isinstance(item.get("parent"), str) and item["parent"].rsplit("/", 1)[-1] == terminal
            and item.get("state") == "live" and item.get("die_with_parent") is not False
            for item in live
        ):
            raise ValueError("This terminal has dependent Herdr terminals. Manage it directly in Herdr.")

    def change(self, terminal, created, reserve):
        with self._connect() as connection:
            self._check_core(connection)
            if terminal is None:
                method = "terminal.run"
                params = {"cwd": str(self.project), "no_parent": True}
            else:
                params = {"terminal": terminal}
                self._check_stop_dependents(connection, 2, terminal)
                self._verify_live(connection, 3, terminal, created)
                method = "terminal.kill"
            self._check_project()
            uncertain = reserve()
            try:
                result = self._request(connection, 4, method, params, timeout=_WRITE_TIME_LIMIT)
                address, stamp, phase = _terminal_identity(result)
                if terminal is not None and (address, stamp, phase) != (terminal, created, "finished"):
                    return uncertain
                if not self._in_project(result.get("cwd")):
                    return uncertain
                return {"terminal": address, "created_ms": stamp, "state": phase}
            except (ValueError, OSError):
                return uncertain

    @staticmethod
    def _check_binding(binding):
        if not isinstance(binding, str) or not _AGENT_BINDING.fullmatch(binding):
            raise ValueError("Herdr could not verify this task.")

    def _agent_view(self, current, binding, terminal=None, created=None):
        address, stamp, phase = _terminal_identity(current)
        labels = current.get("labels")
        argv = current.get("argv")
        foreground = current.get("foreground")
        if (not isinstance(labels, dict) or labels.get(_AGENT_LABEL) != binding
                or (terminal is not None and (address, stamp) != (terminal, created))
                or not isinstance(argv, list) or len(argv) != 3
                or any(not isinstance(arg, str) for arg in argv)
                or not Path(argv[0]).is_absolute() or Path(argv[0]).name not in _AGENT_NAMES
                or argv[1] != "--" or current.get("keep") is not False
                or current.get("template") is not None or current.get("parent") is not None
                or not isinstance(current.get("cwd"), str)
                or Path(current["cwd"]) != self.project
                or (phase == "live" and foreground is not None and not self._in_scope(current))):
            raise ValueError("Herdr could not verify this task's terminal.")
        self._check_project()

        view = _status(current, {"terminal": address, "created_ms": stamp, "state": phase})
        records = current.get("records")
        if phase == "live" and view["reported_status"] != "blocked" and isinstance(records, dict):
            for record in records.values():
                if isinstance(record, dict) and record.get("state") == "blocked":
                    view["reported_status"] = "blocked"
                    if record.get("kind") in _BLOCK_REASONS:
                        view["reported_block_reason"] = record["kind"]
                    break
        view["can_send"] = False
        if phase == "finished":
            code = current.get("exit_code")
            if type(code) is int and -(2**31) <= code < 2**31:
                view["exit_code"] = code
        elif view["reported_status"] == "idle" and isinstance(foreground, dict):
            pid = current.get("pid")
            front_pid = foreground.get("pid")
            # A tool running in the foreground can consume keystrokes meant
            # for the agent. Send only when the original agent is foreground.
            view["can_send"] = (type(pid) is int and pid > 0 and type(front_pid) is int
                                and pid == front_pid and foreground.get("name") == Path(argv[0]).name)
        return view

    def _get_agent(self, connection, request_id, binding, terminal, created):
        self._check_binding(binding)
        if not isinstance(terminal, str) or not _TERMINAL.fullmatch(terminal):
            raise ValueError("Select this task's Herdr terminal.")
        current = self._request(connection, request_id, "terminal.get", {"terminal": terminal},
                                limit=_AGENT_RESPONSE_LIMIT)
        return self._agent_view(current, binding, terminal, created)

    def launch_agent(self, executable, prompt, binding, reserve=_uncertain_agent_write):
        self._check_binding(binding)
        _agent_text(prompt)
        executable = Path(executable)
        if (not executable.is_absolute() or executable.name not in _AGENT_NAMES
                or not executable.is_file() or not os.access(executable, os.X_OK)):
            raise ValueError("Choose an installed Codex or Claude Code program.")
        params = {"argv": [str(executable), "--", prompt], "cwd": str(self.project),
                  "no_parent": True, "labels": {_AGENT_LABEL: binding}}
        with self._connect() as connection:
            self._check_core(connection)
            self._check_project()
            uncertain = reserve()
            try:
                result = self._request(connection, 2, "terminal.run", params,
                                       limit=_AGENT_RESPONSE_LIMIT, timeout=_WRITE_TIME_LIMIT)
                if result.get("argv") != params["argv"]:
                    return uncertain
                return self._agent_view(result, binding)
            except (ValueError, OSError):
                return uncertain

    def agent_session(self, binding, terminal, created):
        self._check_binding(binding)
        with self._connect() as connection:
            self._check_core(connection)
            if terminal is None and created is None:
                terminals, _ = self._list(connection, 2, labels={_AGENT_LABEL: binding})
                matching = [item for item in terminals if _managed_terminal(item)
                            and item["labels"][_AGENT_LABEL] == binding]
                if len(matching) != 1:
                    raise ValueError("Herdr could not find one terminal for this task.")
                terminal, created, _ = _terminal_identity(matching[0])
                return self._get_agent(connection, 3, binding, terminal, created)
            return self._get_agent(connection, 2, binding, terminal, created)

    def send_agent(self, binding, terminal, created, text, reserve=_uncertain_agent_write):
        _agent_text(text)
        if text.lstrip().startswith(("/", "!")):
            raise ValueError("Enter a follow-up for the agent. Use Herdr to enter a command.")
        with self._connect() as connection:
            self._check_core(connection)
            view = self._get_agent(connection, 2, binding, terminal, created)
            if not view["can_send"]:
                raise ValueError("The agent isn’t ready for a follow-up. Open its terminal to check.")
            self._check_project()
            uncertain = reserve()
            try:
                result = self._request(connection, 3, "terminal.send",
                                       {"terminal": terminal, "text": text, "if": "idle"},
                                       timeout=_AGENT_SEND_TIME_LIMIT)
                turn = result.get("turn")
                if type(turn) is not int or not 0 <= turn < 2**64:
                    return uncertain
                return {"status": "sent", "turn": str(turn)}
            except (ValueError, OSError):
                return uncertain

    def read_agent(self, binding, terminal, created):
        with self._connect() as connection:
            self._check_core(connection)
            self._get_agent(connection, 2, binding, terminal, created)
            # Positive history counts let Herdr scroll full-screen programs
            # through simulated input. Zero returns the visible screen only.
            result = self._request(connection, 3, "terminal.read", {"terminal": terminal, "lines": 0},
                                   limit=_AGENT_RESPONSE_LIMIT, timeout=_LIST_TIME_LIMIT)
            self._get_agent(connection, 4, binding, terminal, created)
        screen = result.get("text")
        if not isinstance(screen, str):
            raise ValueError("Herdr did not return the terminal screen.")
        screen = _TERMINAL_ESCAPE.sub("", screen)
        screen = "".join(char for char in screen if char.isprintable() or char in "\n\t")
        return {"text": "\n".join(screen.splitlines()[-_AGENT_SCREEN_LINES:])[-_AGENT_SCREEN_LIMIT:]}

    def attachment_agent(self, binding, terminal, created):
        with self._connect() as connection:
            self._check_core(connection)
            view = self._get_agent(connection, 2, binding, terminal, created)
            if view["state"] != "live":
                raise ValueError("This Herdr terminal has already closed.")
        return {"socket": str(self.endpoint), "terminal": terminal, "attach_command": self._attach_command(terminal)}

    def stop_agent(self, binding, terminal, created, reserve=_uncertain_agent_write):
        with self._connect() as connection:
            self._check_core(connection)
            view = self._get_agent(connection, 2, binding, terminal, created)
            if view["state"] != "live":
                raise ValueError("This Herdr terminal has already closed.")
            self._check_stop_dependents(connection, 3, terminal)
            self._get_agent(connection, 4, binding, terminal, created)
            uncertain = reserve()
            try:
                result = self._request(connection, 5, "terminal.kill", {"terminal": terminal},
                                       limit=_AGENT_RESPONSE_LIMIT, timeout=_WRITE_TIME_LIMIT)
                view = self._agent_view(result, binding, terminal, created)
                return view if view["state"] == "finished" else uncertain
            except (OSError, ValueError):
                return uncertain
