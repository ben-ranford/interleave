# Interleave

Interleave shows your coding tasks on a board. Open a card to read the conversation, check the files, or send a follow-up. The Inbox holds questions and approval requests from your coding tools.

## Install

Use Homebrew on Mac or Linux.

```sh
brew install ben-ranford/tap/interleave
```

On macOS 14 or later, Homebrew installs the signed and notarized Interleave app in Applications. Homebrew also installs the Python runtime for the local host.

- On Mac, open **Interleave** from Applications or run `interleave-mac`.
- For the browser workbench, run `interleave --demo` on Mac or Linux. The Python wheel from GitHub Releases also installs the host and browser workbench on Python 3.11 or later.

If you are replacing the 1.0.0 formula, quit Interleave. If the app opens from Applications but `interleave --version` still shows the old version, switch the command links:

```sh
brew unlink --formula interleave
brew link --cask ben-ranford/tap/interleave
```

Changing these command links leaves your saved conversations and receipts in place.

### Update the Mac app

Choose **Interleave → Check for Updates…** to check now. Interleave also checks automatically when it opens and about once a day while it is running. You can turn off automatic checks in **Settings → Updates**.

If you installed with Homebrew, choose **Update and Relaunch** to update the app and command-line tools together. Finish any active work, save your drafts and close the project before restarting. Choose **Later** to keep working. If you installed from a ZIP, choose **Open Release Page** and download the Mac ZIP. Quit Interleave before replacing it in Applications.

To upgrade from a version that has no **Check for Updates…** menu item, run:

```sh
brew update
brew upgrade --cask ben-ranford/tap/interleave
```

## Try the demo

On the Mac Projects screen, choose **Try Offline Demo** to explore without a provider account. You can also launch the demo directly with `interleave-mac --demo`.

1. Start a run with **Fixture · Questions** and another with **Fixture · Approvals**.
2. Answer the station question from the Inbox. Open the approval request and deny the proposed change.
3. Open `station.diff` in **Files**. Queue a follow-up and review it before sending.
4. In a finished conversation, choose another engine and review what it will receive.

Use `interleave --demo --no-browser` to print the browser launch URL. Press Ctrl+C in the terminal to stop the host.

## Start an Interleave run

1. On Mac, choose **New Project…**, enter a name, select one or more existing working folders, and choose **Create Project**. To return later, select the project by name. In the browser, launch a single folder with `interleave --project /path/to/folder`.
2. The **Board** shows tasks for the selected **Working folder**. Switch folders in the sidebar, or choose **Edit Project…** to change the name or folder list. Choose **New Task**, describe the work, and check the engine, account, and model before starting. If a provider needs configuration, see [Engine setup](docs/operations.md#choose-an-engine).
3. Cards show the engine and run status. Select a card to open its conversation or change engines. **Inbox** holds questions and approvals that need your input.

For tasks from an earlier Mac version, open **Previously opened folders** on the Projects screen and choose **Find Previous Folder…**. Select the original working folder to see its history.

To pick up a review later, reopen the same project and check **Inbox**. See [Return to a request](docs/operations.md#return-to-a-request) for pending, settled, and expired requests.

## Run a coding agent in Herdr

On the Board, choose **New Task**, enter the task, and select **Codex in Herdr** or **Claude Code in Herdr**. Interleave starts the agent in the selected working folder. Open its card to see terminal output, send a follow-up when the agent is ready, or open its terminal for a question or approval. You can switch projects while the agent runs. [Herdr setup and session controls](docs/operations.md#run-a-coding-agent-in-herdr)

## Build from source

The browser workbench runs with `python3 -m interleave --demo` from this checkout. You can also install the host with `python3 -m pip install .` in a virtual environment.

On Mac, run `./scripts/build-mac-app.sh` with Xcode or the Command Line Tools, then open `dist/Interleave.app`. In the app, choose **Settings → Local host → Choose Executable…** to use a host installed in a virtual environment. Set `DEVELOPER_DIR` for this build to choose an Xcode installation, or set `INTERLEAVE_MAC_SDK` to an installed macOS SDK path.

- [Engine setup, recovery, and data handling](docs/operations.md)
- [Tests and release packaging](docs/release.md)
- [Apache License 2.0](LICENSE)
