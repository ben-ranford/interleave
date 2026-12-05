from hashlib import sha256
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "native/Resources/update-interleave.sh"
CASK = "ben-ranford/tap/interleave"
BUNDLE_ID = "com.github.ben-ranford.interleave"
CURRENT_VERSION = "1.6.0"
NEW_VERSION = "1.6.1"


@unittest.skipUnless(sys.platform == "darwin", "The updater uses macOS tools.")
class UpdateInstallTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="interleave update ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.app = self.root / "Interleave.app"
        self.write_bundle(self.app, CURRENT_VERSION)
        self.caskroom = self.root / "Caskroom"
        self.metadata = self.caskroom / "interleave/.metadata"
        self.metadata.mkdir(parents=True)
        self.receipt = self.metadata / "INSTALL_RECEIPT.json"
        self.receipt.write_text(json.dumps({"source": {"tap": "ben-ranford/tap", "version": CURRENT_VERSION}}))
        (self.metadata / "config.json").write_text(json.dumps({"explicit": {"appdir": str(self.root)}}))
        self.state = self.root / "updates/attempt"
        self.state.mkdir(parents=True)
        self.lock = self.state.parent / "updating"
        self.release = self.root / "release/Interleave.app"
        self.write_bundle(self.release, NEW_VERSION)
        self.archive = self.root / "cache.zip"
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", self.release, self.archive], check=True)
        self.digest = sha256(self.archive.read_bytes()).hexdigest()
        self.cask = self.root / "cask.json"
        self.write_cask(version=NEW_VERSION, digest=self.digest)
        self.brew = self.root / "brew"
        self.brew.write_text(
            f"#!{sys.executable}\n"
            "import json, pathlib, shutil, sys\n"
            "root = pathlib.Path(__file__).parent\n"
            "args = sys.argv[1:]\n"
            "with (root / 'calls').open('a') as log: log.write(json.dumps(args) + '\\n')\n"
            "if args == ['--caskroom']: print(root / 'Caskroom')\n"
            "elif args[0] == 'info': print((root / 'cask.json').read_text())\n"
            "elif args[0] == '--cache': print(root / 'cache.zip')\n"
            "elif args[0] in ['fetch', 'update']: pass\n"
            "elif args[0] == 'upgrade':\n"
            "    if (root / 'fail-install').exists(): sys.exit(42)\n"
            "    shutil.copytree(root / 'release/Interleave.app', root / 'Interleave.app', dirs_exist_ok=True)\n"
            "    receipt = root / 'Caskroom/interleave/.metadata/INSTALL_RECEIPT.json'\n"
            "    row = json.loads(receipt.read_text())\n"
            "    row['source']['version'] = '1.6.1'\n"
            "    receipt.write_text(json.dumps(row))\n"
            "else: sys.exit(2)\n"
        )
        self.brew.chmod(0o700)
        self.test_helpers = """
source "$1"
shift
bounded() {
    shift
    if [[ "${2:-}" == upgrade ]]; then
        printf 'The updater tried to run the package upgrade under a watchdog.\n' >&2
        return 143
    fi
    "$@"
}
bundle_team() { printf 'FIXTURE123\\n'; }
verify_app() {
    [[ "$3" == FIXTURE123 && "$(field CFBundleVersion "$1/Contents/Info.plist")" == "$2" ]]
}
interleave_is_closed() { [[ ! -e "$storage/../other-instance" ]]; }
open_app() { field CFBundleVersion "$app/Contents/Info.plist" > "$storage/reopened"; }
show_failure() { printf 'failed\\n' > "$storage/alert"; }
main "$@"
"""

    @staticmethod
    def write_bundle(path, version):
        plist = path / "Contents/Info.plist"
        plist.parent.mkdir(parents=True)
        plist.write_bytes(plistlib.dumps({
            "CFBundleIdentifier": BUNDLE_ID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": version,
        }))

    def write_cask(self, *, version, digest):
        self.cask.write_text(json.dumps({"casks": [{
            "full_token": CASK,
            "tap": "ben-ranford/tap",
            "installed": CURRENT_VERSION,
            "version": version,
            "url": f"https://github.com/ben-ranford/interleave/releases/download/v{version}/Interleave-{version}-macOS.zip",
            "sha256": digest,
            "artifacts": [{"app": ["Interleave.app"], "target": str(self.app)}],
        }]}))

    def run_helper(self, mode, *, publish_pid=True):
        arguments = [self.state, self.app, CURRENT_VERSION, NEW_VERSION, self.digest, self.brew]
        command = ["/bin/bash", "--noprofile", "--norc", "-c", self.test_helpers, "fixture", HELPER, mode, *arguments]
        if mode != "install":
            return subprocess.run(command, capture_output=True, timeout=25)
        self.lock.mkdir()
        with subprocess.Popen(["/bin/sleep", "20"]) as parent:
            command.append(str(parent.pid))
            with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as helper:
                if publish_pid:
                    temporary = self.lock / "pending-pid"
                    temporary.write_text(f"{helper.pid}\n")
                    temporary.replace(self.lock / "pid")
                parent.terminate()
                parent.wait(timeout=3)
                stdout, stderr = helper.communicate(timeout=25)
                return subprocess.CompletedProcess(command, helper.returncode, stdout, stderr)

    def assert_prepared(self):
        prepared = self.run_helper("prepare")
        self.assertEqual(prepared.returncode, 0, prepared.stderr.decode())
        self.assertTrue((self.state / "ready").is_file())

    def test_upgrades_only_interleave_without_a_watchdog_and_relaunches(self):
        self.assert_prepared()
        installed = self.run_helper("install")
        self.assertEqual(installed.returncode, 0, installed.stderr.decode())
        self.assertEqual((self.state.parent / "last-result").read_text(), "1.6.1\ninstalled\n")
        self.assertEqual((self.state.parent / "reopened").read_text().strip(), NEW_VERSION)
        self.assertFalse(self.lock.exists())
        calls = [json.loads(line) for line in (self.root / "calls").read_text().splitlines()]
        upgrades = [call for call in calls if call[0] == "upgrade"]
        self.assertEqual(upgrades, [["upgrade", "--cask", "--appdir", str(self.root), "--no-quit", "--require-sha", CASK]])

    def test_homebrew_failure_relaunches_previous_version(self):
        self.assert_prepared()
        (self.root / "fail-install").touch()
        installed = self.run_helper("install")
        self.assertEqual(installed.returncode, 0, installed.stderr.decode())
        self.assertEqual((self.state.parent / "last-result").read_text(), "1.6.1\ninstall\n")
        self.assertEqual((self.state.parent / "reopened").read_text().strip(), CURRENT_VERSION)

    def test_install_requires_published_helper_pid(self):
        self.assert_prepared()
        installed = self.run_helper("install", publish_pid=False)
        self.assertNotEqual(installed.returncode, 0)
        self.assertNotIn('"upgrade"', (self.root / "calls").read_text())
        self.assertFalse((self.state.parent / "last-result").exists())

    def test_other_instance_is_left_running(self):
        self.assert_prepared()
        (self.root / "other-instance").touch()
        installed = self.run_helper("install")
        self.assertNotEqual(installed.returncode, 0)
        self.assertEqual((self.state.parent / "last-result").read_text(), "1.6.1\nanotherInstance\n")
        self.assertFalse((self.state.parent / "reopened").exists())
        self.assertNotIn('"upgrade"', (self.root / "calls").read_text())

    def test_stale_tap_leaves_running_bundle_in_place(self):
        self.write_cask(version=CURRENT_VERSION, digest=self.digest)
        result = self.run_helper("prepare")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.state / "preparation").read_text().strip(), "tap")
        self.assertFalse((self.state / "ready").exists())

    def test_unmatched_download_cannot_be_prepared(self):
        self.archive.write_bytes(b"wrong archive")
        result = self.run_helper("prepare")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.state / "preparation").read_text().strip(), "download")
        self.assertFalse((self.state / "candidate").exists())

    def test_cask_receipt_target_must_match_the_running_app(self):
        (self.metadata / "config.json").write_text(json.dumps({"explicit": {"appdir": "/Applications"}}))
        result = self.run_helper("prepare")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.state / "preparation").read_text().strip(), "owner")

    def test_timed_out_command_returns_without_waiting_for_its_child(self):
        result = subprocess.run(
            ["/bin/bash", "-c", 'source "$1"; bounded 1 /bin/sleep 20', "fixture", HELPER],
            capture_output=True,
            timeout=6,
        )
        self.assertEqual(result.returncode, 143)
