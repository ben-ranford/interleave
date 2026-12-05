# Test and package Interleave

## Local checks

Run these checks from the source directory.

```sh
python3 -m unittest discover -s tests -v
python3 -m compileall -q interleave tests
node --check interleave/static/app.js
```

The Python suite uses temporary projects, protocol fixtures, and loopback HTTP. Run the Mac tests with `swift test --package-path native --disable-xctest --enable-swift-testing` using Swift 6 or later. The tests use the offline demo and do not need provider credentials. Windows CI checks the provider protocol.

The optional browser test uses Node.js, Playwright, and Chromium. With Playwright available, run `node tests/workbench-browser.mjs`. Set `PLAYWRIGHT_MODULE` to the absolute path of an external Playwright package entry point if it is outside this checkout. Set `CHROMIUM_PATH` to use an installed Chromium binary.

## Provider verification

The Codex CLI text profile returned the expected answer on a read-only synthetic task using the 1.3.0 candidate wheel. Codex App Server request handling and Claude Code streaming are covered by offline protocol fixtures. A previous live Claude run against a configured endpoint returned an error before the answer could be verified.

Grok and Antigravity streaming are covered by offline protocol tests. The Mac and browser workbenches were tested against an isolated Herdr Core 0.1.23 with a local project shell. Both connected, created and stopped a terminal, and disconnected. The Mac app opened an interactive attachment in Terminal. The browser displayed the command for attaching to the same socket.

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

Check that both archives contain `LICENSE`, `NOTICE`, the Python host, the Swift PDF helper, and the browser files. The source archive should also contain the Swift package, Mac build script, tests, and documentation. Check both archives for credentials, database files, private links, and local paths. Install the wheel in a fresh virtual environment and start the demo outside the checkout.

To generate an SPDX JSON software bill of materials, install the candidate wheel into an empty target and scan that target with Syft. This inventories the distributed Python package. It excludes the operator's external tools and environment.

```sh
release_target=$(mktemp -d)
python3 -m pip install --no-deps --target "$release_target" dist/*.whl
syft "dir:$release_target" -o spdx-json=dist/interleave.spdx.json
shasum -a 256 dist/interleave.spdx.json >> dist/SHA256SUMS
```

Record which engine operations passed offline fixtures and which passed live provider checks. If attaching a signature, verify it against the release maintainer's published identity. A checksum is an integrity check.

## Sign the macOS release

The macOS release ZIP contains a universal app for Apple silicon and Intel. The app uses Homebrew Python 3.13. Its Developer ID signature identifies the Apple Developer team that published it.

The maintainer sets five Actions secrets in the **macos-signing** GitHub environment. Restrict the environment to the **main** branch. Use GitHub-hosted macOS runners. Anyone who can change the signing workflow on that branch can change how it uses the credentials.

| Environment secret | What to store |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Base64 of the password-protected Developer ID Application identity exported from Keychain Access |
| `DEVELOPER_ID_P12_PASSWORD` | The password for that export |
| `NOTARY_KEY_P8_BASE64` | Base64 of the App Store Connect team API key downloaded from Apple |
| `NOTARY_KEY_ID` | The Key ID shown for that key |
| `NOTARY_ISSUER_ID` | The Issuer ID shown on the Team Keys page |

To replace a credential, use `gh secret set NAME --repo ben-ranford/interleave --env macos-signing` in your terminal. For a file secret, pipe the output of `base64 -i /path/to/file` into that command. For a password or identifier, use the interactive prompt. Store the original files and the export password in your credential vault. [Apple Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) · [App Store Connect team keys](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/)

For a new release, tag the reviewed commit on `main` and prepare the GitHub release as a draft. Start **Sign and notarize macOS release** on `main` with the version tag. The job signs the app with hardened runtime and a timestamp, submits it to Apple, staples the ticket, and verifies the app. The resulting ZIP and checksum belong to the release. Publish the draft after checking the release assets. If Apple rejects the submission, keep the draft and fix the reported issue before distribution. [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/)

## Verify the Homebrew release

For a notarized release, pin the macOS cask to the SHA-256 of the stapled ZIP. Install its app directly in Applications so the signature and ticket survive installation. On Linux, pin the GitHub source archive and install the command-line host and browser workbench.

```sh
brew install ben-ranford/tap/interleave
interleave --version
```

On Mac, open `/Applications/Interleave.app` in Finder. Start the Juniper demo, answer a question in the Inbox, and check the matching receipt. Start another run and leave its approval pending. Return to the original request, record a decision, then confirm the settled request remains in Inbox history. Resize the window with an inspector open and check the Board columns and action labels. On Linux, run `interleave --demo` and open the browser workbench.

Check an upgrade separately. With the previous release, use a disposable state directory to save a conversation, a decision receipt, a queued follow-up, and a draft. Quit the host before upgrading. Run the upgraded host against the same directory, check that those records survive, and verify the follow-up stays queued. See [Back up and restore a project database](operations.md#back-up-and-restore-a-project-database) for a stopped-host restore drill.

For the in-app upgrade, start from a signed Homebrew install with **Check for Updates…** in its menu. Use a disposable project. Confirm the offer shows the expected version, choose **Later**, then reopen it from **Settings → Updates**. With a project open, confirm that **Update and Relaunch** is unavailable and the offer explains why. Save your work, close the project and choose **Update and Relaunch**. Check the version in Settings and run `interleave --version`. Both should show the new version. Run `xcrun stapler validate /Applications/Interleave.app` and `spctl --assess --type execute /Applications/Interleave.app` on the installed app.

The in-app installer uses the published Mac ZIP and the version pinned in the Homebrew tap. Publish the signed ZIP and update the tap before testing the install. Check the ZIP download path separately in a copy of Interleave outside Applications.
