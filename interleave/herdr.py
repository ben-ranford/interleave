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

    def _list(self, connection, request_id, *, include_finished=True):
        result = self._request(
            connection, request_id, "terminal.list", {"all": include_finished},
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
        if not _TERMINAL.fullmatch(terminal):
            raise ValueError("Select a local Herdr terminal.")
        current = self._request(connection, request_id, "terminal.get", {"terminal": terminal})
        if _terminal_identity(current) != (terminal, created, "live") or not self._in_scope(current):
            raise ValueError("The terminal changed. Refresh the session list.")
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

    def change(self, terminal, created, reserve):
        with self._connect() as connection:
            self._check_core(connection)
            if terminal is None:
                method = "terminal.run"
                params = {"cwd": str(self.project), "no_parent": True}
            else:
                params = {"terminal": terminal}
                live, machines = self._list(connection, 2, include_finished=False)
                # Herdr can end remote dependents when a local terminal exits,
                # even if those dependents are currently missing from the list.
                if machines or any("/" in str(item.get("address", "")) for item in live):
                    raise ValueError("This Herdr core has remote machines. Stop the terminal in Herdr.")
                if any(
                    isinstance(item.get("parent"), str) and item["parent"].rsplit("/", 1)[-1] == terminal
                    and item.get("state") == "live" and item.get("die_with_parent") is not False
                    for item in live
                ):
                    raise ValueError("This terminal has dependent Herdr terminals. Manage it directly in Herdr.")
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
