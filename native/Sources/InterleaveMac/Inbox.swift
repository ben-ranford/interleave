import AppKit
import SwiftUI

struct InboxView: View {
    @EnvironmentObject private var host: HostModel
    @Binding var selectedID: String?
    let openConversation: (String, String?) -> Void
    let newRun: () -> Void
    @State private var filter: RequestFilter = .waiting
    @State private var review: RequestReview?
    @State private var receiptMessage = ""

    private enum RequestFilter: String, CaseIterable {
        case waiting = "Needs input"
        case completed = "Completed"
        case all = "All requests"
    }

    private var rows: [JSONObject] {
        host.snapshot.rows("requests").reversed().filter { request in
            switch filter {
            case .waiting: requestState(request) == "pending"
            case .completed: requestState(request) != "pending"
            case .all: true
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 755
            let selected = selectedID.flatMap { id in rows.first { $0.rowID == id } } ?? rows.first
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        ScreenHeading("Inbox", subtitle: "")
                        Picker("Requests", selection: $filter) {
                            ForEach(RequestFilter.allCases, id: \.self) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("Requests")
                        .frame(maxWidth: 310)
                        if !receiptMessage.isEmpty {
                            Label(receiptMessage, systemImage: "checkmark.circle")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        if rows.isEmpty {
                            emptyInbox
                        } else {
                            ForEach(rows, id: \.rowID) { request in
                                let chosen = selected?.rowID == request.rowID
                                Button {
                                    selectedID = request.rowID
                                } label: {
                                    requestRow(request, selected: chosen)
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                            }
                        }
                        if !wide, let selected {
                            inspector(selected, compact: true)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if wide {
                    Divider()
                    ScrollView {
                        if let selected {
                            inspector(selected, compact: false)
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                SectionLabel("Request inspector")
                                Text("Select a request to review its scope and destination.")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(19)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(width: 270)
                    .background(Color(nsColor: .underPageBackgroundColor).opacity(0.4))
                }
            }
        }
        .sheet(item: $review) { opened in
            RequestReviewSheet(review: opened) {
                receiptMessage = "Response saved. Check Receipts for delivery."
                review = nil
            }
            .environmentObject(host)
        }
        .onChange(of: selectedID) { _, value in
            guard let value, !rows.contains(where: { $0.rowID == value }),
                  host.snapshot.rows("requests").contains(where: { $0.rowID == value }) else { return }
            filter = .all
        }
    }

    private var emptyInbox: some View {
        ContentUnavailableView {
            Label(filter == .waiting ? "No pending requests" : "No matching requests", systemImage: "tray")
        } description: {
            if filter == .waiting {
                Text("Questions and approvals appear here during a run.")
            }
        } actions: {
            if filter == .waiting {
                Button("New Run…", action: newRun)
                    .disabled(host.phase != "online" || host.pending || host.busy
                              || !host.snapshot.obj("project").flag("available"))
            }
        }
        .padding(.vertical, 25)
    }

    private func requestRow(_ request: JSONObject, selected: Bool) -> some View {
        let question = request.text("kind") == "question"
        let state = requestState(request)
        let run = host.snapshot.rows("runs").first { $0.rowID == request.text("run_id") } ?? [:]
        let conversation = host.snapshot.rows("conversations")
            .first { $0.rowID == request.text("conversation_id") } ?? [:]
        let details = [conversation.text("title"), engineName(run.text("engine"), in: host.snapshot),
                       displayHostTime(request["created"])].filter { !$0.isEmpty }.joined(separator: " · ")
        return ShellRow(title: request.text("text"), subtitle: details,
                        icon: question ? "questionmark.bubble" : "hand.raised",
                        badge: state == "pending" ? (question ? "Question" : "Approval") : nativeStatus(state),
                        tint: nativeStatusColor(state), selected: selected)
    }

    private func inspector(_ request: JSONObject, compact: Bool) -> some View {
        let question = request.text("kind") == "question"
        let state = requestState(request)
        return VStack(alignment: .leading, spacing: 12) {
            SectionLabel("Request inspector")
            Text(question ? "Question" : "Approval request")
                .font(.title3.weight(.semibold))
            StatusPill(nativeStatus(state), tint: nativeStatusColor(state))
            Text(request.text("text"))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Divider()
            RequestScope(request: request, showDigest: false)
            if state == "pending" {
                Button(question ? "Reply" : "Review Approval") {
                    review = RequestReview(request: request, projectID: host.snapshot.obj("project").text("id"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.phase != "online" || host.pending || host.busy)
            }
            Button("Open Conversation") {
                openConversation(request.text("conversation_id"), request.text("run_id"))
            }
        }
        .padding(compact ? 14 : 19)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if compact {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .strokeBorder(Color(nsColor: .separatorColor))
            }
        }
    }
}

private struct RequestReview: Identifiable {
    let request: JSONObject
    let projectID: String
    var id: String { request.rowID }
}

private struct RequestScope: View {
    let request: JSONObject
    let showDigest: Bool

    var body: some View {
        LabeledContent("Target") {
            Text(request.text("target"))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        LabeledContent("Scope") {
            Text(request.text("scope"))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        if let expires = hostDate(request["expires"]) {
            LabeledContent("Expires") {
                Text(expires, format: .dateTime.month().day().hour().minute())
            }
        }
        if showDigest {
            VStack(alignment: .leading, spacing: 4) {
                SectionLabel("Request digest")
                Text(request.text("digest"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }
}

private struct RequestReviewSheet: View {
    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    let review: RequestReview
    let onSubmit: () -> Void
    @State private var option: Int?
    @State private var other = ""
    @State private var actionError = ""
    @State private var submitting = false
    @FocusState private var replyFocused: Bool

    private var request: JSONObject { review.request }
    private var question: Bool { request.text("kind") == "question" }
    private var options: [JSONObject] { request.rows("options") }
    private var response: String {
        if options.isEmpty || option == options.count {
            return other.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return option.map { options[$0].text("label") } ?? ""
    }

    private var isCurrent: Bool {
        guard host.snapshot.obj("project").text("id") == review.projectID,
              let current = host.snapshot.rows("requests").first(where: { $0.rowID == request.rowID })
        else { return false }
        return current.text("digest") == request.text("digest") && requestState(current) == "pending"
    }

    private var canSubmit: Bool {
        isCurrent && host.phase == "online" && !host.pending && !host.busy && !submitting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenHeading(question ? "Reply to question" : "Review approval",
                          subtitle: "Your response applies to this request only.")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(request.text("text"))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    RequestScope(request: request, showDigest: !question)
                    if question { replyInput }
                    if !question, !request.flag("approvable") {
                        Label("You can only deny requests from this engine.", systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    if !isCurrent {
                        Label("This request is no longer open. Check the Inbox for its current status.", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    if !actionError.isEmpty {
                        Label(actionError, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(idealHeight: question ? 230 : 210, maxHeight: 350)
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if question {
                    Button("Send Reply") { submit("answer", field: "text", value: response) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit || response.isEmpty)
                } else {
                    Button("Deny Request", role: .destructive) {
                        submit("decide", field: "decision", value: "deny")
                    }
                    .disabled(!canSubmit)
                    if request.flag("approvable") {
                        Button("Approve Once") { submit("decide", field: "decision", value: "approve") }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmit)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 510)
        .onAppear { replyFocused = question && options.isEmpty }
        .onChange(of: option) { _, value in
            if value == options.count { replyFocused = true }
        }
    }

    private var replyInput: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !options.isEmpty {
                Picker("Choose a reply", selection: $option) {
                    ForEach(Array(options.enumerated()), id: \.offset) { index, item in
                        let description = item.text("description")
                        Text(description.isEmpty ? item.text("label") : "\(item.text("label")) · \(description)")
                            .tag(Optional(index))
                    }
                    if request.flag("allow_other") {
                        Text("Other").tag(Optional(options.count))
                    }
                }
                .pickerStyle(.radioGroup)
            }
            if options.isEmpty || option == options.count {
                TextField("Your reply", text: $other, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                    .focused($replyFocused)
            }
        }
    }

    private func submit(_ action: String, field: String, value: String) {
        guard canSubmit else { return }
        submitting = true
        actionError = ""
        let fields: JSONObject = [
            "id": request.rowID,
            "run_id": request.text("run_id"),
            "conversation_id": request.text("conversation_id"),
            "digest": request.text("digest"),
            field: value,
        ]
        Task {
            defer { submitting = false }
            do {
                _ = try await host.command(action, fields)
                dismiss()
                onSubmit()
            } catch {
                if host.pending {
                    dismiss()
                } else {
                    actionError = error.localizedDescription
                }
            }
        }
    }
}
