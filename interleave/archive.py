"""Portable, inert conversation archives."""

import base64
import binascii
import json
from pathlib import Path
import re

from .artifacts import MAX_TEXT as MAX_ARTIFACT_TEXT
from .host import MAX_TEXT as MAX_EVENT_TEXT
from .host import CommandError, digest, encoded, identifier, required_text, selection

ARCHIVE_FORMAT = "interleave-archive-v1"
ARCHIVE_LIMIT = 1_500_000
MAX_CONVERSATIONS = 30
MAX_ARTIFACTS = 10
MAX_EVENTS = 10_000
TEXT_KINDS = {"text", "source", "markdown", "diff", "html"}
BINARY_TYPES = {
    "image/png": "image",
    "image/jpeg": "image",
    "image/gif": "image",
    "image/webp": "image",
    "application/pdf": "pdf",
}
POLICY = {
    "authority": "history-only",
    "auto_dispatch": False,
    "engine_grants": [],
}
EVENT_KINDS = {"user", "message", "artifact", "status", "decision", "question", "approval"}
TOKEN = re.compile(
    r"(?i)\b(?:bearer\s+[a-z0-9_.\-]{16,}|(?:sk-(?:ant-)?|gh[pousr]_|github_pat_)[a-z0-9_\-]{12,})"
    r"|\b(?:[a-z0-9_-]*(?:api[_-]?key|token|password|secret)[a-z0-9_-]*)\s*(?:=|:)\s*"
    r"""(?:"[^"\r\n]{4,}"|'[^'\r\n]{4,}'|[^\s,;}]{4,})"""
)
PRIVATE_KEY = re.compile(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----",
    re.DOTALL,
)


def portable_text(value, host):
    project_paths = {str(host.project), str(host.project_input)}
    if str(host.project).startswith("/private/"):
        project_paths.add(str(host.project).removeprefix("/private"))
    for project_path in sorted(project_paths, key=len, reverse=True):
        value = value.replace(project_path, "[project]")
    value = value.replace(str(Path.home()), "[home]")
    value = TOKEN.sub("[redacted]", value)
    return PRIVATE_KEY.sub("[redacted]", value)


def build_archive(host, body):
    conversations = []
    selected_ids = selection(body, "ids", limit=MAX_CONVERSATIONS)
    live_index = None
    event_bytes = 0
    for index, selected in enumerate(selected_ids):
        conversation = host._lookup("conversations", selected, "A selected conversation is missing.")
        if live_index is None and not conversation["imported"]:
            live_index = index
        events = []
        source = host.db.execute(
            """SELECT events.kind, events.text, runs.engine
               FROM events JOIN runs ON runs.id = events.run_id
               WHERE runs.conversation_id = ? AND events.kind IN ('user', 'message', 'artifact')
               ORDER BY events.id""",
            (selected,),
        )
        for row in source:
            event = dict(row)
            event["text"] = portable_text(event["text"], host)
            event_bytes += len(encoded(event))
            if len(events) >= MAX_EVENTS or event_bytes > ARCHIVE_LIMIT:
                raise CommandError("The export is too large. Select fewer records.")
            events.append(event)
        title = conversation["title"].strip() or "Untitled conversation"
        conversations.append({"title": portable_text(title, host), "events": events})
    items = []
    for path in selection(body, "paths", limit=MAX_ARTIFACTS):
        artifact = host._read(path)
        kind = artifact["kind"]
        basename = path.split("/")[-1]
        owner = artifact.get("conversation_id")
        if owner is not None and owner not in selected_ids:
            raise CommandError("Select the conversation that owns each imported artifact.")
        index = selected_ids.index(owner) if owner is not None else live_index
        if index is None:
            raise CommandError("Select a live conversation to export a project artifact.")
        item = {"name": portable_text(basename, host), "kind": kind, "conversation_index": index}
        if kind in TEXT_KINDS:
            item["text"] = portable_text(artifact["text"], host)
        elif artifact.get("mime") in BINARY_TYPES:
            item.update(data=artifact["data"], mime=artifact["mime"])
        else:
            raise CommandError("A selected artifact has an unsupported archive format.")
        items.append(item)
    archive = dict(format=ARCHIVE_FORMAT, policy=POLICY, conversations=conversations, artifacts=items)
    _validate_archive(archive, size_error="The export is too large. Select fewer records.")
    return archive


