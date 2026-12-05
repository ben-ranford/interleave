import base64
import hashlib
import importlib.util
from pathlib import Path
import unittest


script = Path(__file__).resolve().parents[1] / "scripts" / "notarization-release.py"
spec = importlib.util.spec_from_file_location("notarization_release", script)
release_policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release_policy)


class NotarizationReleaseTests(unittest.TestCase):
    def setUp(self):
        self.commit = "a" * 40
        self.main = "b" * 40
        self.tag = "v1.5.1"
        self.release = {"id": 17, "tag_name": self.tag, "draft": True, "prerelease": False, "assets": []}
        self.routes = {
            "": {"default_branch": "main"},
            "/releases?per_page=100&page=1": [self.release],
            f"/git/ref/tags/{self.tag}": {"object": {"type": "tag", "sha": "c" * 40}},
            f"/git/tags/{'c' * 40}": {"object": {"type": "commit", "sha": self.commit}},
            f"/compare/{self.commit}...{self.main}": {
                "status": "ahead", "merge_base_commit": {"sha": self.commit},
            },
            f"/contents/interleave/__init__.py?ref={self.commit}": {
                "type": "file", "encoding": "base64", "size": 21,
                "content": base64.b64encode(b'__version__ = "1.5.1"\n').decode(),
            },
        }

    def resolve(self, ref="refs/heads/main"):
        return release_policy.resolve(
            "owner/interleave", "workflow_dispatch", {}, self.main, ref, self.tag,
            fetch=lambda repo, path: self.routes[path],
        )

    def test_draft_and_annotated_tag(self):
        result = self.resolve()
        self.assertEqual(result["commit"], self.commit)
        self.assertEqual(result["release_id"], 17)
        self.assertEqual(result["already_uploaded"], "false")

    def test_sign_job_rechecks_source_without_access_to_draft(self):
        del self.routes["/releases?per_page=100&page=1"]
        result = release_policy.resolve(
            "owner/interleave", "workflow_dispatch", {}, self.main, "refs/heads/main", self.tag,
            fetch=lambda repo, path: self.routes[path], source_only=True,
        )
        self.assertEqual(result, {"tag": self.tag, "version": "1.5.1", "commit": self.commit})

    def test_reject_untrusted_ref_commit_and_version(self):
        with self.assertRaises(ValueError):
            self.resolve(ref="refs/heads/work")
        comparison = self.routes[f"/compare/{self.commit}...{self.main}"]
        comparison["status"] = "diverged"
        with self.assertRaises(ValueError):
            self.resolve()
        comparison["status"] = "ahead"
        self.routes[f"/contents/interleave/__init__.py?ref={self.commit}"]["content"] = (
            base64.b64encode(b'__version__ = "1.5.0"\n').decode()
        )
        with self.assertRaises(ValueError):
            self.resolve()

    def test_published_immutable_release_requires_matching_assets(self):
        self.release.update(draft=False, published_at="2026-12-01T00:00:00Z", immutable=True)
        with self.assertRaises(ValueError):
            self.resolve()
        name = "Interleave-1.5.1-macOS.zip"
        digest = hashlib.sha256(b"macOS app archive").hexdigest()
        checksum = hashlib.sha256(f"{digest}  {name}\n".encode()).hexdigest()
        self.release["assets"] = [
            {"name": name, "state": "uploaded", "digest": "sha256:" + digest},
            {"name": name + ".sha256", "state": "uploaded", "digest": "sha256:" + checksum},
        ]
        self.assertEqual(self.resolve()["already_uploaded"], "true")
        self.release["assets"][1]["digest"] = "sha256:" + "0" * 64
        with self.assertRaises(ValueError):
            self.resolve()

    def test_untrusted_signal_is_rejected_before_reading_release(self):
        with self.assertRaises(ValueError):
            release_policy.resolve(
                "owner/interleave", "workflow_run", {"workflow_run": {"event": "pull_request"}},
                self.main, "refs/heads/main", "", fetch=lambda repo, path: self.routes[path],
            )
