# Operate Interleave

## Choose an engine

Install the relevant provider CLI separately and put it on the host's `PATH`. The engine picker shows setup information and the route before dispatch. A provider account and working connection are required for a live run.

| Engine profile | Host setup | Available operations |
| --- | --- | --- |
| Offline fixtures | Run with `--demo`. | Simulate concurrent questions and one-time approval decisions. The proposed write is simulated. |
| Codex CLI | Install `codex` and configure your account with its login command. | Start bounded text turns via the CLI. |
| Codex App Server | Set `OPENAI_API_KEY` in the process environment, or set `INTERLEAVE_CODEX_HOME` to an existing absolute path for a dedicated, authenticated profile. The dedicated profile takes precedence. | Start bounded text turns and answer supported structured questions. Decline provider approval requests. |
| Claude Code | Install `claude`. Provide `ANTHROPIC_API_KEY`, an absolute executable path in `INTERLEAVE_ANTHROPIC_KEY_HELPER`, or a trusted settings file in `INTERLEAVE_CLAUDE_SETTINGS`. The settings file takes precedence. | Start bounded text turns via the restricted API-key profile. |

An explicit Claude settings file must be an absolute path to a regular file you own. Group and other users must lack write permission on that file. It can select a custom provider endpoint, so check the configuration before dispatch. Claude interactive requests and live provider writes are unavailable in this release. Supported request shapes are covered by offline protocol fixtures.

The host opens one project per process. Use another host process to open another project. The browser opens to a numeric loopback address with a per-launch secret. Keep that launch URL private. Interleave is intended for one local operator. Remote access, multiple operator accounts, and attaching to existing provider processes are outside its current scope.

## Recover after a restart

The default state directory is `~/.local/state/interleave`. When `XDG_STATE_HOME` is set, the host uses its `interleave/` subdirectory. The host uses a database under `projects/` for each project. You can select a database with `--db FILE`, using a path outside the project. The project path and directory identity must match the original database.

Reloading or closing the browser leaves the current host running. To reopen an active host from another tab, use its current launch URL. After stopping a host, run the same command with the same project and database, then open the new launch URL.

A host restart marks in-flight runs **Interrupted**. If the database records a dispatch attempt without a definite outcome, the queue marks it **Uncertain**. Inspect the receipts and verify the prior outcome at the provider if possible. Use **Reconcile** to record that you reviewed it. To try the task again, create or dispatch a follow-up explicitly. Interleave does not replay interrupted requests or transfers.

For a complete backup, stop the host and copy the SQLite database to a protected destination. Restore to the same project directory or use an archive to move selected history to a different project. Review any copies separately when deleting data.

## Inspect and move data

The host stores task text, output, replies, approvals, receipts, drafts, queue entries, and imported artifacts in the local database. The launch credential stays in the browser tab session. Interleave uses no application telemetry. Provider software and configured endpoints handle submitted text under their own policies. Credentials belong in host-side provider configuration. Keep them out of task text, replies, and selected excerpts.

Open source, Markdown, PNG, JPEG, GIF, WebP, and unified diffs in **Files**. HTML displays a passive preview using text and selected document elements. For a text edit, the host checks the reviewed revision before saving. If the file changed meanwhile, compare the latest content and review the edit again.

On macOS with the Xcode Command Line Tools and `sandbox-exec`, the host renders selected PDF pages to PNG in a separate process. The preview supports the first 100 pages of files up to 2 MiB. Download a supported PDF to open it in a local viewer on Linux or when the macOS renderer is unavailable.

Use **Data** to select conversations and files for export. Review and redact the JSON before download. The archive includes a policy summary and deliberately excludes runtime credentials and provider session bindings. Automatic redaction only recognizes certain text patterns. Read the remaining text and inspect any binary files before sharing. Imported conversations are read-only history, with new local identifiers.

Deleting a conversation removes its history from the active database. Stop any active runs in that conversation first. Project files, provider records, downloaded archives, and backups have independent retention. SQLite requests secure deletion for changed records. Copies in backups, storage snapshots, and older journal data can persist.
