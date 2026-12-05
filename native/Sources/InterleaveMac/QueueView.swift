import SwiftUI

struct FollowUpDraft: Equatable {
    var text: String
    var savedText: String
    var revision: Int

    var hasChanges: Bool { text != savedText }
}

@MainActor
final class WorkbenchDrafts: ObservableObject {
    struct Scope: Hashable {
        let project: String
        let conversation: String
    }

    @Published private var drafts: [Scope: FollowUpDraft] = [:]
    private var submissions: [Scope: FollowUpDraft] = [:]

    var hasUnsavedChanges: Bool { !drafts.isEmpty || !submissions.isEmpty }

    func restore(_ scope: Scope, saved: FollowUpDraft) -> FollowUpDraft {
        guard let draft = drafts[scope], draft.text != saved.text else { return saved }
        return draft
    }

    func update(_ draft: FollowUpDraft, for scope: Scope) {
        guard !scope.project.isEmpty, !scope.conversation.isEmpty else { return }
        drafts[scope] = draft.hasChanges || submissions[scope] != nil ? draft : nil
    }

    func begin(_ submitted: FollowUpDraft, for scope: Scope) -> Bool {
        guard submissions[scope] == nil else { return false }
        submissions[scope] = submitted
        return true
    }

    func finish(_ submitted: FollowUpDraft, saved: FollowUpDraft, for scope: Scope) {
        guard submissions[scope] == submitted else { return }
        submissions.removeValue(forKey: scope)
        guard let newer = drafts[scope] else { return }
        if newer == submitted {
            remove(scope)
        } else if newer.revision == submitted.revision && newer.savedText == submitted.savedText {
            // The command replaced this draft's base. Keep text entered after submission.
            update(FollowUpDraft(text: newer.text, savedText: saved.text, revision: saved.revision), for: scope)
        }
    }

    func fail(_ submitted: FollowUpDraft, for scope: Scope) {
        guard submissions[scope] == submitted else { return }
        submissions.removeValue(forKey: scope)
        if let draft = drafts[scope] { update(draft, for: scope) }
    }

    func remove(_ scope: Scope) {
        drafts.removeValue(forKey: scope)
    }
}

struct DraftEditor: View {
    let projectID: String
    var conversation: JSONObject

    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var drafts: WorkbenchDrafts
    @State private var errorMessage = ""
    @State private var saving = false

    private var id: String { conversation.text("id") }
    private var scope: WorkbenchDrafts.Scope { .init(project: projectID, conversation: id) }
    private var hostRevision: Int { conversation.number("draft_rev") }
    private var draft: FollowUpDraft { drafts.restore(scope, saved: saved) }
    private var conflicted: Bool { draft.revision != hostRevision }

    private var saved: FollowUpDraft {
        let text = conversation.text("draft")
        return FollowUpDraft(text: text, savedText: text, revision: hostRevision)
    }

