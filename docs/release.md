# Test and package Interleave

## Local checks

Run from the source directory:

```sh
python3 -m unittest discover -s tests -v
python3 -m compileall -q interleave tests
node --check interleave/static/app.js
```

The Python suite uses temporary projects, protocol fixtures, and loopback HTTP. No provider credentials are required. Windows CI runs only the provider protocol contract suite. Interleave desktop operation is scoped to macOS and Linux.

The optional browser test uses Node.js, Playwright, and Chromium. With Playwright available, run `node tests/workbench-browser.mjs`. Set `PLAYWRIGHT_MODULE` to the absolute path of an external Playwright package entry point if it is outside this checkout. Set `CHROMIUM_PATH` to use an installed Chromium binary.

## Provider verification

The Codex CLI text profile returned the expected answer on a read-only synthetic task. Codex App Server request handling is covered by offline protocol fixtures. Claude Code streaming is also covered by offline fixtures. A live Claude run against a configured endpoint returned an error before the answer could be verified.

Grok and Antigravity streaming are covered by offline protocol tests. Herdr observation was verified with an isolated Herdr Core 0.1.23 session and synthetic terminal status. The workbench displayed the live status and cleared it when the terminal finished.

## Source and dependency provenance

Interleave's code, interface assets, and demo data originate in this repository and use SPDX license identifier `Apache-2.0`. Python, Git, browsers, provider CLIs, and development tools are installed separately under their respective terms. The distribution bundles no third-party runtime packages, downloaded artwork, fonts, or provider binaries.

The provider adapters use public interfaces. See the [Codex App Server documentation](https://learn.chatgpt.com/docs/app-server) and the [Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference).

## Build a candidate

Build from a clean checkout of the intended commit using the PyPA `build` frontend. Record the source commit and tool versions alongside the artifacts.

```sh
python3 -m build
shasum -a 256 dist/*.tar.gz dist/*.whl > dist/SHA256SUMS
shasum -a 256 -c dist/SHA256SUMS
```

Inspect the source archive and wheel. Both must contain `LICENSE`, `NOTICE`, Python source, the Swift PDF helper, and the three static workbench files. Check that the source archive also contains the tests and documentation. Check both archives for secrets, database files, private links, and local paths. Install the wheel in a fresh virtual environment and run `interleave --demo` from outside the checkout.

To generate an SPDX JSON software bill of materials, install the candidate wheel into an empty target and scan that target with Syft. This inventories the distributed Python package. It excludes the operator's external tools and environment.

```sh
release_target=$(mktemp -d)
python3 -m pip install --no-deps --target "$release_target" dist/*.whl
syft "dir:$release_target" -o spdx-json=dist/interleave.spdx.json
shasum -a 256 dist/interleave.spdx.json >> dist/SHA256SUMS
```

Record which engine operations passed offline fixtures and which passed live provider checks. If attaching a signature, verify it against the release maintainer's published identity. A checksum is an integrity check.

## Verify the Homebrew release

The tap formula builds from the versioned GitHub source archive. Its SHA-256 must match a fresh download of the published tag. The formula stages a checksum-pinned setuptools wheel for the build and installs the Interleave wheel into a separate runtime environment.

```sh
brew install --build-from-source ben-ranford/tap/interleave
brew test ben-ranford/tap/interleave
interleave --version
```
