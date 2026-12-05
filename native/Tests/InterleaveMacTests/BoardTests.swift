import Foundation
import Testing
@testable import InterleaveMac

struct BoardTests {
    @Test func herdrCardShowsAgentStatusWhileTheTerminalIsOpen() throws {
        let snapshot: JSONObject = [
            "runs": [["id": "session", "conversation_id": "task", "engine": "herdr-codex", "status": "running"]],
            "herdr_agent_tasks": [["run_id": "session", "reported_status": "idle"]],
        ]
        let card = try #require(boardActivities(in: .running, snapshot: snapshot).first)
        #expect(boardStatus(card, in: snapshot) == "Agent idle")
        #expect(boardStatus(card, in: [:]) == nativeStatus("running"))
        #expect(BoardLane.finished.runStatuses.contains("ended"))
    }

    @Test func fiveLanesKeepStableOrderDuringAStatusChange() {
        let statuses = ["starting", "running", "awaiting_input", "interrupted", "failed",
                        "cancelled", "succeeded", "reconciled", "imported"]
        let runs: [JSONObject] = (0..<50).map { index in
            ["id": "run-\(index)", "conversation_id": "one", "status": statuses[index % statuses.count],
             "engine": "fixture"]
        }
        let snapshot: JSONObject = ["runs": runs, "conversations": [["id": "one", "title": "Same title"]]]
        let lanes = BoardLane.allCases
        #expect(lanes == [.running, .waiting, .queued, .recover, .finished])
        #expect(lanes.map { boardActivities(in: $0, snapshot: snapshot).count } == [12, 6, 0, 17, 15])
        #expect(lanes.map { boardActivities(in: $0, snapshot: snapshot, engine: "other").count } == [0, 0, 0, 0, 0])

        var updated = snapshot
        var movedRuns = runs
        movedRuns[0]["status"] = "awaiting_input"
        updated["runs"] = movedRuns
        #expect(lanes.map { boardActivities(in: $0, snapshot: updated).count } == [11, 7, 0, 17, 15])
        #expect(boardActivities(in: .waiting, snapshot: updated).last?.runID == "run-0")
    }

    @Test func boardReturnPreservesEachLanePositionAndRefocusesTheSelectedRun() {
        let runs: [JSONObject] = [
            ["id": "old-run", "status": "running"], ["id": "selected", "status": "running"],
            ["id": "other", "status": "awaiting_input"],
        ]
        let running = BoardLaneAnchor(cardID: "run-old-run")
        let waiting = BoardLaneAnchor(cardID: "run-other", atBottom: true)
        var presentation = BoardPresentation(leadingLane: .running,
                                             laneAnchors: [.running: running, .waiting: waiting],
                                             selectedID: "run-selected", returnFromLane: .running)
        func groups(_ runs: [JSONObject]) -> [(BoardLane, [BoardActivity])] {
            BoardLane.allCases.map { ($0, boardActivities(in: $0, snapshot: ["runs": runs])) }
        }

        #expect(presentation.restoreSelection(in: groups(runs)) == "run-selected")
        #expect(presentation.laneAnchors == [.running: running, .waiting: waiting])
        #expect(presentation.leadingLane == .running)
        #expect(presentation.restoreSelection(in: groups(runs)) == nil)

        var updated = runs
        updated[1]["status"] = "awaiting_input"
        presentation.returnFromLane = .running
        #expect(presentation.restoreSelection(in: groups(updated)) == "run-selected")
        #expect(presentation.leadingLane == .waiting)
        #expect(presentation.laneAnchors == [.running: running, .waiting: BoardLaneAnchor(cardID: "run-selected")])

        presentation.returnFromLane = .waiting
        #expect(presentation.restoreSelection(in: groups([])) == nil)
    }

