import Foundation
import Testing
@testable import InterleaveMac

struct DetailTests {
    @Test func testTimelineCombinesOnlyAdjacentStreamingChunks() {
        let events: [JSONObject] = [
            ["id": 1, "kind": "user", "text": "Read station.json", "created": 1.2],
            ["id": 2, "kind": "message", "text": "Seven", "created": 2.2],
            ["id": 3, "kind": "message", "text": " records.", "created": 2.3],
            ["id": 4, "kind": "status", "text": "Provider event", "created": 2.4],
            ["id": 5, "kind": "message", "text": "Done.", "created": 2.5]
        ]
        let timeline = WorkbenchEvent.group(events)

        #expect(timeline.map(\.id) == [1, 2, 4, 5])
        #expect(timeline.map(\.text) == ["Read station.json", "Seven records.", "Provider event", "Done."])
        #expect(timeline[1].created == 2.2)
        #expect(timeline[1].author(engine: "Fixture") == "Fixture")
        #expect(timeline.map(\.surface) == [.operatorMessage, .harnessReply, .hostEvent, .harnessReply])
    }

    @Test func reviewRequiresTheSamePendingRequestInTheSameProject() {
        let request: JSONObject = [
            "id": "request", "run_id": "run", "conversation_id": "conversation",
            "digest": "original", "status": "pending", "expires": 30,
        ]
        let review = RequestReview(request: request, projectID: "project")
        let now = Date(timeIntervalSince1970: 20)
        let snapshot: JSONObject = ["project": ["id": "project"], "requests": [request]]
        #expect(review.isCurrent(in: snapshot, now: now))
        #expect(!review.isCurrent(in: snapshot, now: Date(timeIntervalSince1970: 30)))

        for update in [
            ["status": "denied"], ["digest": "revised"], ["run_id": "unrelated"],
            ["conversation_id": "unrelated"],
        ] {
            let current = request.merging(update) { _, new in new }
            let reloaded: JSONObject = ["project": ["id": "project"], "requests": [current]]
            #expect(!review.isCurrent(in: reloaded, now: now))
        }
        #expect(!review.isCurrent(in: ["project": ["id": "other"], "requests": [request]], now: now))
    }

    @Test func decisionReceiptsAndFilesKeepTheirActualOwners() {
        let request: JSONObject = ["id": "request", "run_id": "run"]
        let snapshot: JSONObject = [
            "receipts": [
                ["id": "accepted", "kind": "decision", "request_id": "request", "run_id": "run"],
                ["id": "other-request", "kind": "decision", "request_id": "other", "run_id": "run"],
                ["id": "unrelated-run", "kind": "decision", "request_id": "request", "run_id": "other"],
                ["id": "dispatch", "kind": "dispatch", "request_id": "request", "run_id": "run"],
                ["id": "finished", "kind": "decision", "request_id": "request", "run_id": "run"],
            ],
            "artifacts": [
                ["id": "working-copy", "path": "station.diff"],
                ["id": "imported", "path": "station.diff", "conversation_id": "conversation"],
                ["id": "unrelated", "path": "station.diff", "conversation_id": "other"],
            ],
        ]
        #expect(requestDecisionReceipts(request, in: snapshot).map(\.rowID) == ["accepted", "finished"])
        #expect(requestEvidenceFiles(in: snapshot, conversationID: "conversation", imported: false).map(\.rowID) == ["working-copy"])
        #expect(requestEvidenceFiles(in: snapshot, conversationID: "conversation", imported: true).map(\.rowID) == ["imported"])
    }

