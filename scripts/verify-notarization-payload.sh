#!/bin/bash
set -euo pipefail

archive=$1
hash=$2
version=$3
output=$4

[[ "$hash" =~ ^[0-9a-f]{64}$ ]]
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
printf '%s  %s\n' "$hash" "$archive" | /usr/bin/shasum -a 256 -c -

# Do not extract links, invalid paths or unexpected code on the signing runner.
python3 -I - "$archive" "$version" <<'PY'
import plistlib
import re
import stat
import sys
from zipfile import ZipFile

resource = re.compile(
    r"Interleave\.app/Contents/(?:Info\.plist|MacOS/InterleaveMac|"
    r"_CodeSignature/CodeResources|Resources/(?:Interleave\.icns|update-interleave\.sh|"
    r"host/(?:bin/interleave|python-path|interleave/(?:[a-z_]+\.py|pdf_render\.swift|"
    r"static/[a-z_.-]+\.(?:css|html|js)))))"
)
contents = re.compile(r"Interleave\.app(?:/[a-zA-Z0-9_.-]+)*")
with ZipFile(sys.argv[1]) as archive:
    entries = archive.infolist()
    if len(entries) > 200 or sum(entry.file_size for entry in entries) > 64 * 1024 * 1024:
        raise SystemExit("The unsigned app archive is larger than expected.")
    names = set()
    for entry in entries:
        path = entry.filename.rstrip("/")
        mode = stat.S_IFMT(entry.external_attr >> 16)
        if (
            entry.orig_filename != entry.filename or not contents.fullmatch(path) or any(part in (".", "..") for part in path.split("/"))
            or path.lower() in names
            or mode != (stat.S_IFDIR if entry.is_dir() else stat.S_IFREG)
            or (not entry.is_dir() and not resource.fullmatch(path))
        ):
            raise SystemExit("The unsigned app archive contains an unexpected item.")
        names.add(path.lower())
    if archive.testzip() is not None:
        raise SystemExit("The unsigned app archive is damaged.")
    plist = plistlib.loads(archive.read("Interleave.app/Contents/Info.plist"))
    expected = {
        "CFBundleIdentifier": "com.github.ben-ranford.interleave",
        "CFBundleExecutable": "InterleaveMac",
        "CFBundleShortVersionString": sys.argv[2],
        "CFBundleVersion": sys.argv[2],
        "InterleaveBundledHost": True,
    }
    if any(plist.get(key) != value for key, value in expected.items()):
        raise SystemExit("The app's metadata does not match the release.")
    if tuple(map(int, sys.argv[2].split("."))) >= (1, 6, 0):
        helper = archive.getinfo("Interleave.app/Contents/Resources/update-interleave.sh")
        if helper.file_size < 1 or helper.external_attr >> 16 & 0o111:
            raise SystemExit("The app is missing its sealed update helper.")
    if archive.read("Interleave.app/Contents/Resources/host/python-path") != b"--homebrew-macos\n":
        raise SystemExit("The app does not use the portable Homebrew launcher.")
PY

mkdir "$output"
/usr/bin/ditto -x -k "$archive" "$output"
app="$output/Interleave.app"
archs=$(/usr/bin/lipo -archs "$app/Contents/MacOS/InterleaveMac")
[[ "$archs" == 'x86_64 arm64' || "$archs" == 'arm64 x86_64' ]]
/usr/bin/codesign --verify --deep --strict "$app"
