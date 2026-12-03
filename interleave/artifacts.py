"""Read and edit bounded, explicitly selected project files."""

import base64
import difflib
import hashlib
import os
import secrets
import stat
import subprocess
import threading
from contextlib import ExitStack, contextmanager
from pathlib import Path
from time import monotonic

MAX_FILE = 2 * 1024 * 1024
MAX_TEXT = 512 * 1024
MAX_ARTIFACTS = 150
MAX_ENTRIES = 3000
MAX_DEPTH = 8

_IMAGE_FORMATS = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
}
_DOCUMENT_FORMATS = {
    ".md": "markdown",
    ".markdown": "markdown",
    ".diff": "diff",
    ".patch": "diff",
    ".html": "html",
    ".htm": "html",
    ".pdf": "pdf",
}
_TEXT_EXTENSIONS = set(
    ".c .cfg .conf .cpp .css .csv .go .h .hpp .java .js .json .jsx .kt .lua "
    ".m .mjs .py .rb .rs .sh .sql .swift .toml .ts .tsx .txt .xml .yaml .yml".split()
)
_TEXT_NAMES = {"README", "LICENSE", "NOTICE", "Makefile", "Dockerfile"}
_HIDDEN_NAMES = {"node_modules", "__pycache__", "credentials", "secrets", "vendor"}
_PRIVATE_NAMES = {"credentials", "secret", "secrets", "id_rsa", "id_ed25519"}
_DIRECTORY = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY
_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
_SAVE_LOCK = threading.Lock()


class ConflictError(ValueError):
    """A file changed after it was previewed."""


class ProjectChangedError(RuntimeError):
    """The selected project root no longer matches the trusted directory."""


def _visible(name):
    return (
        bool(name)
        and not name.startswith(".")
        and name.lower() not in _HIDDEN_NAMES
        and Path(name).stem.lower() not in _PRIVATE_NAMES
        and all(ord(char) >= 32 and char not in "\\\x7f" for char in name)
    )


def _kind(name):
    suffix = Path(name).suffix.lower()
    if suffix in _IMAGE_FORMATS:
        return "image"
    if suffix in _DOCUMENT_FORMATS:
        return _DOCUMENT_FORMATS[suffix]
    if suffix in _TEXT_EXTENSIONS or name in _TEXT_NAMES:
        return "text"
    return None


def _relative_parts(path):
    if not isinstance(path, str) or len(path) > 4096:
        raise ValueError("Select a valid project file.")
    parts = path.split("/")
    if len(parts) > MAX_DEPTH + 1 or not all(_visible(part) for part in parts):
        raise ValueError("Select a visible file inside the project.")
    kind = _kind(parts[-1])
    if kind is None:
        raise ValueError("This file format is unavailable in the workbench.")
    return parts, kind


def _open_root(root, identity):
    try:
        directory = os.open(root, _DIRECTORY)
    except OSError as error:
        if identity is not None:
            raise ProjectChangedError("The selected project directory changed.") from error
        raise ValueError("The project directory is unavailable.") from error
    if identity is not None:
        info = os.fstat(directory)
        if (info.st_dev, info.st_ino) != identity:
            os.close(directory)
            raise ProjectChangedError("The selected project directory changed.")
    return directory


def _check_root(root, identity):
    if identity is not None:
        os.close(_open_root(root, identity))


@contextmanager
def _parent(root, parts, identity=None):
    """Walk by directory descriptor and reject symlinks at every level."""
    with ExitStack() as stack:
        parent = _open_root(root, identity)
        stack.callback(os.close, parent)
        try:
            for part in parts[:-1]:
                parent = os.open(part, _DIRECTORY, dir_fd=parent)
                stack.callback(os.close, parent)
        except OSError as error:
            raise ValueError("The file is missing or outside the project.") from error
        yield parent


def _read(parent, name, limit):
    try:
        fd = os.open(name, _FILE, dir_fd=parent)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError("Select a regular, unlinked project file.")
            if info.st_size > limit:
                raise ValueError("The file is too large to preview.")
            data = source.read(limit + 1)
            if len(data) > limit:
                raise ValueError("The file is too large to preview.")
            if _identity(os.fstat(source.fileno())) != _identity(info):
                raise ConflictError("The file changed during preview. Reopen it.")
            return data, info
    except OSError as error:
        raise ValueError("The file is missing or outside the project.") from error


