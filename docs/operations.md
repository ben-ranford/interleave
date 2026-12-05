# Operate Interleave

## Choose an engine

Configure the provider on the machine running Interleave. For CLI profiles, install the program and make sure your shell can find it. In the Mac app, open a project and check **Settings → Coding Tools** for setup details and readiness.

If your configuration uses shell environment variables or a custom `PATH`, quit Interleave and start the app directly from that shell.

```sh
/Applications/Interleave.app/Contents/MacOS/InterleaveMac
```

Open the project Board and choose **New Task**. The task form shows the selected engine, account, and model before you start. To change the account, change the provider login or configuration, restart Interleave, and check the destination again.

| Engine profile | Host setup | Available operations |
| --- | --- | --- |
| Offline fixtures | Run with `--demo`. | Simulate concurrent questions and one-time approval decisions. The proposed write is simulated. |
| Codex CLI | Install `codex` and configure your account with its login command. | Start bounded text turns via the CLI. |
| Codex App Server | Install `codex`. Set `OPENAI_API_KEY` in the process environment, or set `INTERLEAVE_CODEX_HOME` to an existing absolute path for a dedicated, authenticated profile. The dedicated profile takes precedence. | Start bounded text turns and answer supported structured questions. Decline provider approval requests. |
| Claude Code | Install `claude`. Provide `ANTHROPIC_API_KEY`, an absolute executable path in `INTERLEAVE_ANTHROPIC_KEY_HELPER`, or a trusted settings file in `INTERLEAVE_CLAUDE_SETTINGS`. The settings file takes precedence. | Start bounded text turns via the restricted API-key profile. |
| Codex in Herdr or Claude Code in Herdr | Install Herdr Core and the agent CLI. Sign in to the CLI. | Start an interactive agent in the selected working folder, see its screen and send messages. |
| Grok | Set `XAI_API_KEY`. To select a different xAI model, set `INTERLEAVE_GROK_MODEL`. The default is `grok-4.7`. | Start bounded text turns via the xAI Responses API. |
| Google Antigravity | Install `google-antigravity==0.1.24` in a separate Python environment. Set `INTERLEAVE_ANTIGRAVITY_PYTHON` to its absolute interpreter path and set `GEMINI_API_KEY`. | Start bounded text turns via the Antigravity Python SDK with tools and subagents disabled. |

An explicit Claude settings file must be an absolute path to a regular file you own. Group and other users must lack write permission on that file. It can select a custom provider endpoint, so check the configuration before dispatch. For interactive questions and file edits with Claude, choose **Claude Code in Herdr**.

For Antigravity, use a Python 3.11 or later environment on a platform with an SDK wheel. This example creates the environment outside your project. Supply `GEMINI_API_KEY` through your shell or secret manager before you start Interleave.

```sh
python3 -m venv ~/.local/share/interleave/antigravity-sdk
~/.local/share/interleave/antigravity-sdk/bin/python -m pip install google-antigravity==0.1.24
export INTERLEAVE_ANTIGRAVITY_PYTHON="$HOME/.local/share/interleave/antigravity-sdk/bin/python"
interleave --project /path/to/project
```