    private var input: Binding<String> {
        Binding(
            get: { draft.text },
            set: {
                var updated = draft
                updated.text = $0
                drafts.update(updated, for: scope)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Follow-up draft").font(.headline)
            TextEditor(text: input)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: 76)
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 6))
                .accessibilityLabel("Follow-up draft")
            Text("Queued follow-ups wait for you to send them.")
                .font(.caption).foregroundStyle(.secondary)
            if conflicted {
                DetailError(message: "The saved draft changed. Review it before replacing it.")
                DisclosureGroup("Compare with saved draft") {
                    DetailReviewText(text: saved.text).frame(height: 65)
                    AdaptiveControls {
                        Button("Use Saved Draft") {
                            drafts.remove(scope)
                            errorMessage = ""
                        }
                        Button("Keep My Draft") {
                            drafts.update(FollowUpDraft(text: draft.text, savedText: saved.text, revision: hostRevision), for: scope)
                            errorMessage = ""
                        }
                    }
                }
            }
            if !errorMessage.isEmpty { DetailError(message: errorMessage) }
            AdaptiveControls {
                Button("Queue Follow-up") { save(queue: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!host.detailReady || conflicted || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Save Draft") { save(queue: false) }
                    .disabled(!host.detailReady || !draft.hasChanges || conflicted)
                if draft.hasChanges { Text("Unsaved draft").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .detailCard()
        .disabled(saving)
    }

    private func save(queue: Bool) {
        let submitted = draft
        let scope = scope
        guard drafts.begin(submitted, for: scope) else { return }
        let fields: JSONObject = ["conversation_id": id, "text": submitted.text, "expected_rev": submitted.revision]
        saving = true
        errorMessage = ""
        Task {
            defer { saving = false }
            do {
                let result = try await host.command(queue ? "enqueue" : "draft", fields)
                let current = queue ? "" : submitted.text
                let revision = queue ? submitted.revision + 1 : result.number("draft_rev")
                drafts.finish(submitted, saved: FollowUpDraft(text: current, savedText: current, revision: revision), for: scope)
            } catch {
                drafts.fail(submitted, for: scope)
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct QueueView: View {
    let conversationID: String
    var selectedID: String?

    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var review: QueueReview?
    @State private var failure = ""

    private var conversation: JSONObject {
        host.snapshot.rows("conversations").first { $0.text("id") == conversationID } ?? [:]
    }

    private var rows: [JSONObject] {
        host.snapshot.rows("queue").filter { $0.text("conversation_id") == conversationID }
    }

    private var queued: [String] {
        rows.filter { $0.text("status") == "queued" }.map { $0.text("id") }
    }

    private var paused: Bool {
        let last = host.snapshot.rows("runs").last { $0.text("conversation_id") == conversationID }
        return Self.dispatchPaused(after: last)
    }

    static func dispatchPaused(after lastRun: JSONObject?) -> Bool {
        lastRun.map { !["succeeded", "ended", "reconciled"].contains($0.text("status")) } ?? false
    }

    private var uncertain: Bool {
        rows.contains { ["uncertain", "dispatching"].contains($0.text("status")) }
    }

    private var engine: JSONObject {
        host.snapshot.rows("engines").first { $0.text("id") == conversation.text("engine") } ?? [:]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DetailSheetHeader(title: "Follow-up Queue", description: conversation.text("title"))
            if paused || uncertain {
                Label("Wait for this run to finish, or review its outcome if it was interrupted.", systemImage: "pause.circle")
                    .font(.callout)
            } else if !queued.isEmpty, !engine.flag("available") {
                Text("The assigned engine is unavailable.").foregroundStyle(.secondary)
            }
            if !failure.isEmpty { DetailError(message: failure) }
            if rows.isEmpty {
                ContentUnavailableView("No queued follow-ups", systemImage: "tray")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    List(rows, id: \.idForDetail) { row in
                        queueRow(row).id(row.rowID)
                    }
                    .onAppear {
                        if let selectedID { scroll.scrollTo(selectedID, anchor: .center) }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 620, height: 460)
        .sheet(item: $review) { draft in
            QueueReviewSheet(
                review: draft,
                conversationID: conversationID
            )
        }
    }

    private func queueRow(_ row: JSONObject) -> some View {
        let id = row.text("id")
        let status = row.text("status")
        return VStack(alignment: .leading, spacing: 8) {
            if id == selectedID { SectionLabel("Selected follow-up") }
            HStack(alignment: .firstTextBaseline) {
                Text(row.text("text")).font(.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                StatusPill(nativeStatus(status), tint: nativeStatusColor(status))
            }
            if status == "queued" {
                AdaptiveControls {
                    Button("Move Up", systemImage: "arrow.up") { move(id, direction: "up") }
                        .labelStyle(.iconOnly)
                        .disabled(!host.detailReady || id == queued.first)
                        .help("Move up")
                    Button("Move Down", systemImage: "arrow.down") { move(id, direction: "down") }
                        .labelStyle(.iconOnly)
                        .disabled(!host.detailReady || id == queued.last)
                        .help("Move down")
                    Button("Edit") { review = QueueReview(kind: .edit, row: row) }
                        .disabled(!host.detailReady)
                    Button("Remove", role: .destructive) { review = QueueReview(kind: .remove, row: row) }
                        .disabled(!host.detailReady)
                    Button("Review Dispatch") {
                        let project = host.snapshot.obj("project")
                        review = QueueReview(kind: .dispatch, row: row, route: engine,
                                             project: [project.text("name"), project.text("host")]
                                                .filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!host.detailReady || !engine.flag("available") || paused || uncertain || id != queued.first)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 5)
    }

    private func move(_ id: String, direction: String) {
        failure = ""
        Task {
            do {
                _ = try await host.command("queue_move", ["id": id, "direction": direction])
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct QueueReview: Identifiable {
    enum Kind: String {
        case edit, remove, dispatch

        var title: String {
            switch self {
            case .edit: "Edit follow-up"
            case .remove: "Remove follow-up"
            case .dispatch: "Dispatch follow-up"
            }
        }

        var actionTitle: String {
            switch self {
            case .edit: "Save Follow-up"
            case .remove: "Remove Follow-up"
            case .dispatch: "Dispatch"
            }
        }
    }

    var id: String { row.text("id") }
    var kind: Kind
    var row: JSONObject
    var route: JSONObject = [:]
    var project = ""

    var dispatchFields: JSONObject {
        [
            "id": id,
            "expected_text": row.text("text"),
            "expected_engine": route.text("id"),
            "expected_account": route.text("account"),
            "expected_model": route.text("model")
        ]
    }
}

private struct QueueReviewSheet: View {
    let review: QueueReview
    let conversationID: String

    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var failure = ""

    private var changed: Bool {
        guard let live = host.snapshot.rows("queue").first(where: { $0.text("id") == review.id }),
              live.text("status") == "queued",
              live.text("text") == review.row.text("text")
        else { return true }
        guard review.kind == .dispatch else { return false }
        let currentConversation = host.snapshot.rows("conversations").first { $0.text("id") == conversationID }
        guard currentConversation?.text("engine") == review.route.text("id"),
              let engine = host.snapshot.rows("engines").first(where: { $0.text("id") == review.route.text("id") })
        else { return true }
        return !engine.flag("available") || engine.text("account") != review.route.text("account")
                || engine.text("model") != review.route.text("model")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DetailSheetHeader(title: review.kind.title, description: review.kind == .dispatch ? review.project : "")
            if review.kind == .dispatch {
                Text(review.route.detailEngineLabel).font(.headline)
            }
            if review.kind == .edit {
                TextEditor(text: $draft)
                    .font(.body)
                    .border(.quaternary)
                    .accessibilityLabel("Follow-up text")
            } else {
                DetailReviewText(text: review.row.text("text"))
            }
            if changed { DetailError(message: "The follow-up or engine settings changed. Close this window and review it again.") }
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(review.kind.actionTitle, role: review.kind == .remove ? .destructive : nil) { apply() }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        !host.detailReady || changed ||
                        (review.kind == .edit && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    )
            }
        }
        .padding(24)
        .frame(width: 510, height: 325)
        .onAppear { draft = review.row.text("text") }
    }

    private func apply() {
        let action: String
        var fields: JSONObject = ["id": review.id]
        switch review.kind {
        case .edit:
            action = "queue_edit"
            fields["text"] = draft
            fields["expected_text"] = review.row.text("text")
        case .remove:
            action = "queue_remove"
        case .dispatch:
            action = "dispatch"
            fields = review.dispatchFields
        }
        failure = ""
        Task {
            do {
                _ = try await host.command(action, fields)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
