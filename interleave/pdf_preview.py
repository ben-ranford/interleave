"""Rasterize selected PDF pages in a separate, restricted macOS process."""

import base64
import functools
import os
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

MAX_PDF_BYTES = 2 * 1024 * 1024
MAX_PDF_PAGE = 100
MAX_PNG_EDGE = 1200
MAX_PNG_BYTES = 6 * 1024 * 1024
MAX_RSS_KIB = 384 * 1024
PREVIEW_TIMEOUT = 6
_PREVIEW_SLOT = threading.BoundedSemaphore(1)
_PNG = b"\x89PNG\r\n\x1a\n"

# Permit only the dynamic loader, system libraries and the selected PDF. The
# renderer has no network, child process, service lookup or project access.
_MAC_SANDBOX = """(version 1)
(deny default)
(import "dyld-support.sb")
(allow sysctl-read)
(allow file-read-metadata)
(allow process-exec (literal (param "RENDERER")))
(allow file-read* (literal (param "RENDERER")) (literal (param "PDF_INPUT"))
  (subpath "/System/Library") (subpath "/usr/lib") (subpath "/usr/share"))
(allow file-map-executable (subpath "/System/Library") (subpath "/usr/lib"))
(allow file-write* (subpath (param "SCRATCH")))
(deny network*)
(deny mach-lookup)
(deny process-fork)
"""

# The host serves HTTP on threads, so configure child limits in a separate
# interpreter before exec rather than installing a preexec_fn.
_LIMITS = """
import os
import resource
import sys

size = int(sys.argv[1])
for limit, value in ((resource.RLIMIT_CPU, 3), (resource.RLIMIT_FSIZE, size),
                     (resource.RLIMIT_CORE, 0)):
    _, hard = resource.getrlimit(limit)
    if hard != resource.RLIM_INFINITY:
        value = min(value, hard)
    resource.setrlimit(limit, (value, value))
os.execv(sys.argv[2], sys.argv[2:])
"""


def _system_env():
    return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}


@functools.lru_cache(maxsize=1)
def _mac_renderer():
    if sys.platform != "darwin" or not Path("/usr/bin/sandbox-exec").is_file():
        return None
    source = Path(__file__).with_name("pdf_render.swift")
    if not source.is_file():
        return None
    cached = tempfile.TemporaryDirectory(prefix="interleave-pdf-renderer-")
    binary = Path(cached.name).resolve() / "render-pdf"
    try:
        subprocess.run(
            ["/usr/bin/xcode-select", "-p"],
            env=_system_env(), stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            check=True, timeout=3,
        )
        subprocess.run(
            ["/usr/bin/swiftc", "-O", str(source), "-o", str(binary)],
            env=_system_env(), stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            check=True, timeout=25,
        )
    except (OSError, subprocess.SubprocessError):
        cached.cleanup()
        return None
    # Keep the directory alive until the host exits.
    return binary, cached


def _run_renderer(command, scratch, summary_path):
    wrapped = [sys.executable, "-I", "-S", "-c", _LIMITS, str(MAX_PNG_BYTES), *command]
    with summary_path.open("wb") as summary:
        with subprocess.Popen(
            wrapped, stdin=subprocess.DEVNULL, stdout=summary, stderr=subprocess.DEVNULL,
            cwd=scratch, env=_system_env(), start_new_session=True,
        ) as process:
            deadline = time.monotonic() + PREVIEW_TIMEOUT
            try:
                while process.poll() is None:
                    if time.monotonic() >= deadline:
                        raise TimeoutError
                    memory = subprocess.run(
                        ["/bin/ps", "-o", "rss=", "-p", str(process.pid)],
                        env=_system_env(), stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                        timeout=0.5, check=False,
                    ).stdout.strip()
                    if memory.isdigit() and int(memory) > MAX_RSS_KIB:
                        raise MemoryError
                    try:
                        return process.wait(timeout=0.08)
                    except subprocess.TimeoutExpired:
                        continue
                return process.returncode
            finally:
                if process.poll() is None:
                    process.kill()


def _read_output(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as file:
        metadata = os.fstat(file.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1 or metadata.st_size > limit:
            raise ValueError("Invalid renderer output.")
        data = file.read(limit + 1)
        if len(data) > limit:
            raise ValueError("Oversize renderer output.")
        return data


def _png_payload(path):
    data = _read_output(path, MAX_PNG_BYTES)
    if not 24 <= len(data) <= MAX_PNG_BYTES or data[:16] != _PNG + b"\x00\x00\x00\x0dIHDR":
        raise ValueError("Invalid raster preview.")
    width, height = struct.unpack(">II", data[16:24])
    if not 1 <= width <= MAX_PNG_EDGE or not 1 <= height <= MAX_PNG_EDGE:
        raise ValueError("Oversize raster preview.")
    return base64.b64encode(data).decode("ascii")


def pdf_preview_fields(data: bytes, page: int):
    """Return portable PNG fields or a brief reason the original is download-only."""
    if type(page) is not int or not 1 <= page <= MAX_PDF_PAGE:
        raise ValueError(f"Choose a PDF page from 1 to {MAX_PDF_PAGE}.")
    if len(data) > MAX_PDF_BYTES:
        return {"preview_detail": "PDF previews support files up to 2 MiB."}
    if not data.startswith(b"%PDF-"):
        return {"preview_detail": "The file does not have a PDF header."}
    if not _PREVIEW_SLOT.acquire(blocking=False):
        return {"preview_detail": "A PDF preview is already rendering. Try this page again."}
    try:
        renderer = _mac_renderer()
        if renderer is None:
            reason = "A restricted PDF renderer is unavailable on this host."
            if sys.platform == "darwin":
                reason = "PDF preview requires macOS sandbox support and the Xcode Command Line Tools."
            return {"preview_detail": reason}
        binary, _ = renderer
        with tempfile.TemporaryDirectory(prefix="interleave-pdf-") as root:
            scratch = Path(root).resolve()
            source = scratch / "input.pdf"
            output = scratch / "preview.png"
            summary = scratch / "pages.txt"
            source.write_bytes(data)
            command = [
                "/usr/bin/sandbox-exec",
                "-D", f"RENDERER={binary}",
                "-D", f"PDF_INPUT={source}",
                "-D", f"SCRATCH={scratch}",
                "-p", _MAC_SANDBOX,
                str(binary), str(page), str(source), str(output),
            ]
            result = _run_renderer(command, scratch, summary)
            if result not in (0, 4):
                return {"preview_detail": "The PDF could not be rendered under the preview limits."}
            count = int(_read_output(summary, 20).strip())
            if count < 1:
                raise ValueError("Invalid page count.")
            pages = min(count, MAX_PDF_PAGE)
            fields = {"preview_pages": pages}
            if result == 4 or page > pages:
                fields["preview_detail"] = "The requested page is outside this PDF."
                return fields
            fields.update(preview=_png_payload(output), preview_mime="image/png", preview_page=page)
            if count > MAX_PDF_PAGE:
                fields["preview_detail"] = f"Preview shows the first {MAX_PDF_PAGE} pages."
            return fields
    except (MemoryError, ValueError, OSError, subprocess.SubprocessError):
        return {"preview_detail": "The PDF could not be rendered under the preview limits."}
    finally:
        _PREVIEW_SLOT.release()
