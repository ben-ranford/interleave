"""Offline adapter and synthetic workspace files."""

from pathlib import Path


FIXTURE_ENGINES = (
    {
        "id": "fixture-question", "name": "Fixture · Questions", "available": True,
        "detail": "Demo engine that asks for a station label.", "account": "Offline",
        "questions": True, "approvals": False,
    },
    {
        "id": "fixture-approval", "name": "Fixture · Approvals", "available": True,
        "detail": "Demo engine that asks to change a file.", "account": "Offline",
        "questions": False, "approvals": True,
    },
)


def run_fixture(engine, project, prompt, emit, cancel):
    emit("accepted", {})
    emit("message", {"text": "Checking the station label."})
    if cancel.wait(0.08):
        return
    if engine == "fixture-question":
        answer = emit("question", {
            "id": "fixture-question",
            "text": "Which label should the station summary use?",
            "target": "Current conversation",
            "scope": "Reply to this question only",
        })
        if not cancel.is_set() and answer is not None:
            emit("decision_sent", {"id": "fixture-question"})
            emit("message", {"text": f"Recorded the label: {answer}"})
    else:
        decision = emit("approval", {
            "id": "fixture-approval",
            "text": "Change the station label to Juniper North? This is a demo.",
            "target": "station.json",
            "scope": "Simulate one edit to station.json",
        })
        if cancel.is_set():
            return
        if decision is not None:
            emit("decision_sent", {"id": "fixture-approval"})
            emit("message", {"text": f"Demo response: {decision}. No files changed."})
        emit("artifact", {"text": "See the proposed change in station.diff."})


def prepare_demo(project: Path):
    project.mkdir(parents=True, exist_ok=True, mode=0o700)
    files = {
        "station.json": '{"station":"Juniper","sample_count":7}\n',
        "README.md": "# Juniper station\n\nSeven synthetic samples were collected at Juniper.\n",
        "station.diff": (
            "--- a/station.json\n+++ b/station.json\n@@ -1 +1 @@\n"
            '-{"station":"Juniper","sample_count":7}\n'
            '+{"station":"Juniper North","sample_count":7}\n'
        ),
        "summary.html": "<h1>Juniper station</h1><p>Seven synthetic observations.</p>",
    }
    for name, body in files.items():
        try:
            with (project / name).open("x", encoding="utf-8") as handle:
                handle.write(body)
        except FileExistsError:
            continue
