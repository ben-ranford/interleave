"""Tests for project-scoped previews, revisions and edits."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from interleave.artifacts import (
    MAX_TEXT,
    ConflictError,
    ProjectChangedError,
    list_artifacts,
    read_artifact,
    save_artifact,
)


class ArtifactTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name) / "project"
        self.root.mkdir()
        self.source = self.root / "notes.md"
        self.source.write_text("# Initial text\n", encoding="utf-8")

    def test_preview_and_revision_checked_save(self):
        preview = read_artifact(self.root, "notes.md")
        self.assertEqual(preview["kind"], "markdown")
        self.assertEqual(preview["text"], "# Initial text\n")
        saved = save_artifact(self.root, "notes.md", "# Edited\n", preview["revision"])
        self.assertEqual(self.source.read_text(), "# Edited\n")
        self.assertNotEqual(saved["revision"], preview["revision"])
        with self.assertRaises(ConflictError):
            save_artifact(self.root, "notes.md", "Stale\n", preview["revision"])
        self.assertEqual(self.source.read_text(), "# Edited\n")
        self.assertEqual(list(self.root.glob(".interleave-save-*")), [])

    def test_trusted_identity_rejects_replacement_directory(self):
        original = self.root.stat()
        identity = (original.st_dev, original.st_ino)
        preview = read_artifact(self.root, "notes.md", identity=identity)
        self.root.rename(self.root.parent / "original")
        self.root.mkdir()
        self.source.write_text("replacement")
        with self.assertRaises(ProjectChangedError):
            list_artifacts(self.root, identity=identity)
        with self.assertRaises(ProjectChangedError):
            read_artifact(self.root, "notes.md", identity=identity)
        with self.assertRaises(ProjectChangedError):
            save_artifact(self.root, "notes.md", "changed", preview["revision"], identity=identity)
        self.assertEqual(self.source.read_text(), "replacement")

    def test_preview_excludes_hidden_unsupported_and_missing_files(self):
        (self.root / ".env").write_text("synthetic")
        (self.root / "credentials.json").write_text("{}")
        (self.root / "example.svg").write_text("<svg/>")
        (self.root / "huge.txt").write_bytes(b"x" * (MAX_TEXT + 1))
        (self.root / ".git").mkdir()
        (self.root / ".git" / "config.txt").write_text("synthetic")
        self.assertEqual(list_artifacts(self.root), [{"path": "notes.md", "kind": "markdown"}])
        for path in (
            ".env", "credentials.json", "example.svg", "huge.txt",
            ".git/config.txt", "missing.txt", "bad\0.txt", "windows\\example.txt",
        ):
            with self.subTest(path=path), self.assertRaises(ValueError):
                read_artifact(self.root, path)

    def test_reject_traversal_symlinks_hardlinks_and_special_files(self):
        outside = self.root.parent / "outside"
        outside.mkdir()
        (outside / "target.txt").write_text("outside")
        (self.root / "outside").symlink_to(outside)
        (self.root / "linked.txt").symlink_to(outside / "target.txt")
        os.link(outside / "target.txt", self.root / "hard.txt")
        os.mkfifo(self.root / "fifo.txt")
        for path in ("../outside/target.txt", "outside/target.txt", "linked.txt", "hard.txt",
                     str(outside / "target.txt"), "fifo.txt"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                read_artifact(self.root, path)
            with self.assertRaises(ValueError):
                save_artifact(self.root, path, "replacement", "unknown")
        self.assertEqual((outside / "target.txt").read_text(), "outside")

    def test_media_mime_is_validated_and_html_is_source(self):
        cases = [
            ("image.png", "image/png", b"\x89PNG\r\n\x1a\n" + b"header"),
            ("report.pdf", "application/pdf", b"%PDF-1.4\n"),
        ]
        for name, mime, content in cases:
            (self.root / name).write_bytes(content)
            artifact = read_artifact(self.root, name)
            self.assertEqual(artifact["mime"], mime)
            self.assertNotIn("text", artifact)
        (self.root / "invalid.png").write_bytes(b"<html>")
        with self.assertRaises(ValueError):
            read_artifact(self.root, "invalid.png")
        (self.root / "source.html").write_text("<p>Hello</p>")
        preview = read_artifact(self.root, "source.html")
        self.assertEqual(preview["kind"], "html")
        self.assertEqual(preview["text"], "<p>Hello</p>")
        self.assertNotIn("data", preview)

    @unittest.skipUnless(shutil.which("git"), "Git is needed for index diff tests")
    def test_index_content_supplies_the_unified_diff(self):
        subprocess.run(["git", "init", "-q", self.root], check=True)
        subprocess.run(["git", "-C", self.root, "add", "--", "notes.md"], check=True)
        self.source.write_text("# Changed in the working copy\n")
        result = read_artifact(self.root, "notes.md")
        self.assertIn("-# Initial text", result["diff"])
        self.assertIn("+# Changed in the working copy", result["diff"])


    def test_index_commands_share_one_deadline(self):
        (self.root / ".git").mkdir()
        index = b"100644 " + b"a" * 40 + b" 0\tnotes.md\0"
        self.source.write_text("# Changed in the working copy\n")
        responses = [
            subprocess.CompletedProcess("git", 0, index),
            subprocess.CompletedProcess("git", 0, b"15"),
            subprocess.CompletedProcess("git", 0, b"# Initial text\n"),
        ]
        with patch("interleave.artifacts.monotonic", side_effect=[0, 0, 3, 4]), patch(
            "interleave.artifacts.subprocess.run", side_effect=responses
        ) as git:
            self.assertIn("-# Initial text", read_artifact(self.root, "notes.md")["diff"])
            self.assertEqual([call.kwargs["timeout"] for call in git.call_args_list], [6, 3, 2])
        with patch("interleave.artifacts.monotonic", side_effect=[0, 0, 6]), patch(
            "interleave.artifacts.subprocess.run", side_effect=responses[:1]
        ) as git:
            self.assertNotIn("diff", read_artifact(self.root, "notes.md"))
            self.assertEqual(git.call_count, 1)

    @unittest.skipUnless(shutil.which("git"), "Git is needed for linked worktree tests")
    def test_rejects_unrelated_git_metadata_but_supports_linked_worktrees(self):
        git = ["git", "-C", str(self.root)]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "--", "notes.md"], check=True)
        subprocess.run(
            [*git, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "commit.gpgsign=false", "commit", "-qm", "Create fixture"],
            check=True,
        )
        linked = self.root.parent / "linked"
        subprocess.run([*git, "worktree", "add", "--detach", "-q", linked], check=True)
        (linked / "notes.md").write_text("A tracked change")
        diff = read_artifact(linked, "notes.md")["diff"]
        self.assertIn("-# Initial text", diff)
        self.assertIn("+A tracked change\n\\ No newline at end of file", diff)
        unrelated = self.root.parent / "unrelated"
        unrelated.mkdir()
        (unrelated / "notes.md").write_text("Unrelated contents")
        (unrelated / ".git").write_text((linked / ".git").read_text())
        self.assertNotIn("diff", read_artifact(unrelated, "notes.md"))


if __name__ == "__main__":
    unittest.main()
