import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

from interleave import discovery, engines


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def executable(self, parent, name):
        parent.mkdir(parents=True, exist_ok=True)
        executable = parent / name
        executable.write_text("#!/bin/sh\ntouch " + str(self.root / "provider-started") + "\n")
        executable.chmod(0o700)
        return executable

    def test_cli_reports_setup_without_starting_project_or_provider(self):
        directory = self.root / "bin"
        codex = self.executable(directory, "codex")
        python = self.executable(directory, f"python{sys.version_info.major}.{sys.version_info.minor}")
        arm = self.root / "lib" / f"python{sys.version_info.major}.{sys.version_info.minor}" / "site-packages"
        info = arm / f"google_antigravity-{engines.SDK_VERSION}.dist-info"
        info.mkdir(parents=True)
        (info / "METADATA").write_text(f"Name: google-antigravity\nVersion: {engines.SDK_VERSION}\n")
        state = self.root / "pristine-state"
        key = "synthetic-key-must-stay-local"
        env = {
            **os.environ,
            "PATH": str(directory),
            "PYTHONPATH": str(Path(__file__).resolve().parents[1]),
            "XDG_STATE_HOME": str(state),
            "XAI_API_KEY": key,
            "INTERLEAVE_GROK_MODEL": "grok-synthetic-model",
            "GEMINI_API_KEY": key,
            "INTERLEAVE_ANTIGRAVITY_PYTHON": str(python),
        }
        env.pop("INTERLEAVE_CODEX_HOME", None)
        env.pop("OPENAI_API_KEY", None)
        report = subprocess.run(
            [sys.executable, "-m", "interleave", "--discover"], cwd=self.root,
            env=env, capture_output=True, check=True, text=True, timeout=10,
        )
        tools = json.loads(report.stdout)["tools"]
        self.assertEqual([item["id"] for item in tools], ["codex", "claude", "grok", "antigravity", "herdr"])
        self.assertTrue(all(set(item) == {"id", "name", "status", "detail"} for item in tools))
        if os.name == "posix":
            self.assertEqual(tools[0]["status"], "detected")
        self.assertEqual([item["status"] for item in tools[2:4]], ["configured", "configured"])
        self.assertNotIn(str(codex.parent), report.stdout)
        self.assertNotIn(key, report.stdout)
        self.assertNotIn(env["INTERLEAVE_GROK_MODEL"], report.stdout)
        self.assertEqual(report.stderr, "")
        self.assertFalse(state.exists())
        self.assertFalse((self.root / "provider-started").exists())

    @unittest.skipUnless(os.name == "posix", "Finder-style executable lookup uses Unix install locations")
    def test_discovery_and_managed_run_share_finder_path_lookup(self):
        home = self.root / "home"
        executable = self.executable(home / ".local" / "bin", "codex")
        with (
            patch.dict(os.environ, {"PATH": ""}, clear=True),
            patch.object(Path, "home", return_value=home),
            patch.object(engines, "_codex_cli") as run,
        ):
            # Fixed system fallbacks may contain Codex on a developer Mac. Keep this
            # assertion focused on the user's .local/bin fallback.
            with patch.object(
                engines.shutil, "which", side_effect=lambda name, path: next(
                    (str(candidate) for directory in path.split(os.pathsep)
                     if (candidate := Path(directory) / name).parent == executable.parent and candidate.is_file()),
                    None,
                ),
            ):
                self.assertIn(str(executable.parent), engines._provider_path().split(os.pathsep))
                self.assertEqual(discovery._codex()[0], "detected")
                self.assertTrue(engines.capabilities()[0]["available"])
                engines.run_engine("codex", self.root, "a task", lambda *_: None, threading.Event())
        self.assertEqual(run.call_args.args[0], str(executable))
        self.assertFalse((self.root / "provider-started").exists())

    @unittest.skipUnless(os.name == "posix", "The venv has a symlink to its base Python")
    def test_antigravity_ignores_metadata_in_base_interpreter_and_other_python_versions(self):
        base_python = self.executable(self.root / "base" / "bin", "python3.11")
        venv = self.root / "venv"
        (venv / "bin").mkdir(parents=True)
        python = venv / "bin" / "python"
        python.symlink_to(base_python)
        (venv / "pyvenv.cfg").write_text("version = 3.11.9\ninclude-system-site-packages = false\n")

        def install(prefix, version):
            site_packages = prefix / "lib" / f"python{version}" / "site-packages"
            package = site_packages / f"google_antigravity-{engines.SDK_VERSION}.dist-info"
            package.mkdir(parents=True)
            (package / "METADATA").write_text(f"Name: google-antigravity\nVersion: {engines.SDK_VERSION}\n")

        install(self.root / "base", "3.11")
        install(venv, "3.12")
        with patch.dict(os.environ, {"GEMINI_API_KEY": "synthetic", "INTERLEAVE_ANTIGRAVITY_PYTHON": str(python)}):
            self.assertEqual(discovery._antigravity()[0], "needs_setup")
            install(venv, "3.11")
            self.assertEqual(discovery._antigravity()[0], "configured")
        self.assertFalse((self.root / "provider-started").exists())

    def test_missing_requirements_are_distinct_from_absent_tools(self):
        found = {"codex": "/fake/codex", "claude": "/fake/claude"}
        with (
            patch.dict(os.environ, {
                "INTERLEAVE_CODEX_HOME": str(self.root / "missing-profile"),
                "INTERLEAVE_GROK_MODEL": "invalid-model",
                "INTERLEAVE_ANTIGRAVITY_PYTHON": "relative-python",
                "HC_SOCKET": str(self.root / "missing-socket"),
            }, clear=True),
            patch.object(engines, "provider_executable", side_effect=found.get),
        ):
            self.assertEqual(
                [row["status"] for row in discovery.discover_tools()["tools"]],
                ["needs_setup"] * 5,
            )
        with (
            patch.dict(os.environ, {}, clear=True),
            patch.object(engines, "provider_executable", return_value=None),
            patch.object(discovery, "_antigravity_versions", return_value=set()),
            patch.object(discovery, "default_endpoint", return_value=self.root / "missing-socket"),
        ):
            self.assertEqual(
                [row["status"] for row in discovery.discover_tools()["tools"]],
                ["not_found"] * 5,
            )


if __name__ == "__main__":
    unittest.main()
