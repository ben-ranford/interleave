"""Tests for bounded, inactive PDF previews."""

import base64
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from interleave.host import CommandError, Workbench
from interleave.pdf_preview import (
    MAX_PDF_BYTES,
    MAX_PDF_PAGE,
    MAX_PNG_EDGE,
    _read_output,
    pdf_preview_fields,
)


def synthetic_pdf(width=300):
    red = b"1 0 0 rg 20 20 260 140 re f\n"
    blue = b"0 0 1 rg 20 20 260 140 re f\n"

    def stream(paint):
        return b"<</Length %d>>\nstream\n" % len(paint) + paint + b"endstream"

    objects = [
        b"<</Type/Catalog/Pages 2 0 R>>",
        b"<</Type/Pages/Count 2/Kids[3 0 R 4 0 R]>>",
        b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 %d 180]/Resources<<>>/Contents 5 0 R>>" % width,
        b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 180 300]/Resources<<>>/Contents 6 0 R>>",
        stream(red),
        stream(blue),
    ]
    pdf = bytearray(b"%PDF-1.4\n")
    offsets = []
    for index, part in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf.extend(b"%d 0 obj\n" % index + part + b"\nendobj\n")
    start = len(pdf)
    object_count = len(objects) + 1
    pdf.extend(b"xref\n0 %d\n0000000000 65535 f \n" % object_count)
    for offset in offsets:
        pdf.extend(b"%010d 00000 n \n" % offset)
    pdf.extend(b"trailer\n<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % (object_count, start))
    return bytes(pdf)


def mac_renderer_available():
    if sys.platform != "darwin" or not Path("/usr/bin/sandbox-exec").is_file():
        return False
    return subprocess.run(
        ["/usr/bin/xcode-select", "-p"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False, timeout=3,
    ).returncode == 0


class PdfPreviewTests(unittest.TestCase):
    def test_rejects_invalid_content_oversize_and_invalid_page_before_launch(self):
        with patch("interleave.pdf_preview._mac_renderer") as renderer:
            self.assertIn("PDF header", pdf_preview_fields(b"invalid", 1)["preview_detail"])
            oversized = b"%PDF-" + b"x" * MAX_PDF_BYTES
            self.assertIn("2 MiB", pdf_preview_fields(oversized, 1)["preview_detail"])
            for page in (False, 0, -1, "3", MAX_PDF_PAGE + 1):
                with self.subTest(page=page), self.assertRaises(ValueError):
                    pdf_preview_fields(synthetic_pdf(), page)
            renderer.assert_not_called()

    def test_renderer_output_cannot_redirect_the_host_to_another_file(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            source = root / "outside-output.txt"
            source.write_text("synthetic")
            redirected = root / "preview.png"
            redirected.symlink_to(source)
            with self.assertRaises(OSError):
                _read_output(redirected, 20)

    def test_unavailable_renderer_preserves_download_without_png(self):
        pdf = synthetic_pdf()
        with tempfile.TemporaryDirectory() as scratch:
            project = Path(scratch) / "project"
            project.mkdir()
            (project / "report.pdf").write_bytes(pdf)
            root = Path(scratch)
            host = Workbench(project, root / "host.sqlite", offline=True)
            self.addCleanup(host.close)
            with patch("interleave.pdf_preview._mac_renderer", return_value=None):
                result = host.command({"action": "artifact_read", "path": "report.pdf", "page": 1})
            self.assertEqual(base64.b64decode(result["data"]), pdf)
            self.assertIn("preview_detail", result)
            self.assertNotIn("preview", result)
            with self.assertRaises(CommandError):
                host.command({"action": "artifact_read", "path": "report.pdf", "page": True})
            host.close()

    @unittest.skipUnless(mac_renderer_available(), "requires macOS sandbox and Xcode Command Line Tools")
    def test_sandboxed_renderer_outputs_png_for_the_selected_page(self):
        pdf = synthetic_pdf()
        first = pdf_preview_fields(pdf, 1)
        second = pdf_preview_fields(pdf, 2)
        self.assertEqual(first.get("preview_mime"), "image/png", first)
        self.assertEqual(second.get("preview_page"), 2, second)
        self.assertEqual(second["preview_pages"], 2)
        first_png = base64.b64decode(first["preview"])
        second_png = base64.b64decode(second["preview"])
        self.assertNotEqual(first_png, second_png)
        self.assertEqual(first_png[:8], b"\x89PNG\r\n\x1a\n")
        self.assertTrue(all(0 < size <= MAX_PNG_EDGE for size in struct.unpack(">II", second_png[16:24])))
        missing = pdf_preview_fields(pdf, 3)
        self.assertEqual(missing["preview_pages"], 2)
        self.assertNotIn("preview", missing)
        malformed = pdf_preview_fields(b"%PDF-1.4\nmalformed", 1)
        self.assertIn("preview_detail", malformed)
        self.assertNotIn("preview", malformed)
        self.assertNotIn("preview", pdf_preview_fields(synthetic_pdf(width=100_000), 1))


if __name__ == "__main__":
    unittest.main()