Grok and Antigravity receive the task text and any excerpts you explicitly select for handoff. Both profiles run with tools disabled. Keep provider keys in the host environment. Provider services handle submitted text under their respective data policies. [xAI Responses API](https://docs.grok.com/developers/rest-api-reference/inference/responses) · [Google Antigravity SDK](https://antigravity.google/docs/sdk/tools/)

The host opens one project per process. Use another host process to open another project. The browser opens to a numeric loopback address with a per-launch secret. Keep that launch URL private. Interleave supports one local operator.

## Manage Interleave runs

- On Mac, select a card on **Board**, then choose **Open Conversation** for a run or **Open Queue** for a follow-up. In the browser, select the card to open the run or follow-up directly. Choose **Stop Run** to stop the current turn.
- Go to **Inbox** to answer questions and review approvals. If you need to confirm delivery, open **Receipts** from the conversation.
- Save a draft in the conversation or use **Queue Follow-up** to prepare another turn. Open **Queue** and choose **Review Dispatch** to send a queued task.
- In a finished conversation, use **Switch Engine** to choose another engine and review the text and excerpts it will receive.

## Return to a request

You can leave an Inbox request pending while you step away. Before leaving, note the project and conversation. When you return to the Mac, open that project and select the request in **Inbox**. Use **All requests** to find the original request if it has left the pending list.

- If it is pending, read the current request, target, and scope before choosing an action.
- If it was already decided, open its receipt. A delivered receipt records that the adapter wrote the response to the provider connection. Check the provider or the project working copy for the result.
- If it expired or was withdrawn, check the run. Review any new request separately.
- If delivery is uncertain, check the receipt and any available provider evidence before taking another action. After checking the outcome, choose **Mark as Reviewed**.

For a task running in Herdr, open its board card to see the terminal output. Use **Open in Terminal** on Mac or the attach command in the browser to answer a permission prompt.

## Run a coding agent in Herdr

Install Herdr Core and the Codex or Claude Code CLI on the machine that runs Interleave. Sign in to the coding agent as you would in Terminal. To use a custom Core, connect it under **Board → Show Sessions** before starting the task.

1. Open a project, select its working folder, and choose **New Task**.
2. Enter the task, choose **Codex in Herdr** or **Claude Code in Herdr**, and start it. Interleave opens a terminal for this task and launches the agent there. The agent uses its own settings, login and file permissions.
3. Open the card to see the session status. **Show Output** reads the terminal screen. Check the screen before sending a follow-up. When the agent reports that it is ready, **Send to Agent** pastes your message and presses Return. For sign-in or a permission prompt, open the terminal and respond there.
4. Switch folders or quit Interleave while the agent works. Return to the same project and working folder to reconnect. To end the agent, open its task and stop the session.

Each task belongs to the project and working folder where you started it. Two named projects can use the same folder and still have separate task histories and agent controls. Both agents can change files in that shared folder if their permissions allow it. For independent changes to the same repository, select a separate Git worktree for each project.

## Manage Herdr terminals

Use Herdr to work with an interactive harness through a terminal. Interleave lists local Herdr terminals whose working directories are inside the open project. Existing harnesses appear in the list if they already run inside such a terminal. To move work from another terminal into Herdr, run the harness in a new Herdr terminal and use the harness’s own resume command if it supports one. [Herdr Core](https://herdr.dev/core/)

1. Start Herdr Core with `hc server start` if it is stopped.
2. Open your project in Interleave. On Mac, choose **Board → Show Sessions → Connect Herdr**. In the browser, expand **Herdr sessions** on the **Board**, choose **Connect Herdr…**, then **Connect Herdr**. Leave the socket field blank to use the default socket. For a custom socket, enter its absolute path. The core must run under the same account as Interleave. [Herdr endpoint locations](https://github.com/herdrdev/herdr-core/blob/master/docs/security.md#state-and-endpoints)
3. Choose a listed terminal or start a project shell with **New Terminal** on Mac or **New terminal** in the browser. On Mac, choose **Open in Terminal**, or use **Copy Attach Command** to open it in your preferred terminal app. In the browser, choose **Attach…** and run the displayed command. Start your harness in the attached shell, for example with `codex` or `claude`.
4. Reply to any questions and approvals inside the attached terminal. Press **Control–Backslash** to detach and leave the harness running.

Use **Stop Terminal…** to end a Herdr terminal and the programs running in it. If the terminal has dependent child sessions, or the core has remote machines configured, stop it in Herdr where you can review those sessions. **Disconnect Herdr** removes the list from Interleave and leaves the terminals running. Interleave keeps a managed task’s initial instructions and submitted follow-ups in its history. The terminal screen stays in Herdr.

## Recover after a restart

The default state directory is `~/.local/state/interleave`. When `XDG_STATE_HOME` is set, the host uses its `interleave/` subdirectory. The host uses a database under `projects/` for each project. You can select a database with `--db FILE`, using a path outside the project. The project path and directory identity must match the original database.

Reloading or closing the browser leaves the current host running. To reopen an active host from another tab, use its current launch URL. After stopping a host, run the same command with the same project and database, then open the new launch URL.

A host restart marks in-flight runs **Interrupted**. If the database records a dispatch attempt without a definite outcome, the queue marks it **Needs review**. Inspect the receipts and verify the prior outcome at the provider if possible. Choose **Review Outcome…**, then **Mark as Reviewed**. To try the task again, create or dispatch a follow-up explicitly. Interleave does not replay interrupted requests or transfers.

## Back up and restore a project database

Use a database backup to recover writable Interleave records for the same project directory. Use a [portable archive](#inspect-and-move-data) to move selected history to another project.

1. Note the project path and a conversation you can check after restoration. Quit the Mac app or stop the host with Ctrl+C. Wait for the process to exit before copying the database.
2. Copy the project's SQLite file from the state directory to a protected location outside the project. Apply your own backup policy to the project files and provider records.
3. To test recovery, copy the backup to a separate SQLite file in a private folder. Open the original project directory with that copy:

```sh
interleave --project /path/to/project --db /path/to/restore-test.sqlite3
```

Check the known conversation, receipts, and saved drafts. In a disposable project, start a fixture run to verify the restored database accepts new work. The host checks both the project path and directory identity. A copied or recreated project directory needs a portable archive for selected history.

## Inspect and move data

The host stores task text, output, replies, approvals, receipts, drafts, queue entries, and imported artifacts in the local database. The launch credential stays in the browser tab session. Interleave uses no application telemetry. Provider software and configured endpoints handle submitted text under their own policies. Credentials belong in host-side provider configuration. Keep them out of task text, replies, and selected excerpts.

Open source, Markdown, PNG, JPEG, GIF, WebP, and unified diffs in **Files**. HTML displays a passive preview using text and selected document elements. For a text edit, the host checks the reviewed revision before saving. If the file changed meanwhile, compare the latest content and review the edit again.

On macOS with the Xcode Command Line Tools and `sandbox-exec`, the host renders selected PDF pages to PNG in a separate process. The preview supports the first 100 pages of files up to 2 MiB. Download a supported PDF to open it in a local viewer on Linux or when the macOS renderer is unavailable.

Use **Data** to select conversations and files for export. Review and redact the JSON before download. The archive carries selected history and files under a read-only policy. Requests, receipts, and provider session bindings stay in the source database. When a receipt must travel, review and redact the excerpt separately before sharing it. Automatic redaction recognizes certain text patterns. Read the remaining text and inspect any binary files before sharing. Imported conversations are read-only history with new local identifiers. For a writable copy, [back up the database](#back-up-and-restore-a-project-database).

Deleting a conversation removes its history from the active database. Stop any active runs in that conversation first. Project files, provider records, downloaded archives, and backups have independent retention. SQLite requests secure deletion for changed records. Copies in backups, storage snapshots, and older journal data can persist.
