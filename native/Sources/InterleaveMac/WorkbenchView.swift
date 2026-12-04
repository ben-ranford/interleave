import SwiftUI

struct WorkbenchView: View {
    let conversationID: String
    let runID: String?
    var openInbox: ((String) -> Void)?

    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var drafts: WorkbenchDrafts
    @Environment(\.colorScheme) private var scheme

    @State private var panel: Panel?
    @State private var showInspector = true
    @State private var failure = ""
    @State private var runConfirmation: RunConfirmation?

    private enum Panel: Identifiable {
        case inspector, files(String?), queue, receipts, handoff

        var id: String {
            switch self {
            case .inspector: "inspector"
            case .files(let path): "files/" + (path ?? "")
            case .queue: "queue"
            case .receipts: "receipts"
            case .handoff: "handoff"
            }
        }
    }

    private struct RunConfirmation: Identifiable {
        let action: String
        let id: String
        var isStop: Bool { action == "stop" }
    }

    private var conversation: JSONObject {
        host.snapshot.rows("conversations").first { $0.text("id") == conversationID } ?? [:]
    }

    private var runs: [JSONObject] {
        host.snapshot.rows("runs").filter { $0.text("conversation_id") == conversationID }
    }

    private var selectedRun: JSONObject {
        runs.first { $0.text("id") == runID } ?? runs.last ?? [:]
    }

    private var files: [JSONObject] {
        requestEvidenceFiles(in: host.snapshot, conversationID: conversationID, imported: conversation.flag("imported"))
    }

    private var handoffDraft: String {
        let scope = WorkbenchDrafts.Scope(project: host.snapshot.obj("project").text("id"), conversation: conversationID)
        let saved = conversation.text("draft")
        return drafts.restore(scope, saved: FollowUpDraft(
            text: saved, savedText: saved, revision: conversation.number("draft_rev")
        )).text
    }

    private var route: JSONObject {
        host.snapshot.rows("engines").first { $0.text("id") == conversation.text("engine") } ?? [:]
    }

    private var receiptRows: [JSONObject] {
        let ids = Set(runs.map { $0.text("id") })
        return host.snapshot.rows("receipts").filter { ids.contains($0.text("run_id")) }
    }

    private var liveBoundary: Bool {
        let latest = runs.last?.text("status") ?? ""
        return !activeDetailRuns.contains(latest) && latest != "interrupted"
    }

    var body: some View {
        Group {
            if conversation.isEmpty {
                ContentUnavailableView("Conversation unavailable", systemImage: "bubble.left.and.bubble.right")
            } else {
                GeometryReader { geometry in
                    let wide = geometry.size.width >= 830
                    HStack(spacing: 0) {
                        mainContent(compact: !wide)
                        if wide && showInspector {
                            Divider()
                            inspector.frame(width: 268)
                        }
                    }
                }
            }
        }
        .sheet(item: $panel) { selected in
            switch selected {
            case .inspector:
                VStack(spacing: 0) {
                    inspector
                    Divider()
                    HStack {
                        Spacer()
                        Button("Done") { panel = nil }.keyboardShortcut(.cancelAction)
                    }
                    .padding(14)
                }
                .frame(width: 415, height: 425)
            case .files(let path):
                FileInspectorView(files: files, readOnly: conversation.flag("imported"), initialPath: path)
            case .queue:
                QueueView(conversationID: conversationID)
            case .receipts:
                receipts
            case .handoff:
                HandoffView(
                    conversationID: conversationID,
                    source: conversation.text("engine"),
                    initialText: handoffDraft,
                    files: files.filter { ["text", "markdown", "html", "diff"].contains($0.text("kind")) }
                )
            }
        }
        .alert(item: $runConfirmation) { confirmation in
            Alert(
                title: Text(confirmation.isStop ? "Stop this run?" : "Reconcile this run?"),
                message: Text(confirmation.isStop
                              ? "Interleave will ask the selected engine to stop."
                              : "Check the outcome with the provider first. Interleave will record your review. It won’t resend the task."),
                primaryButton: confirmation.isStop
                    ? .destructive(Text("Stop Run")) { sendRunCommand(confirmation) }
                    : .default(Text("Confirm Reconciliation")) { sendRunCommand(confirmation) },
                secondaryButton: .cancel()
            )
        }
        .onChange(of: conversationID) {
            panel = nil
            runConfirmation = nil
            failure = ""
        }
    }

