import Testing
@testable import InterleaveMac

struct BoardTests {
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
        let unlinked = recovery.first { $0.id == "queue-unlinked" }
        #expect(unlinked?.conversationID == "another")
        #expect(unlinked?.runID == nil)
        #expect(Set(boardActivities(in: .recover, snapshot: snapshot, engine: "previous").map(\.id)) == [
            "queue-linked", "queue-unlinked",
        ])
    }
}
