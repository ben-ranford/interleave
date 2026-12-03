"""Observe an explicitly selected Herdr Core terminal through its local socket."""

import ctypes
import json
import os
import re
import socket
import stat
import struct
import sys
import threading
import time
from pathlib import Path

_TERMINAL = re.compile(r"t[1-9][0-9bcdfghjkmnpqrstvwxyz]{0,6}")
_STATUSES = ("idle", "working", "done", "blocked", "error")
_BLOCK_REASONS = ("permission", "question", "auth")
_RESPONSE_LIMIT = 64 * 1024
_TIME_LIMIT = 0.75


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


class HerdrObserver:
    """Bind the first in-scope observation to the terminal's creation time."""

    def __init__(self, endpoint: Path, terminal: str, project: Path, project_identity):
        if not endpoint.is_absolute() or not _TERMINAL.fullmatch(terminal):
            raise ValueError("Use an absolute Herdr socket path and a local terminal ID such as t7.")
        self.endpoint = endpoint
        self.terminal = terminal
        self.project = project
        self.project_identity = project_identity
        self.created = None
        self.lock = threading.Lock()

    def _read(self):
        uid = os.geteuid()
        entry = self.endpoint.lstat()
        parent = self.endpoint.parent.stat()
        if (not stat.S_ISSOCK(entry.st_mode) or entry.st_uid != uid or parent.st_uid != uid
                or parent.st_mode & (stat.S_IWGRP | stat.S_IWOTH)):
            raise ValueError("Choose a Herdr socket owned by this account in a protected directory.")

        request = {"jsonrpc": "2.0", "id": 1, "method": "terminal.get", "params": {"terminal": self.terminal}}
        deadline = time.monotonic() + _TIME_LIMIT
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(_TIME_LIMIT)
            connection.connect(os.fspath(self.endpoint))
            if _peer_uid(connection) != uid:
                raise ValueError("The Herdr connection belongs to another account or cannot be verified.")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError
            connection.settimeout(remaining)
            connection.sendall(json.dumps(request).encode("ascii") + b"\n")
            response = bytearray()
            while len(response) <= _RESPONSE_LIMIT:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                connection.settimeout(remaining)
                chunk = connection.recv(min(4096, _RESPONSE_LIMIT + 1 - len(response)))
                line, found, _ = chunk.partition(b"\n")
                response.extend(line)
                if len(response) > _RESPONSE_LIMIT or not chunk:
                    break
                if found:
                    try:
                        message = json.loads(response)
                    except (UnicodeError, ValueError, RecursionError):
                        break
                    if (isinstance(message, dict) and message.get("jsonrpc") == "2.0"
                            and type(message.get("id")) is int and message["id"] == 1
                            and "error" not in message and isinstance(message.get("result"), dict)):
                        return message["result"]
                    break
        raise ValueError("Herdr did not return a valid response for this terminal.")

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

    def _project_view(self, terminal):
        created = terminal.get("created_ms")
        phase = terminal.get("state")
        if (terminal.get("address") != self.terminal or type(created) is not int or not 0 <= created < 2**64
                or phase not in ("live", "finished")):
            raise ValueError("Herdr did not verify the selected terminal's identity.")
        if self.created is not None and self.created != created:
            raise ValueError("Herdr reused this terminal ID. Reopen the workbench to select it again.")
        foreground = terminal.get("foreground")
        if (not self._project_matches() or not self._in_project(terminal.get("cwd"))
                or (phase == "live" and (
                    not isinstance(foreground, dict) or not self._in_project(foreground.get("cwd"))
                ))):
            raise ValueError("The selected terminal's working directory could not be verified inside this project.")

        self.created = created
        report = terminal.get("status")
        view = {"terminal": self.terminal, "state": phase}
        if phase == "live":
            status = report.get("state") if isinstance(report, dict) else None
            view["reported_status"] = status if status in _STATUSES else "unknown"
            if status == "blocked" and report.get("kind") in _BLOCK_REASONS:
                view["reported_block_reason"] = report["kind"]
        return view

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