    private func mainContent(compact: Bool) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header(compact: compact)
                    if !failure.isEmpty { DetailError(message: failure) }
                    if runs.isEmpty {
                        Label("No run activity", systemImage: "clock").foregroundStyle(.secondary)
                    }
                    ForEach(runs, id: \.idForDetail) { run in
                        runTimeline(run, selected: run.text("id") == selectedRun.text("id"))
                            .id(run.rowID)
                    }
                    if !conversation.flag("imported") {
                        DraftEditor(projectID: host.snapshot.obj("project").text("id"), conversation: conversation)
                            .id(conversationID)
                    }
                    AdaptiveControls {
                        Button("View Files", systemImage: "doc") { showFiles() }
                        Button("Open Receipts", systemImage: "doc.text.magnifyingglass") { panel = .receipts }
                        if !conversation.flag("imported") {
                            Button("Open Queue", systemImage: "text.line.first.and.arrowtriangle.forward") { panel = .queue }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 940, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                if let runID, runs.count > 1 { scroll.scrollTo(runID, anchor: .top) }
            }
        }
        .background(.background)
    }

    private func header(compact: Bool) -> some View {
        let project = host.snapshot.obj("project")
        let status = selectedRun.text("status")
        let identifier = selectedRun.text("id")
        let uncertainQueue = host.snapshot.rows("queue").contains {
            $0.text("run_id") == identifier && $0.text("status") == "uncertain"
        }
        let destination = selectedRun.text("engine").isEmpty ? conversation.text("engine") : selectedRun.text("engine")
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text(conversation.text("title"))
                    .font(.largeTitle.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(compact || !showInspector ? "Show Inspector" : "Hide Inspector", systemImage: "sidebar.right") {
                    if compact { panel = .inspector } else { showInspector.toggle() }
                }
                .labelStyle(.iconOnly)
                .help(compact || !showInspector ? "Show inspector" : "Hide inspector")
            }
            Text([project.text("name"), project.text("host"), engineName(destination, in: host.snapshot)]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .foregroundStyle(.secondary)
                .font(.callout)
            AdaptiveControls {
                if !status.isEmpty { StatusPill(nativeStatus(status), tint: nativeStatusColor(status)) }
                if activeDetailRuns.contains(status) {
                    Button("Stop Run", systemImage: "stop.circle") {
                        runConfirmation = RunConfirmation(action: "stop", id: identifier)
                    }.disabled(!host.detailReady)
                }
                if reviewableDetailRuns.contains(status) || uncertainQueue {
                    Button("Reconcile", systemImage: "checkmark.circle") {
                        runConfirmation = RunConfirmation(action: "reconcile", id: identifier)
                    }.disabled(!host.detailReady)
                }
                if liveBoundary && !conversation.flag("imported") {
                    Button("Switch Engine", systemImage: "arrow.left.arrow.right") { panel = .handoff }
                        .disabled(!host.detailReady || !host.snapshot.rows("engines").contains {
                            $0.flag("available") && $0.text("id") != conversation.text("engine")
                        })
                }
            }
        }
    }

    private func runTimeline(_ run: JSONObject, selected: Bool) -> some View {
        let identifier = run.text("id")
        let events = WorkbenchEvent.group(host.snapshot.rows("events").filter { $0.text("run_id") == identifier })
        let requests = host.snapshot.rows("requests").filter {
            $0.text("run_id") == identifier && ["pending", "submitted", "uncertain"].contains($0.text("status"))
        }
        return VStack(alignment: .leading, spacing: 10) {
            if runs.count > 1 {
                AdaptiveControls {
                    SectionLabel(engineName(run.text("engine"), in: host.snapshot))
                    if selected {
                        StatusPill("Selected run", tint: workbenchAccent)
                    }
                }
            }
            ForEach(events) { event in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(event.author(engine: engineName(run.text("engine"), in: host.snapshot)))
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if event.created > 0 {
                            Text(Date(timeIntervalSince1970: event.created), style: .time)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    Text(event.text).font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .detailCard(background: event.surface.color(in: scheme))
            }
            ForEach(requests, id: \.idForDetail) { request in
                VStack(alignment: .leading, spacing: 8) {
                    Text(request.text("kind") == "question" ? "Question" : "Approval request")
                        .font(.headline)
                    Text(request.text("text"))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    AdaptiveControls {
                        let state = requestState(request)
                        StatusPill(nativeStatus(state), tint: nativeStatusColor(state))
                        if let openInbox {
                            Button("Open Request in Inbox") { openInbox(request.rowID) }
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .detailCard()
            }
        }
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SectionLabel("Session Inspector")
                Text(conversation.text("title")).font(.title3.bold())
                if !selectedRun.isEmpty {
                    StatusPill(nativeStatus(selectedRun.text("status")), tint: nativeStatusColor(selectedRun.text("status")))
                }
                Text(route.detailEngineLabel).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Divider()
                SectionLabel("Files")
                if files.isEmpty {
                    Text("No files in this conversation.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(Array(files.prefix(4)), id: \.pathForDetail) { file in
                    Button {
                        showFiles(file.text("path"))
                    } label: {
                        Label(file.text("path"), systemImage: "doc")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help(file.text("path"))
                }
                if !files.isEmpty {
                    Button("View All Files") {
                        showFiles()
                    }
                }
                Divider()
                if !conversation.flag("imported") {
                    SectionLabel("Follow-up")
                    let queued = host.snapshot.rows("queue").filter {
                        $0.text("conversation_id") == conversationID && $0.text("status") == "queued"
                    }.count
                    Text(queued == 1 ? "1 follow-up queued" : "\(queued) follow-ups queued")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Open Queue") { panel = .queue }
                }
                Button("View Receipts") { panel = .receipts }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .background(scheme == .light ? Color(red: 0.965, green: 0.969, blue: 0.984) : Color(nsColor: .underPageBackgroundColor))
    }

    private func showFiles(_ path: String? = nil) {
        panel = .files(path)
    }

    private var receipts: some View {
        ReceiptView(rows: receiptRows)
    }

    private func sendRunCommand(_ confirmation: RunConfirmation) {
        failure = ""
        Task {
            do {
                _ = try await host.command(confirmation.action, ["run_id": confirmation.id])
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    var idForDetail: String { text("id") }
    var pathForDetail: String { text("path") }
}

struct WorkbenchEvent: Identifiable {
    let id: Int
    let kind: String
    var text: String
    let created: TimeInterval

    var surface: TimelineSurface {
        switch kind {
        case "user", "prompt": .operatorMessage
        case "message": .harnessReply
        default: .hostEvent
        }
    }

    func author(engine: String) -> String {
        switch kind {
        case "user", "prompt": "You"
        case "message": engine
        case "question": "Question"
        case "approval": "Approval request"
        case "decision": "Decision"
        case "artifact": "Artifact"
        default: "Host"
        }
    }

    static func group(_ events: [JSONObject]) -> [Self] {
        var grouped: [Self] = []
        for event in events where !event.text("text").isEmpty {
            let kind = event.text("kind")
            if kind == "message", grouped.last?.kind == kind {
                grouped[grouped.count - 1].text += event.text("text")
            } else {
                grouped.append(WorkbenchEvent(
                    id: event.number("id"),
                    kind: kind,
                    text: event.text("text"),
                    created: (event["created"] as? NSNumber)?.doubleValue ?? 0
                ))
            }
        }
        return grouped
    }
}

enum TimelineSurface {
    case operatorMessage, harnessReply, hostEvent

    func color(in scheme: ColorScheme) -> Color {
        switch (self, scheme) {
        case (.operatorMessage, .light): Color(red: 236/255, green: 234/255, blue: 1)
        case (.harnessReply, .light): Color(red: 251/255, green: 250/255, blue: 252/255)
        case (.hostEvent, .light): Color(red: 243/255, green: 242/255, blue: 245/255)
        case (.operatorMessage, .dark): Color(red: 48/255, green: 45/255, blue: 68/255)
        case (.harnessReply, .dark): Color(red: 37/255, green: 36/255, blue: 44/255)
        case (.hostEvent, .dark): Color(red: 31/255, green: 30/255, blue: 36/255)
        @unknown default: Color(nsColor: .controlBackgroundColor)
        }
    }
}

struct ReceiptView: View {
    let rows: [JSONObject]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DetailSheetHeader(title: "Receipts", description: "")
            if rows.isEmpty {
                ContentUnavailableView("No receipts yet", systemImage: "doc.text")
            } else {
                List(rows.reversed(), id: \.idForDetail) { receipt in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(receipt.text("kind").capitalized).font(.headline)
                            Spacer()
                            StatusPill(nativeStatus(receipt.text("status")), tint: nativeStatusColor(receipt.text("status")))
                        }
                        Text(receipt.text("text")).font(.callout).textSelection(.enabled)
                        if let created = receipt["created"] as? NSNumber {
                            Text(Date(timeIntervalSince1970: created.doubleValue), format: .dateTime.month().day().hour().minute().second())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 550, height: 450)
    }
}