def _identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _revision(data):
    return hashlib.sha256(data).hexdigest()


def _text(data):
    try:
        value = data.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("This file is not UTF-8 text.") from error
    if "\0" in value:
        raise ValueError("This file is not plain text.")
    return value


def list_artifacts(root: Path, *, identity: tuple[int, int] | None = None):
    """List visible files without reading their contents or following links."""
    results = []
    scanned = 0

    def visit(directory, prefix, depth):
        nonlocal scanned
        with os.scandir(directory) as entries:
            for entry in entries:
                if scanned >= MAX_ENTRIES or len(results) >= MAX_ARTIFACTS:
                    return
                scanned += 1
                if not _visible(entry.name):
                    continue
                path = prefix + entry.name
                try:
                    if entry.is_dir(follow_symlinks=False) and depth < MAX_DEPTH:
                        child = os.open(entry.name, _DIRECTORY, dir_fd=directory)
                        try:
                            visit(child, path + "/", depth + 1)
                        finally:
                            os.close(child)
                        continue
                    kind = _kind(entry.name)
                    if kind and entry.is_file(follow_symlinks=False):
                        metadata = entry.stat(follow_symlinks=False)
                        limit = MAX_FILE if kind in {"image", "pdf"} else MAX_TEXT
                        if metadata.st_nlink == 1 and metadata.st_size <= limit:
                            results.append({"path": path, "kind": kind})
                except OSError:
                    continue

    with _parent(root, [""], identity) as directory:
        visit(directory, "", 0)
    _check_root(root, identity)
    return sorted(results, key=lambda item: item["path"])


def _mime(path, kind, data):
    if kind == "pdf" and data.startswith(b"%PDF-"):
        return "application/pdf"
    mime = _IMAGE_FORMATS.get(Path(path).suffix.lower())
    valid = {
        "image/png": data.startswith(b"\x89PNG\r\n\x1a\n"),
        "image/jpeg": data.startswith(b"\xff\xd8\xff"),
        "image/gif": data.startswith((b"GIF87a", b"GIF89a")),
        "image/webp": data.startswith(b"RIFF") and data[8:12] == b"WEBP",
    }
    if kind == "image" and valid.get(mime):
        return mime
    raise ValueError("The file content does not match its extension.")


