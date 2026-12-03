# Interleave

Interleave is a local workbench for agent runs. Answer questions and review approvals in the Inbox. Use the Board to check run status, then open a run to see its conversation, files, and follow-ups.

## Install

Use Homebrew on Mac or Linux.

```sh
brew install ben-ranford/tap/interleave
```

If Homebrew asks you to trust the formula, run `brew trust --formula ben-ranford/tap/interleave` and repeat the install. On Mac, Homebrew builds the app with Xcode or the Command Line Tools. The app requires macOS 14 or later.

- **Mac:** Run `interleave-mac`. To open the app from Finder, use Go to Folder and paste the path printed by `brew --prefix interleave`, then open **Interleave.app**.
- **Browser:** Run `interleave --demo` on Mac or Linux. The Python wheel from GitHub Releases also installs the host and browser workbench on Python 3.11 or later.

## Try the demo

In the Mac app, choose **Juniper demo**. The demo runs offline and needs no provider account.

1. Start a run with **Fixture · Questions** and another with **Fixture · Approvals**.
2. Answer the station question from the Inbox. Open the approval request and deny the proposed change.
3. Open `station.diff` in **Files**. Queue a follow-up and review it before sending.
4. In a finished conversation, choose another engine and review what it will receive.

Use `interleave --demo --no-browser` to print the browser launch URL. Press Ctrl+C in the terminal to stop the host.

## Open a project

Choose **Open Project…** in the Mac app, or start the browser workbench with `interleave --project /path/to/project`. Review the engine, account, and model before you start a run.

Interleave supports Codex, Claude Code, Grok via xAI, and Google Antigravity. The Board can display read-only status from a local Herdr Core terminal. To enable it on Mac, enter the socket path and terminal ID in Settings before opening the project. Git adds diffs against your local index.

For engines configured in your shell, quit Interleave and start the Mac app from that shell:

```sh
"$(brew --prefix interleave)/Interleave.app/Contents/MacOS/InterleaveMac"
```

## Build from source

The browser workbench runs with `python3 -m interleave --demo` from this checkout. You can also install the host with `python3 -m pip install .` in a virtual environment.

On Mac, run `./scripts/build-mac-app.sh` with Xcode or the Command Line Tools, then open `dist/Interleave.app`. In the app, choose **Settings → Local host → Choose Executable…** to use a host installed in a virtual environment. Set `DEVELOPER_DIR` for this build to choose an Xcode installation, or set `INTERLEAVE_MAC_SDK` to an installed macOS SDK path.

- [Engine setup, recovery, and data handling](docs/operations.md)
- [Tests and release packaging](docs/release.md)
- [Apache License 2.0](LICENSE)
