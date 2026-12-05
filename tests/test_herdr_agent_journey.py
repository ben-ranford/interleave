"""Run a board task through a real, isolated Herdr Core and a local test agent."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

from interleave.host import Workbench, CommandError


# A terminal application with no provider account. It reports readiness the
# same way Herdr-aware agents do and saves its input in the selected folder.
AGENT = r"""
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc < 2) return 1;
    FILE *file = fopen("initial-task.txt", "w");
    if (!file) return 2;
    fputs(argv[argc - 1], file);
    fclose(file);
    puts("Agent ready for a follow-up.");
    fputs("\033]7501;state=idle\033\\", stdout);
    fflush(stdout);
    char line[512];
    if (!fgets(line, sizeof(line), stdin)) return 3;
    file = fopen("reply.txt", "w");
    if (!file) return 4;
    fputs(line, file);
    fclose(file);
    puts("Reply received.");
    fflush(stdout);
    return 0;
}
"""


@unittest.skipUnless(os.name == "posix" and shutil.which("hc") and shutil.which("cc"),
                     "requires local Herdr Core and a C compiler")
class HerdrTaskJourney(unittest.TestCase):
    def wait_for(self, predicate):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(0.1)
        self.fail("Timed out waiting for the Herdr task")

    def test_board_task_survives_host_restart_and_receives_one_reply(self):
        hc = shutil.which("hc")
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ilh-") as temp:
            root = Path(temp).resolve()
            folder = root / "project"
            tools = root / "bin"
            for directory in (folder, tools, root / "home", root / "config", root / "runtime", root / "state"):
                directory.mkdir(mode=0o700)
            (tools / "hc").symlink_to(hc)
            src = tools / "agent.c"
            src.write_text(AGENT)
            subprocess.run(["cc", str(src), "-o", str(tools / "codex")], check=True, timeout=30)
            env = {
                "PATH": f"{tools}:/usr/bin:/bin", "HOME": str(root / "home"),
                "HC_SESSION": "qa", "HC_SOCKET": str(root / "core.sock"),
                "XDG_RUNTIME_DIR": str(root / "runtime"), "XDG_CONFIG_HOME": str(root / "config"),
                "XDG_STATE_HOME": str(root / "state"), "SHELL": "/bin/sh", "LANG": "C",
            }
            def command(host, action, **fields):
                return host.command(dict(action=action, op_id=uuid4().hex, **fields))

            with patch.dict(os.environ, env, clear=True):
                subprocess.run([hc, "server", "start"], check=True, capture_output=True, timeout=10)
                try:
                    prompt = "Update the example; keep $(literal) as typed."
                    with Workbench(folder, root / "first.db") as first:
                        route = next(row for row in first.state()["engines"] if row["id"] == "herdr-codex")
                        self.assertTrue(route["available"], route["detail"])
                        task = command(first, "start", engine=route["id"], expected_account=route["account"], text=prompt)
                        run_id = task["run_id"]
                        self.wait_for(lambda: (folder / "initial-task.txt").exists())
                        self.assertEqual((folder / "initial-task.txt").read_text(), prompt)
                    with Workbench(folder, root / "other.db") as other:
                        self.assertEqual(other.state()["herdr_agent_tasks"], [])
                        with self.assertRaises(CommandError):
                            command(other, "herdr_agent_reply", run_id=run_id, text="Wrong project")
                    with Workbench(folder, root / "first.db") as restored:
                        def ready():
                            return next((row for row in restored.state()["herdr_agent_tasks"]
                                         if row["run_id"] == run_id and row["can_reply"]), None)
                        session = self.wait_for(ready)
                        self.assertEqual(command(restored, "herdr_agent_attachment", run_id=run_id)["terminal"],
                                         session["terminal"])
                        output = command(restored, "herdr_agent_output", run_id=run_id)
                        self.assertIn("Agent ready", output["text"])
                        fields = dict(action="herdr_agent_reply", op_id=uuid4().hex, run_id=run_id, text="Please finish.")
                        result = restored.command(fields)
                        self.assertEqual(restored.command(fields), result)
                        self.wait_for(lambda: (folder / "reply.txt").exists())
                        self.assertEqual((folder / "reply.txt").read_text().strip(), "Please finish.")
                        self.wait_for(lambda: any(row["id"] == run_id and row["status"] == "ended"
                                                  for row in restored.state()["runs"]))
                finally:
                    subprocess.run([hc, "server", "stop"], capture_output=True, timeout=10)