    @Test func recoveryGroupsInterruptedRunsAndUncertainFollowUps() {
        let snapshot: JSONObject = [
            "conversations": [
                ["id": "one", "title": "Station sample", "engine": "current"],
                ["id": "another", "title": "Station label", "engine": "previous"],
            ],
            "runs": [
                ["id": "interrupted", "conversation_id": "one", "status": "interrupted", "engine": "current"],
                ["id": "failed", "conversation_id": "one", "status": "failed", "engine": "current"],
                ["id": "cancelled", "conversation_id": "one", "status": "cancelled", "engine": "current"],
                ["id": "finished", "conversation_id": "one", "status": "succeeded", "engine": "previous"],
                ["id": "reconciled", "conversation_id": "one", "status": "reconciled", "engine": "current"],
            ],
            "queue": [
                ["id": "linked", "conversation_id": "one", "run_id": "finished",
                 "status": "uncertain", "text": "Check tag"],
                ["id": "unlinked", "conversation_id": "another",
                 "status": "uncertain", "text": "Check station label"],
                ["id": "ready", "conversation_id": "one", "status": "queued", "text": "Check PDF"],
                ["id": "settled", "conversation_id": "one", "run_id": "reconciled",
                 "status": "reconciled", "text": "Check checksum"],
            ],
        ]
        let recovery = boardActivities(in: .recover, snapshot: snapshot)
        #expect(Set(recovery.map(\.id)) == [
            "run-interrupted", "run-failed", "run-cancelled", "queue-linked", "queue-unlinked",
        ])
        #expect(boardActivities(in: .finished, snapshot: snapshot).map(\.id) == [
            "run-reconciled", "run-finished",
        ])
        #expect(boardActivities(in: .queued, snapshot: snapshot).map(\.id) == ["queue-ready"])

        let linked = recovery.first { $0.id == "queue-linked" }
        #expect(linked?.conversationID == "one")
        #expect(linked?.runID == "finished")
        #expect(linked?.followUpID == "linked")
        let unlinked = recovery.first { $0.id == "queue-unlinked" }
        #expect(unlinked?.conversationID == "another")
        #expect(unlinked?.runID == nil)
        #expect(Set(boardActivities(in: .recover, snapshot: snapshot, engine: "previous").map(\.id)) == [
            "queue-linked", "queue-unlinked",
        ])
    }

    @Test func oldRunsKeepTheirEngineWhileTheConversationUsesTheNewRoute() throws {
        let snapshot: JSONObject = [
            "project": ["available": true],
            "conversations": [["id": "station", "title": "Station sample", "engine": "next"]],
            "runs": [
                ["id": "old", "conversation_id": "station", "engine": "original", "status": "succeeded",
                 "updated": 1_740_000_000],
                ["id": "new", "conversation_id": "station", "engine": "next", "status": "awaiting_input"],
            ],
            "engines": [["id": "original", "available": true], ["id": "next", "available": true]],
            "queue": [["id": "ready", "conversation_id": "station", "status": "queued", "text": "Check the report"]],
        ]
        let old = try #require(boardActivities(in: .finished, snapshot: snapshot).first)
        #expect(old.engineID == "original")
        #expect(old.conversationEngineID == "next")
        #expect(!old.updated.isEmpty)
        #expect(boardActivities(in: .queued, snapshot: snapshot).first?.engineID == "next")
        #expect(boardEngineChangeBlocker(old, snapshot: snapshot, phase: "online", isDemo: false) != nil)

        var updated = snapshot
        var runs = snapshot.rows("runs")
        runs[1]["status"] = "interrupted"
        updated["runs"] = runs
        #expect(boardEngineChangeBlocker(old, snapshot: updated, phase: "online", isDemo: false) != nil)
        runs[1]["status"] = "succeeded"
        updated["runs"] = runs
        #expect(boardEngineChangeBlocker(old, snapshot: updated, phase: "online", isDemo: false) == nil)
        #expect(boardEngineChangeBlocker(old, snapshot: updated, phase: "offline", isDemo: false) != nil)
        updated["conversations"] = [["id": "station", "engine": "next", "imported": true]]
        #expect(boardEngineChangeBlocker(old, snapshot: updated, phase: "online", isDemo: false) != nil)
    }

    @Test func boardStatusTracksTheHostAndIgnoresTheAgeOfHistoricalRuns() {
        let now = Date(timeIntervalSince1970: 1_740_000_000)
        let recent = now.addingTimeInterval(-1)
        #expect(BoardUpdateStatus(phase: "online", updated: recent, now: now) == .live)
        #expect(BoardUpdateStatus(phase: "online", updated: now.addingTimeInterval(-6), now: now) == .delayed)
        #expect(BoardUpdateStatus(phase: "offline", updated: recent, now: now) == .lastKnown)
    }

    @Test func fixtureEnginesAreOnlyAvailableForDemoHandoffs() throws {
        var snapshot: JSONObject = [
            "project": ["available": true],
            "conversations": [["id": "station", "engine": "codex"]],
            "runs": [["id": "one", "conversation_id": "station", "engine": "codex", "status": "succeeded"]],
            "engines": [
                ["id": "codex", "available": true],
                ["id": "claude", "available": false],
                ["id": "fixture-question", "available": true],
                ["id": "fixture-approval", "available": true],
            ],
        ]
        let real = try #require(boardActivities(in: .finished, snapshot: snapshot).first)
        #expect(boardEngineChangeBlocker(real, snapshot: snapshot, phase: "online", isDemo: false) != nil)
        snapshot["conversations"] = [["id": "station", "engine": "fixture-question"]]
        let demo = try #require(boardActivities(in: .finished, snapshot: snapshot).first)
        #expect(boardEngineChangeBlocker(demo, snapshot: snapshot, phase: "online", isDemo: true) == nil)
        #expect(handoffRoutes(in: snapshot, source: "fixture-question", isDemo: true).map(\.rowID) == ["fixture-approval"])
    }

    @Test func boardHandoffPrefillsOnlyTheOriginalUserTask() {
        let snapshot: JSONObject = [
            "runs": [
                ["id": "first", "conversation_id": "one"], ["id": "handoff", "conversation_id": "one"]
            ],
            "events": [
                ["run_id": "first", "kind": "user", "text": "Check the station label."],
                ["run_id": "first", "kind": "message", "text": "Engine output"],
                ["run_id": "handoff", "kind": "user", "text": "Previously shared file excerpt"],
            ],
        ]
        #expect(originalTask(in: snapshot, conversationID: "one") == "Check the station label.")
        #expect(originalTask(in: snapshot, conversationID: "missing").isEmpty)
    }
}
