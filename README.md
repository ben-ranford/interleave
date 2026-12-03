# Interleave

Interleave gives one operator an inbox for agent questions and approvals, a board for run status, and a workbench for conversations, files, and follow-ups. Start with a local demo on macOS or Linux using Python 3.11 or later and a current browser.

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