    @Test func testHTMLPreviewKeepsPassiveTextAndDropsActiveContent() {
        let html = """
        <!doctype html><head><title>Hidden</title></head>
        <h1>Station &amp; notes</h1>
        <style>.hide {display:none}</style>
        <p>Count: <a href="https://example.invalid/no">7</a></p>
        <img src="https://example.invalid/image"><script>alert(1)</script>
        <svg><text>Hidden SVG text</text></svg>
        <pre>&lt;tag&gt; &quot;label&quot; &#x2713;</pre>
        """
        #expect(FilePreviewBlock.html(html) == [
            .init(kind: .heading, text: "Station & notes"),
            .init(kind: .paragraph, text: "Count: 7"),
            .init(kind: .code, text: "<tag> \"label\" ✓")
        ])
    }

    @Test func testMarkdownHandlesHashHeadingsAndUnclosedCodeFences() {
        let codeFence = String(repeating: "\u{0060}", count: 3)
        let markdown = "# Station\n\nSeven records\n\n\(codeFence)json\n[7]"

        #expect(FilePreviewBlock.markdown(markdown) == [
            .init(kind: .heading, text: "Station"),
            .init(kind: .paragraph, text: "Seven records"),
            .init(kind: .code, text: "[7]")
        ])
    }

    @MainActor @Test func testDraftReopensWithExactTextAndRevisionForOnlyItsConversationAndProject() {
        let drafts = WorkbenchDrafts()
        let scope = WorkbenchDrafts.Scope(project: "first-project", conversation: "first-conversation")
        let pending = FollowUpDraft(text: "  Unsaved text\n", savedText: "Original", revision: 2)
        let newer = FollowUpDraft(text: "Newer host edit", savedText: "Newer host edit", revision: 3)

        drafts.update(pending, for: scope)
        #expect(drafts.restore(scope, saved: newer) == pending)
        #expect(drafts.restore(.init(project: "second-project", conversation: scope.conversation), saved: newer) == newer)
        #expect(drafts.restore(.init(project: scope.project, conversation: "second-conversation"), saved: newer) == newer)
        drafts.remove(scope)
        #expect(drafts.restore(scope, saved: newer) == newer)
    }

    @MainActor @Test func testDraftCompletionKeepsEditsMadeDuringSaveOrQueue() {
        let drafts = WorkbenchDrafts()
        let scope = WorkbenchDrafts.Scope(project: "project", conversation: "conversation")
        let submitted = FollowUpDraft(text: "Queued or saved", savedText: "Original", revision: 2)
        let newer = FollowUpDraft(text: "Edited after submission", savedText: "Original", revision: 2)

        for hostText in [submitted.text, ""] {
            drafts.update(submitted, for: scope)
            #expect(drafts.begin(submitted, for: scope))
            drafts.update(newer, for: scope)
            let confirmed = FollowUpDraft(text: hostText, savedText: hostText, revision: 3)
            drafts.finish(submitted, saved: confirmed, for: scope)
            #expect(drafts.restore(scope, saved: confirmed) == FollowUpDraft(
                text: newer.text, savedText: hostText, revision: 3
            ))
        }

        drafts.update(submitted, for: scope)
        #expect(drafts.begin(submitted, for: scope))
        drafts.update(FollowUpDraft(text: "Original", savedText: "Original", revision: 2), for: scope)
        let confirmed = FollowUpDraft(text: submitted.text, savedText: submitted.text, revision: 3)
        drafts.finish(submitted, saved: confirmed, for: scope)
        #expect(drafts.restore(scope, saved: confirmed).text == "Original")

        drafts.update(submitted, for: scope)
        #expect(drafts.begin(submitted, for: scope))
        drafts.finish(submitted, saved: confirmed, for: scope)
        #expect(drafts.restore(scope, saved: confirmed) == confirmed)
    }

    @MainActor
    @Test func testFinishedFixtureCanReviewAndDispatchQueuedFollowUp() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let source = URL(fileURLWithPath: #filePath)
        let repository = (0..<4).reduce(source) { path, _ in path.deletingLastPathComponent() }
        let model = try harness.model(
            command: #"exec /usr/bin/env python3 -m interleave "$@""#,
            extra: ["PYTHONPATH": repository.path]
        )
        defer { model.disconnect() }
        model.startDemo()
        try await waitForDemo { model.phase == "online" }
        let route = try #require(model.snapshot.rows("engines").first { $0.text("id") == "fixture-question" })
        var start: JSONObject = ["engine": route.text("id"), "text": "Review the first station."]
        start.merge(route.detailEngineRoute) { _, new in new }
        let first = try await model.command("start", start)
        let conversation = first.text("conversation_id")
        let run = first.text("run_id")
        try await waitForDemo {
            model.snapshot.rows("requests").contains { $0.text("run_id") == run && $0.text("status") == "pending" }
        }
        let question = try #require(model.snapshot.rows("requests").first { $0.text("run_id") == run })
        _ = try await model.command("answer", [
            "id": question.text("id"), "run_id": run, "conversation_id": conversation,
            "digest": question.text("digest"), "text": "Juniper"
        ])
        try await waitForDemo {
            model.snapshot.rows("runs").contains { $0.text("id") == run && $0.text("status") == "succeeded" }
        }
        let finished = try #require(model.snapshot.rows("runs").last { $0.text("conversation_id") == conversation })
        #expect(!QueueView.dispatchPaused(after: finished))

        let queued = try await model.command("enqueue", [
            "conversation_id": conversation, "text": "Review the next station.", "expected_rev": 0
        ])
        let row = try #require(model.snapshot.rows("queue").first { $0.text("id") == queued.text("id") })
        let review = QueueReview(kind: .dispatch, row: row, route: route)
        let next = try await model.command("dispatch", review.dispatchFields)
        #expect(next.text("conversation_id") == conversation)
        #expect(!next.text("run_id").isEmpty && next.text("run_id") != run)
        try await waitForDemo {
            model.snapshot.rows("requests").contains { $0.text("run_id") == next.text("run_id") }
        }
    }

    @MainActor private func waitForDemo(_ predicate: () -> Bool) async throws {
        for _ in 0..<160 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out while waiting for a fixture state.")
        throw HostError.invalidResponse
    }

    @Test func testFileInspectorOpensTheRequestedPathAtPageOne() {
        let files: [JSONObject] = [["path": "README.md"], ["path": "station.diff"]]
        #expect(FilePreviewLocation(requestedPath: "station.diff", files: files) == .init(path: "station.diff", page: 1))
        #expect(FilePreviewLocation(requestedPath: nil, files: files) == .init(path: "README.md", page: 1))
        #expect(FilePreviewLocation(requestedPath: nil, files: []) == .init(path: nil, page: 1))
    }

    @Test func filePreviewRequiresBothTheListedPathAndItsActualSource() throws {
        let workingCopy: JSONObject = ["path": "station.diff", "text": "current working copy"]
        let archived: JSONObject = [
            "path": "station.diff", "text": "archived copy", "conversation_id": "archive"
        ]
        let currentSource = FilePreviewSource(workingCopy)
        let archiveSource = FilePreviewSource(archived)

        try currentSource.validate(workingCopy)
        try archiveSource.validate(archived)
        #expect(throws: HostError.self) { try currentSource.validate(archived) }
        #expect(throws: HostError.self) { try archiveSource.validate(workingCopy) }
        #expect(throws: HostError.self) {
            try archiveSource.validate(["path": "other.diff", "conversation_id": "archive"])
        }
        #expect(throws: HostError.self) {
            try archiveSource.validate(["path": "station.diff", "conversation_id": "unrelated"])
        }
    }

    @Test func testArchiveEncodingPreservesUnicodeInHostSizedASCII() throws {
        let archive = """
        {"format":"interleave-archive-v1","conversations":[{"title":"澳洲 ○ 😀","events":[]}],"artifacts":[]}
        """
        let encoded = try ArchiveReviewEncoding.encode(archive)
        #expect(encoded.allSatisfy { $0 < 128 })
        let decoded = try JSONSerialization.jsonObject(with: encoded)
        let document = try #require(decoded as? JSONObject)
        #expect(document.rows("conversations").first?.text("title") == "澳洲 ○ 😀")
    }
}