def _list_field(archive, field, limit, *, required=False):
    items = archive.get(field)
    if not isinstance(items, list) or len(items) > limit or (required and not items):
        raise CommandError(f"The archive has invalid {field}.")
    if any(not isinstance(item, dict) for item in items):
        raise CommandError(f"The archive has invalid {field}.")
    return items


def _restore_events(host, conversation_id, values):
    run_id = None
    previous_engine = None
    for event in values:
        engine = event["engine"]
        if engine != previous_engine or run_id is None:
            run_id = identifier()
            now = host.clock()
            host.db.execute(
                "INSERT INTO runs VALUES (?, ?, ?, 'imported', ?, ?)",
                (run_id, conversation_id, engine, now, now),
            )
            previous_engine = engine
        host._event(run_id, event["kind"], event["text"])


def _validate_artifact(artifact, conversation_count):
    name = required_text(artifact, "name", limit=255)
    if "/" in name or "\\" in name or name in (".", "..") or any(ord(char) < 32 for char in name):
        raise CommandError("An archived artifact has an invalid name.")
    index = artifact.get("conversation_index", 0)
    if type(index) is not int or not 0 <= index < conversation_count:
        raise CommandError("An archived artifact refers to a missing conversation.")
    kind = required_text(artifact, "kind", limit=24)
    if kind in TEXT_KINDS:
        required_text(artifact, "text", limit=MAX_ARTIFACT_TEXT, blank=True)
        return
    mime = artifact.get("mime")
    if not isinstance(mime, str) or BINARY_TYPES.get(mime) != kind:
        raise CommandError("An archived artifact has an unsupported format.")
    data = required_text(artifact, "data", limit=ARCHIVE_LIMIT)
    try:
        raw = base64.b64decode(data, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise CommandError("An archived artifact has invalid encoding.") from exc
    if not artifacts_match(mime, raw):
        raise CommandError("The archived artifact bytes do not match their format.")


def _restore_artifact(host, conversation_id, artifact):
    path = f"Imported/{identifier()}/{artifact['name']}"
    kind = artifact["kind"]
    item = {"path": path, "kind": kind, "imported": True}
    if kind in TEXT_KINDS:
        item["text"] = artifact["text"]
    else:
        item.update(data=artifact["data"], mime=artifact["mime"])
    item["revision"] = digest(item)
    host.db.execute("INSERT INTO imported_artifacts VALUES (?, ?, ?)", (path, conversation_id, json.dumps(item)))


def artifacts_match(mime, raw):
    signatures = {
        "image/png": (b"\x89PNG\r\n\x1a\n",),
        "image/jpeg": (b"\xff\xd8\xff",),
        "image/gif": (b"GIF87a", b"GIF89a"),
        "application/pdf": (b"%PDF-",),
    }
    if mime == "image/webp":
        return raw.startswith(b"RIFF") and raw[8:12] == b"WEBP"
    return raw.startswith(signatures[mime])


def _validate_archive(archive, *, size_error="The archive is too large."):
    if not isinstance(archive, dict) or archive.get("format") != ARCHIVE_FORMAT:
        raise CommandError("Choose an Interleave version 1 archive.")
    if len(encoded(archive)) > ARCHIVE_LIMIT:
        raise CommandError(size_error)
    entries = _list_field(archive, "conversations", MAX_CONVERSATIONS, required=True)
    items = _list_field(archive, "artifacts", MAX_ARTIFACTS)
    for entry in entries:
        required_text(entry, "title", limit=120)
        for event in _list_field(entry, "events", MAX_EVENTS):
            required_text(event, "text", limit=MAX_EVENT_TEXT, blank=True)
            required_text(event, "engine", limit=80)
            kind = required_text(event, "kind", limit=20)
            if kind not in EVENT_KINDS:
                raise CommandError("The archive contains an unknown event kind.")
    for item in items:
        _validate_artifact(item, len(entries))
    return entries, items


def restore_archive(host, archive):
    entries, items = _validate_archive(archive)
    ids = []
    for entry in entries:
        conversation_id = host._new_conversation(entry["title"], "imported", imported=True)
        ids.append(conversation_id)
        _restore_events(host, conversation_id, entry["events"])
    for item in items:
        _restore_artifact(host, ids[item.get("conversation_index", 0)], item)
    return ids
