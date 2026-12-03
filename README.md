# Interleave

Interleave gives one operator an inbox for agent questions and approvals, a board for run status, and a workbench for conversations, files, and follow-ups. Try the native app on macOS 14 or later, or use the browser workbench on macOS or Linux.

## Build the Mac app

Install the Interleave host and the Apple developer tools, then build the app from this checkout.

```sh
brew install ben-ranford/tap/interleave
./scripts/build-mac-app.sh
open dist/Interleave.app
```

Choose **Juniper demo** for an offline workspace or **Open Project…** for a local folder. The menu bar shows the number of requests waiting for input and opens the Inbox. **Settings** shows the engine account, model and availability given by the host. To observe a local Herdr terminal, enter its socket path and terminal ID in Settings before opening the project.

If an installed Xcode differs from your default developer tools, set `DEVELOPER_DIR` for the build command. To select a specific installed macOS SDK, set `INTERLEAVE_MAC_SDK` to its full path.

The app finds the Homebrew host in its standard location. To use an executable from another installation or a virtual environment, choose **Settings → Local host → Choose Executable…**. A host started from Finder inherits the Mac app’s environment. For shell-configured engines, quit the app and launch `dist/Interleave.app/Contents/MacOS/InterleaveMac` from the shell where you configured the engine. Provider secrets stay with the host.

## Try the offline demo

Install from the Homebrew tap and start the demo.

```sh
brew install ben-ranford/tap/interleave
interleave --demo
```

1. Start one session with **Fixture · Questions** and another with **Fixture · Approvals**.
2. Answer the station question from the inbox. Open the other request and deny the proposed change.
3. Open `station.diff` in **Files**. Queue a follow-up, then reload the workbench to see it again.
4. Select a different engine on a finished conversation and review the handoff before sending it.

The demo uses a synthetic workspace. Runs and queued follow-ups live in the host process and its SQLite database. Use `--no-browser` to print the launch URL and open it yourself. Press Ctrl+C in the host terminal to stop it.

## Open a project

```sh
interleave --project /path/to/project
```

Pick a configured engine and check the destination before starting a run. Interleave supports Codex, Claude Code, Grok via xAI, and Google Antigravity. Live engines receive the task and any excerpts selected for handoff. The Board can also display read-only status from a selected local Herdr Core terminal. Git is optional and adds diffs against the local index. Follow-up dispatch is manual.

From a source checkout, run `python3 -m interleave --demo` directly or install with `python3 -m pip install .` in a virtual environment. The host and demo have zero third-party Python or JavaScript runtime dependencies. Antigravity uses an optional SDK in a host-selected Python environment.

- [Engine setup, recovery, and data handling](docs/operations.md)
- [Tests, source provenance, and release packaging](docs/release.md)
- [Apache License 2.0](LICENSE)