def _git_marker(path):
    """Read small Git administrative pointers without following links."""
    fd = os.open(path, _FILE)
    with os.fdopen(fd, "rb") as pointer:
        info = os.fstat(pointer.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > 4096:
            raise ValueError("Unrecognized Git administrative pointer.")
        data = pointer.read(4097)
        if len(data) > 4096:
            raise ValueError("Unrecognized Git administrative pointer.")
        return data.decode("utf-8").rstrip("\r\n")


def _verified_git_dir(root):
    control = root / ".git"
    if not control.is_symlink() and control.is_dir():
        return control
    marker = _git_marker(control)
    if not marker.startswith("gitdir: "):
        return None
    linked = (root / marker.removeprefix("gitdir: ")).resolve(strict=True)
    if linked.parent.name != "worktrees" or linked.parent.parent.name != ".git":
        return None
    back_pointer = linked / _git_marker(linked / "gitdir")
    if back_pointer.resolve(strict=True) != control:
        return None
    if (linked / _git_marker(linked / "commondir")).resolve(strict=True) != linked.parent.parent:
        return None
    return linked


def _indexed_text(root, path):
    """Retrieve a bounded Git index blob without invoking diff drivers or filters."""
    try:
        root = Path(root).resolve(strict=True)
        git_dir = _verified_git_dir(root)
    except (OSError, RuntimeError, ValueError):
        return None
    if git_dir is None:
        return None
    env = {
        "PATH": os.defpath,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_NO_REPLACE_OBJECTS": "1",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_LITERAL_PATHSPECS": "1",
        "GIT_NO_LAZY_FETCH": "1",
        "GIT_DIR": str(git_dir),
        "GIT_WORK_TREE": str(root),
    }

    # The system Git launcher can take most of the budget on its first call.
    deadline = monotonic() + 6

    def git(*args):
        remaining = deadline - monotonic()
        if remaining <= 0:
            raise subprocess.TimeoutExpired("git", 0)
        return subprocess.run(
            ["git", "-c", "core.fsmonitor=false", "-C", root, *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=True,
            timeout=remaining,
        ).stdout

    try:
        index = git("ls-files", "--stage", "-z", "--", path).split(b"\0")
        if len(index) != 2 or not index[0]:
            return None
        mode, oid, stage = index[0].split(b"\t", 1)[0].split()
        if mode not in {b"100644", b"100755"} or stage != b"0":
            return None
        if len(oid) not in {40, 64} or any(c not in b"0123456789abcdef" for c in oid):
            return None
        blob_id = oid.decode("ascii")
        if int(git("cat-file", "-s", blob_id)) > MAX_TEXT:
            return None
        body = git("cat-file", "blob", blob_id)
        if len(body) <= MAX_TEXT:
            return _text(body)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    return None


def _diff(path, old, new):
    # Bound matching and rendering work for large line counts or repetitive input.
    old_lines = old.splitlines(keepends=True)
    new_lines = new.splitlines(keepends=True)
    if max(len(old_lines), len(new_lines)) > 2500:
        return "Diff unavailable for files over 2,500 lines."
    lines = difflib.unified_diff(old_lines, new_lines, fromfile=f"index/{path}", tofile=path)
    comparison = "".join(
        line if line.endswith("\n") else line + "\n\\ No newline at end of file\n"
        for line in lines
    )
    if len(comparison) > MAX_TEXT:
        return comparison[:MAX_TEXT] + "\n[diff truncated]\n"
    return comparison


def read_artifact(root: Path, path: str, *, identity: tuple[int, int] | None = None):
    parts, kind = _relative_parts(path)
    binary = kind in {"image", "pdf"}
    with _parent(root, parts, identity) as parent:
        data, info = _read(parent, parts[-1], MAX_FILE if binary else MAX_TEXT)
        _check_scope(root, parts, identity, parent, info)
    result = {"path": path, "kind": kind, "revision": _revision(data)}
    if binary:
        result["mime"] = _mime(path, kind, data)
        result["data"] = base64.b64encode(data).decode("ascii")
    else:
        result["text"] = _text(data)
        if kind != "diff":
            _check_root(root, identity)
            old = _indexed_text(root, path)
            if old is not None and old != result["text"]:
                result["diff"] = _diff(path, old, result["text"])
    _check_root(root, identity)
    return result


def _check_scope(root, parts, identity, parent, info):
    with _parent(root, parts, identity) as current_parent:
        try:
            current = os.stat(parts[-1], dir_fd=current_parent, follow_symlinks=False)
        except OSError as error:
            raise ConflictError("The file changed. Reopen it to compare.") from error
        if _identity(current) != _identity(info) or not os.path.samestat(
            os.fstat(current_parent), os.fstat(parent)
        ):
            raise ConflictError("The file changed. Reopen it to compare.")


def save_artifact(
    root: Path, path: str, text: str, revision: str, *, identity: tuple[int, int] | None = None
):
    """Replace a text file after comparing its preview revision with current content."""
    parts, kind = _relative_parts(path)
    if kind in {"image", "pdf"} or not isinstance(text, str) or "\0" in text:
        raise ValueError("Only plain text files can be saved in the workbench.")
    try:
        data = text.encode("utf-8")
    except UnicodeEncodeError as error:
        raise ValueError("The new content must be UTF-8 text.") from error
    if len(data) > MAX_TEXT:
        raise ValueError("The edited file is too large to save.")
    name = parts[-1]
    with _SAVE_LOCK, _parent(root, parts, identity) as parent:
        old, info = _read(parent, name, MAX_TEXT)
        _text(old)
        if revision != _revision(old):
            raise ConflictError("The file changed after preview. Reopen it to compare.")
        temporary = ".interleave-save-" + secrets.token_hex(12)
        try:
            fd = os.open(
                temporary,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
                dir_fd=parent,
            )
            with os.fdopen(fd, "wb") as target:
                target.write(data)
                target.flush()
                os.fchmod(target.fileno(), stat.S_IMODE(info.st_mode) & 0o777)
                os.fsync(target.fileno())
            _check_scope(root, parts, identity, parent, info)
            os.replace(temporary, name, src_dir_fd=parent, dst_dir_fd=parent)
        except OSError as error:
            raise ValueError("The file could not be saved.") from error
        finally:
            try:
                os.unlink(temporary, dir_fd=parent)
            except FileNotFoundError:
                pass
    return read_artifact(root, path, identity=identity)
