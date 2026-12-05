# Interleave

Interleave is a local workbench for agent runs. Answer questions and review approvals in the Inbox. Use the Board to scan runs by status, then open a card to see its conversation, files, and follow-ups.

## Install

Use Homebrew on Mac or Linux.

```sh
brew install ben-ranford/tap/interleave
```

On macOS 14 or later, Homebrew compiles Interleave with Xcode or the Command Line Tools and installs it in Applications. Homebrew also installs the Python runtime for the local host.

- On Mac, open **Interleave** from Applications or run `interleave-mac`.
- For the browser workbench, run `interleave --demo` on Mac or Linux. The Python wheel from GitHub Releases also installs the host and browser workbench on Python 3.11 or later.

If you are replacing the 1.0.0 formula, quit Interleave. If the app opens from Applications but `interleave --version` still shows the old version, switch the command links:

```sh
brew unlink --formula interleave
brew link --cask ben-ranford/tap/interleave
```

Your conversations and receipts are stored separately.

## Try the demo

The Mac start screen offers **New Project…**, **Open Existing Folder…**, and an offline demo. Interleave checks for coding tools in the background. Choose **Try Offline Demo** to explore without a provider account. You can also launch the demo directly with `interleave-mac --demo`.

1. Start a run with **Fixture · Questions** and another with **Fixture · Approvals**.
2. Answer the station question from the Inbox. Open the approval request and deny the proposed change.
3. Open `station.diff` in **Files**. Queue a follow-up and review it before sending.
4. In a finished conversation, choose another engine and review what it will receive.

Use `interleave --demo --no-browser` to print the browser launch URL. Press Ctrl+C in the terminal to stop the host.

## Start an Interleave run

1. On Mac, choose **New Project…** to create a folder or **Open Existing Folder…** to work in one you already have. For the browser workbench, use `interleave --project /path/to/project`.
2. The Mac app checks this Mac for Codex, Claude Code, Grok, Google Antigravity, and Herdr. A tool’s setup details show what Interleave found locally. Check a managed tool under **Settings → Coding harnesses** or the browser’s **Engine** picker. [Engine setup](docs/operations.md#choose-an-engine)
3. Enter your first task when the project opens on Mac. For later tasks, choose **New Run…**. On Mac, use **Review Destination** to check the account and model before you send it. In the browser, choose **New run** and check the account and model next to the **Engine** picker.
4. Select a card on **Board**. On Mac, choose **Open in Workbench** for a run or **Open Queue** for a follow-up. Answer questions and review approvals in **Inbox**.

To pick up a review later, reopen the same project and check **Inbox**. See [Return to a request](docs/operations.md#return-to-a-request) for pending, settled, and expired requests.

## Work in a Herdr terminal

If you already use Herdr Core, open the project. On Mac, choose **Board → Show Sessions → Connect Herdr**. In the browser, expand **Herdr sessions** on the **Board** and choose **Connect Herdr…**. Start a new project terminal or attach to an existing one, then run your harness there. [Herdr setup and session controls](docs/operations.md#manage-herdr-terminals)

## Build from source

The browser workbench runs with `python3 -m interleave --demo` from this checkout. You can also install the host with `python3 -m pip install .` in a virtual environment.

On Mac, run `./scripts/build-mac-app.sh` with Xcode or the Command Line Tools, then open `dist/Interleave.app`. In the app, choose **Settings → Local host → Choose Executable…** to use a host installed in a virtual environment. Set `DEVELOPER_DIR` for this build to choose an Xcode installation, or set `INTERLEAVE_MAC_SDK` to an installed macOS SDK path.

- [Engine setup, recovery, and data handling](docs/operations.md)
- [Tests and release packaging](docs/release.md)
- [Apache License 2.0](LICENSE)
