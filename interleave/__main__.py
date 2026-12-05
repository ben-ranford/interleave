"""Launch the local Interleave host."""

import argparse
import hashlib
import hmac
import json
import os
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import secrets
from socketserver import TCPServer
import sys
import webbrowser

from . import __version__
from .discovery import discover_tools
from .fixtures import prepare_demo
from .herdr import default_endpoint
from .host import CommandError, Workbench

MAX_BODY = 2_000_000
STATIC = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/static/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/static/styles.css": ("styles.css", "text/css; charset=utf-8"),
}
CSP = (
    "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "
    "img-src 'self' data: blob:; font-src 'self'; frame-src 'self' blob:; "
    "frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
)


class LocalServer(ThreadingHTTPServer):
    """Numeric loopback listener with a per-launch bearer secret."""

    request_queue_size = 32

    def __init__(self, port, workbench):
        self.workbench = workbench
        self.token = secrets.token_urlsafe(32)
        super().__init__(("127.0.0.1", port), Request)
        self.authority = f"127.0.0.1:{self.server_port}"
        self.origin = f"http://{self.authority}"

    def server_bind(self):
        # The listener uses a literal IPv4 address. Do not wait for reverse DNS.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(8)
        return connection, address


class Request(BaseHTTPRequestHandler):
    server_version = "Interleave"
    sys_version = ""

    def log_message(self, format, *args):
        pass

    def _headers(self, code, content_type, size):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()

    def _send(self, code, content_type, data):
        self._headers(code, content_type, len(data))
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _json(self, code, payload):
        data = json.dumps(payload, ensure_ascii=True).encode("ascii")
        self._send(code, "application/json; charset=utf-8", data)

    def _authorized(self):
        if self.headers.get_all("Host") != [self.server.authority]:
            self._json(HTTPStatus.BAD_REQUEST, {"error": "Open Interleave using its local launch URL."})
            return False
        return True

    def _api_allowed(self, *, require_origin=False):
        origins = self.headers.get_all("Origin", [])
        if (origins and origins != [self.server.origin]) or (require_origin and not origins):
            self._json(HTTPStatus.FORBIDDEN, {"error": "The request does not come from this workbench."})
            return False
        auth = self.headers.get_all("Authorization", [])
        authorized = len(auth) == 1 and hmac.compare_digest(
            auth[0].encode("latin-1"), f"Bearer {self.server.token}".encode("ascii"),
        )
        if not authorized:
            self._json(HTTPStatus.UNAUTHORIZED, {"error": "Open Interleave using its current launch URL."})
            return False
        return True

    def do_GET(self):
        if not self._authorized():
            return
        if self.path == "/api/state":
            if self._api_allowed():
                try:
                    self._json(HTTPStatus.OK, self.server.workbench.state())
                except (ValueError, RuntimeError, OSError):
                    self._json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "The host could not load this workbench."})
            return
        resource = STATIC.get(self.path)
        if resource is not None:
            filename, content_type = resource
            try:
                data = (Path(__file__).with_name("static") / filename).read_bytes()
            except FileNotFoundError:
                self._json(HTTPStatus.NOT_FOUND, {"error": "This workbench file is unavailable."})
                return
            self._send(HTTPStatus.OK, content_type, data)
        else:
            self._json(HTTPStatus.NOT_FOUND, {"error": "This resource is unavailable."})

    def do_POST(self):
        if not self._authorized():
            return
        if self.path != "/api/command":
            self._json(HTTPStatus.NOT_FOUND, {"error": "This resource is unavailable."})
            return
        if not self._api_allowed(require_origin=True):
            return
        lengths = self.headers.get_all("Content-Length", [])
        if self.headers.get("Transfer-Encoding") or len(lengths) != 1 or not lengths[0].isascii() or not lengths[0].isdigit():
            self._json(HTTPStatus.BAD_REQUEST, {"error": "Send a JSON command with a valid length."})
            return
        if len(lengths[0]) > 10:
            self._json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "The command is too large."})
            return
        length = int(lengths[0])
        if length > MAX_BODY:
            self._json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "The command is too large."})
            return
        if self.headers.get_content_type() != "application/json":
            self._json(HTTPStatus.UNSUPPORTED_MEDIA_TYPE, {"error": "Send the command as JSON."})
            return
        try:
            body = json.loads(self.rfile.read(length))
        except (ValueError, RecursionError):
            self._json(HTTPStatus.BAD_REQUEST, {"error": "The command has invalid JSON."})
            return
        except TimeoutError:
            self._json(HTTPStatus.REQUEST_TIMEOUT, {"error": "The command expired before it arrived."})
            return
        try:
            result = self.server.workbench.command(body)
            self._json(HTTPStatus.OK, {"result": result, "state": self.server.workbench.state()})
        except CommandError as exc:
            self._json(exc.status, {"error": str(exc)})
        except (ValueError, RuntimeError, OSError, RecursionError):
            self._json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "The host could not complete this command."})


def main():
    parser = argparse.ArgumentParser(prog="interleave", description=__doc__)
    parser.add_argument("--version", action="version", version=f"Interleave {__version__}")
    project_source = parser.add_mutually_exclusive_group(required=True)
    project_source.add_argument("--project", type=Path, help="Trusted project folder")
    project_source.add_argument("--demo", action="store_true", help="Open the offline demo")
    project_source.add_argument("--discover", action="store_true", help="Report local coding tools as JSON")
    parser.add_argument("--db", type=Path, help="Path to a SQLite database outside the working folder")
    parser.add_argument("--port", type=int, default=0, help="Loopback port (0 selects a free port)")
    parser.add_argument("--no-browser", action="store_true", help="Print the app URL without opening a browser")
    parser.add_argument("--herdr", action="store_true", help="Connect to local Herdr Core for this project")
    parser.add_argument("--herdr-socket", type=Path, help="Connect to a custom local Herdr socket")
    parser.add_argument("--herdr-terminal", help="Herdr terminal ID to watch, for example t7")
    args = parser.parse_args()
    if args.discover:
        print(json.dumps(discover_tools(), separators=(",", ":")))
        return 0
    if not 0 <= args.port <= 65535:
        parser.error("choose a port between 0 and 65535")
    if args.demo and (args.herdr or args.herdr_socket is not None or args.herdr_terminal is not None):
        parser.error("use Herdr with --project")
    if args.herdr_terminal is not None and (args.herdr or args.herdr_socket is None):
        parser.error("use --herdr-socket with --herdr-terminal to watch a single terminal")
    herdr = (args.herdr_socket, args.herdr_terminal) if args.herdr_terminal is not None else None
    state_dir = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state") / "interleave"
    try:
        project = state_dir / "demo" if args.demo else args.project.absolute()
        if args.demo:
            prepare_demo(project)
        project_key = hashlib.sha256(os.fsencode(project.resolve(strict=True))).hexdigest()[:24]
        database = args.db or state_dir / "projects" / f"{project_key}.sqlite3"
        herdr_socket = None if herdr else args.herdr_socket or (default_endpoint() if args.herdr else None)
        with Workbench(project, database, offline=args.demo, herdr=herdr, herdr_socket=herdr_socket) as workbench:
            with LocalServer(args.port, workbench) as server:
                launch_url = f"{server.origin}/#{server.token}"
                if args.no_browser or not webbrowser.open(launch_url):
                    print(launch_url, flush=True)
                try:
                    server.serve_forever()
                except KeyboardInterrupt:
                    pass
    except (OSError, RuntimeError, ValueError) as exc:
        print(f"Interleave: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
