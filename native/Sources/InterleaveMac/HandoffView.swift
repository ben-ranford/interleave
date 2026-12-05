import SwiftUI

struct HandoffView: View {
    let conversationID: String
    var taskFallback = ""
    var onStart: ((String) -> Void)?

    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var drafts: WorkbenchDrafts
    @Environment(\.dismiss) private var dismiss
    @State private var destination = ""
    @State private var text = ""
    @State private var paths: Set<String> = []
    @State private var prepared: PreparedHandoff?
    @State private var failure = ""

    private struct PreparedHandoff {
        let fields: JSONObject
        let preview: JSONObject
    }

    private var conversation: JSONObject {
        host.snapshot.rows("conversations").first { $0.rowID == conversationID } ?? [:]
    }

    private var source: String { conversation.text("engine") }

    private var runBlocker: String? {
        let latest = host.snapshot.rows("runs").last { $0.text("conversation_id") == conversationID }
        return handoffRunBlocker(latest?.text("status") ?? "")
    }

    private var canSwitch: Bool {
        host.detailReady && host.snapshot.obj("project").flag("available")
            && !conversation.isEmpty && !conversation.flag("imported") && runBlocker == nil
    }

    private var files: [JSONObject] {
        requestEvidenceFiles(in: host.snapshot, conversationID: conversationID, imported: conversation.flag("imported"))
            .filter { ["text", "markdown", "html", "diff"].contains($0.text("kind")) }
    }

    private var alternatives: [JSONObject] {
        handoffRoutes(in: host.snapshot, source: source, isDemo: host.isDemoWorkspace)
    }

    private var route: JSONObject {
        alternatives.first { $0.text("id") == destination } ?? [:]
    }

    private var project: String {
        let item = host.snapshot.obj("project")
        return [item.text("name"), item.text("host")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let prepared {
                review(prepared)
            } else {
                configure
            }
        }
        .padding(24)
        .frame(width: 600, height: 460)
        .onAppear {
            let scope = WorkbenchDrafts.Scope(project: host.snapshot.obj("project").rowID, conversation: conversationID)
            let saved = conversation.text("draft")
            let draft = drafts.restore(scope, saved: FollowUpDraft(
                text: saved, savedText: saved, revision: conversation.number("draft_rev")
            )).text
            text = draft.isEmpty ? taskFallback : draft
            destination = alternatives.first?.text("id") ?? ""
        }
    }

    private var configure: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Change Engine", description: project)
            LabeledContent("Current engine", value: engineName(source, in: host.snapshot))
            Picker("New engine", selection: $destination) {
                Text("Choose an engine").tag("")
                ForEach(alternatives, id: \.idForDetail) { engine in
                    Text(engine.detailEngineLabel).tag(engine.text("id"))
                }
            }
            Text("Task for the new engine").font(.headline)
            TextEditor(text: $text)
                .frame(height: 75)
                .border(.quaternary)
                .accessibilityLabel("Task for the new engine")
            Text("Include file excerpts").font(.headline)
            if files.isEmpty {
                Text("No supported project files.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(files, id: \.pathForDetail) { file in
                    let path = file.text("path")
                    Toggle(path, isOn: Binding(
                        get: { paths.contains(path) },
                        set: { selected in
                            if selected { paths.insert(path) } else { paths.remove(path) }
                        }
                    ))
                    .disabled(!paths.contains(path) && paths.count >= 10)
                }
            }
            if let runBlocker { DetailError(message: runBlocker) }
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Review Engine Change") { prepare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSwitch || route.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func review(_ item: PreparedHandoff) -> some View {
        let destination = item.preview.text("engine")
        let label = engineName(destination, in: host.snapshot)
        let reviewedRoute = [label, item.preview.text("account"), item.preview.text("model")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let changed = source != item.preview.text("source_engine")
            || route.text("id") != destination
            || route.text("account") != item.preview.text("account")
            || route.text("model") != item.preview.text("model")
        return VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Review Engine Change", description: project)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("Send to") {
                        Text(reviewedRoute).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(item.preview.text("text"))
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 6))
                    if let excluded = item.preview["exclusions"] as? [String], !excluded.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Excluded from this run").font(.headline)
                            ForEach(excluded, id: \.self) { value in
                                Label(value, systemImage: "minus").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if changed { DetailError(message: "The engine, account, or model changed. Go back to review it again.") }
            if let runBlocker { DetailError(message: runBlocker) }
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Button("Back") {
                    prepared = nil
                    failure = ""
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Run") { commit(item) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSwitch || changed)
            }
        }
    }

    private func prepare() {
        var fields: JSONObject = [
            "conversation_id": conversationID, "engine": destination,
            "text": text, "paths": paths.sorted()
        ]
        fields.merge(route.detailEngineRoute) { _, new in new }
        failure = ""
        Task {
            do {
                let preview = try await host.command("handoff_preview", fields)
                prepared = PreparedHandoff(fields: fields, preview: preview)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func commit(_ item: PreparedHandoff) {
        var fields = item.fields
        fields["digest"] = item.preview.text("digest")
        failure = ""
        Task {
            do {
                let result = try await host.command("handoff_commit", fields)
                onStart?(result.text("run_id"))
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

func handoffRunBlocker(_ latestStatus: String) -> String? {
    if activeDetailRuns.contains(latestStatus) { return "You can change engines when the current run ends." }
    if latestStatus == "interrupted" { return "Review the interrupted run before changing engines." }
    return nil
}

func handoffRoutes(in snapshot: JSONObject, source: String, isDemo: Bool) -> [JSONObject] {
    snapshot.rows("engines").filter { engine in
        engine.rowID != source && engine.flag("available") && engine.rowID.hasPrefix("fixture-") == isDemo
    }
}

func originalTask(in snapshot: JSONObject, conversationID: String) -> String {
    guard !conversationID.isEmpty,
          let firstRun = snapshot.rows("runs").first(where: { $0.text("conversation_id") == conversationID })
    else { return "" }
    // Subsequent turns may include prior handoff excerpts in their submitted text.
    return snapshot.rows("events").first {
        $0.text("run_id") == firstRun.rowID && $0.text("kind") == "user"
    }?.text("text") ?? ""
}
