import SwiftUI

struct HandoffView: View {
    let conversationID: String
    let source: String
    let initialText: String
    let files: [JSONObject]

    @EnvironmentObject private var host: HostModel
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

    private var alternatives: [JSONObject] {
        host.snapshot.rows("engines").filter { $0.text("id") != source && $0.flag("available") }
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
            text = initialText
            destination = alternatives.first?.text("id") ?? ""
        }
    }

    private var configure: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Prepare engine handoff", description: project)
            LabeledContent("Current engine", value: engineName(source, in: host.snapshot))
            Picker("Destination", selection: $destination) {
                Text("Choose an engine").tag("")
                ForEach(alternatives, id: \.idForDetail) { engine in
                    Text(engine.detailEngineLabel).tag(engine.text("id"))
                }
            }
            Text("Task and context").font(.headline)
            TextEditor(text: $text)
                .frame(height: 75)
                .border(.quaternary)
                .accessibilityLabel("Task and context")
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
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Review Handoff") { prepare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!host.detailReady || route.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func review(_ item: PreparedHandoff) -> some View {
        let destination = item.preview.text("engine")
        let label = engineName(destination, in: host.snapshot)
        let reviewedRoute = [label, item.preview.text("account"), item.preview.text("model")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let changed = route.text("id") != destination
            || route.text("account") != item.preview.text("account")
            || route.text("model") != item.preview.text("model")
        return VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Review handoff", description: project)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("Destination") {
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
                            Text("Excluded from handoff").font(.headline)
                            ForEach(excluded, id: \.self) { value in
                                Label(value, systemImage: "minus").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if changed { DetailError(message: "The destination changed. Go back to review the handoff again.") }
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
                    .disabled(!host.detailReady || changed)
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
                _ = try await host.command("handoff_commit", fields)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
