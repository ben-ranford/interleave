"""Report local harness setup without starting a project or provider process."""

import os
import re
import stat
import sys
import sysconfig
from pathlib import Path

from . import engines
from .herdr import default_endpoint


def _codex():
    profile = engines._codex_profile()
    if not engines.provider_executable("codex"):
        return "not_found", "Install the Codex command-line tool."
    if profile == "cli":
        return "detected", "Codex is installed. It uses your Codex CLI login when you start a task."
    if engines._codex_configured(profile):
        return "configured", "Codex has a local profile or API key. Interleave checks access when you start a task."
    return "needs_setup", "Set INTERLEAVE_CODEX_HOME to the full path of an existing folder."


def _claude():
    if not engines.provider_executable("claude"):
        return "not_found", "Install the Claude Code command-line tool."
    if engines._claude_configured(engines._claude_settings()):
        return "configured", "Claude Code has local settings. Interleave checks access when you start a task."
    return "needs_setup", "Configure the Anthropic key, key helper, or trusted settings file for this host."


def _grok():
    if engines._grok_capability()["available"]:
        return "configured", "Grok has an API key and model. Interleave checks access when you start a task."
    status = "needs_setup" if os.environ.get("XAI_API_KEY") or "INTERLEAVE_GROK_MODEL" in os.environ else "not_found"
    return status, "Set the xAI API key and select a supported Grok model."


def _read_metadata(path):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            return b""
        descriptor = os.open(path, flags)
        try:
            if stat.S_ISREG(os.fstat(descriptor).st_mode):
                return os.read(descriptor, 4096)
        finally:
            os.close(descriptor)
    except OSError:
        pass
    return b""


def _custom_python_sites(executable):
    configuration = (executable.parent / "pyvenv.cfg", executable.parent.parent / "pyvenv.cfg")
    config = next((path for path in configuration if path.exists() or path.is_symlink()), None)
    if config:
        # Check only this venv rather than guessing which base packages it can import.
        prefix = config.parent
        settings = _read_metadata(config)
        match = re.search(rb"^(?:version|version_info)[ \t]*=[ \t]*(3\.\d+)\.\d+", settings, re.MULTILINE)
        version = match[1].decode("ascii") if match else None
    else:
        executable = executable.resolve()
        prefix = executable.parent.parent
        match = re.fullmatch(r"python(3\.\d+)(?:\.exe)?", executable.name)
        version = match[1] if match else None
    if not version:
        return ()
    return (prefix / "lib" / f"python{version}" / "site-packages", prefix / "Lib" / "site-packages")


def _antigravity_versions(python):
    executable = Path(python)
    try:
        if executable == Path(sys.executable):
            paths = sysconfig.get_paths()
            sites = {Path(paths["purelib"]), Path(paths["platlib"])}
        else:
            sites = _custom_python_sites(executable)
        versions = set()
        for site in sites:
            for item in site.glob("google_antigravity-*.dist-info"):
                metadata = _read_metadata(item / "METADATA").split(b"\n\n", 1)[0]
                version = re.search(rb"^Version:[ \t]*([^\r\n]+)", metadata, re.MULTILINE)
                versions.add(version[1].strip().decode("ascii", errors="replace") if version else "")
        return versions
    except (OSError, RuntimeError):
        return set()


def _antigravity():
    selected_python = "INTERLEAVE_ANTIGRAVITY_PYTHON" in os.environ
    key_present = bool(os.environ.get("GEMINI_API_KEY"))
    python = engines._antigravity_python()
    if python is None:
        return "needs_setup", "Set INTERLEAVE_ANTIGRAVITY_PYTHON to the full path of a Python executable."
    versions = _antigravity_versions(python)
    if versions == {engines.SDK_VERSION}:
        if key_present:
            return "configured", "Interleave found the Antigravity SDK and Gemini API key. It checks access when you start a task."
        return "needs_setup", "The Antigravity SDK is installed. Set the Gemini API key on this host."
    status = "needs_setup" if selected_python or key_present or versions else "not_found"
    return status, f"Install the Antigravity SDK {engines.SDK_VERSION} and set the Gemini API key."


def _herdr():
    try:
        socket = default_endpoint(read_config=False)
        if socket.is_absolute():
            entry = socket.lstat()
            parent = socket.parent.stat()
            user = os.geteuid()
            if (stat.S_ISSOCK(entry.st_mode) and entry.st_uid == parent.st_uid == user
                    and not parent.st_mode & (stat.S_IWGRP | stat.S_IWOTH)):
                return "detected", "Herdr Core is running. Choose a Herdr engine when you start a task."
    except (OSError, ValueError):
        pass
    if engines.provider_executable("hc"):
        return "detected", "Herdr Core is installed. Choose a Herdr engine when you start a task."
    if os.environ.get("HC_SOCKET"):
        return "needs_setup", "Start Herdr Core and check its socket."
    return "not_found", "Install Herdr Core to use its terminals."


def discover_tools():
    tools = []
    for identifier, name, check in (
        ("codex", "Codex", _codex),
        ("claude", "Claude Code", _claude),
        ("grok", "Grok", _grok),
        ("antigravity", "Antigravity", _antigravity),
        ("herdr", "Herdr", _herdr),
    ):
        status, detail = check()
        tools.append({"id": identifier, "name": name, "status": status, "detail": detail})
    return {"tools": tools}
