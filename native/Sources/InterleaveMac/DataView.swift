import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DataView: View {
    var openConversation: ((String) -> Void)?

    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var workbenchDrafts: WorkbenchDrafts
    @State private var sheet: Sheet?
    @State private var failure = ""
    @State private var notice = ""
    @State private var deletion: Deletion?

    private enum Sheet: Identifiable {
        case export, imported(ArchiveImport)

        var id: String {
            switch self {
            case .export: "export"
            case .imported(let item): item.name
            }
        }
    }

    private struct Deletion: Identifiable {
        let id: String
        let title: String
    }

    private var records: [JSONObject] { host.snapshot.rows("conversations") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScreenHeading("Import and Export", subtitle: "Export selected conversations and files, or open a read-only archive.")
                AdaptiveControls {
                    Button("Export Archive…", systemImage: "square.and.arrow.up") { sheet = .export }
                        .buttonStyle(.borderedProminent)
                        .disabled(!host.detailReady || records.isEmpty)
                    Button("Import Archive…", systemImage: "square.and.arrow.down") { chooseArchive() }
                        .disabled(!host.detailReady)
                }
                if !notice.isEmpty {
                    Label(notice, systemImage: "checkmark.circle").font(.callout)
                }
                if !failure.isEmpty { DetailError(message: failure) }
                history
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(24)
        }
        .background(.background)
        .sheet(item: $sheet) { item in
            switch item {
            case .export:
                ArchiveExportView()
            case .imported(let input):
                ArchiveImportView(item: input) {
                    let result = $0
                    notice = "Archive imported as read-only history."
                    failure = ""
                    if !result.text("conversation_id").isEmpty {
                        openConversation?(result.text("conversation_id"))
                    }
                }
            }
        }
        .alert(item: $deletion) { item in
            Alert(
                title: Text("Delete conversation?"),
                message: Text("Delete the local history for “\(item.title)”? Project files, provider copies, backups, and saved archives stay where they are."),
                primaryButton: .destructive(Text("Delete Conversation")) { delete(item) },
                secondaryButton: .cancel()
            )
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Conversation History")
            if records.isEmpty {
                ContentUnavailableView("No conversations yet", systemImage: "archivebox")
            }
            ForEach(records.reversed(), id: \.idForDetail) { item in
                let id = item.text("id")
                let isRunning = host.snapshot.rows("runs").contains {
                    $0.text("conversation_id") == id && activeDetailRuns.contains($0.text("status"))
                }
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let openConversation {
                            Button {
                                openConversation(id)
                            } label: {
                                Text(item.text("title"))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                            .font(.headline)
                            .foregroundStyle(workbenchAccent)
                        } else {
                            Text(item.text("title")).font(.headline)
                        }
                        Text(item.flag("imported") ? "Read-only import" : engineName(item.text("engine"), in: host.snapshot))
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Delete…", systemImage: "trash", role: .destructive) {
                        deletion = Deletion(id: id, title: item.text("title"))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!host.detailReady || isRunning)
                    .help(isRunning ? "Stop the active run to delete this conversation" : "Delete this conversation’s local records")
                }
                .detailCard()
            }
        }
    }

    private func chooseArchive() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let input = try ArchiveImport.load(url)
                failure = ""
                sheet = .imported(input)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func delete(_ item: Deletion) {
        failure = ""
        notice = ""
        let scope = WorkbenchDrafts.Scope(project: host.snapshot.obj("project").text("id"), conversation: item.id)
        Task {
            do {
                _ = try await host.command("delete", ["conversation_id": item.id])
                workbenchDrafts.remove(scope)
                notice = "Deleted “\(item.title)”."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private enum ArchiveFileError: LocalizedError {
    case oversized, exportLimit, invalid

    var errorDescription: String? {
        switch self {
        case .oversized: "Choose an archive smaller than 2 MB."
        case .exportLimit: "The archive is larger than the 1.5 MB supported limit."
        case .invalid: "Choose a valid Interleave version 1 archive."
        }
    }
}

private struct ArchiveImport {
    var name: String
    var body: JSONObject

    static func load(_ url: URL) throws -> Self {
        let maximum = 2_000_000
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard properties.isRegularFile == true else { throw ArchiveFileError.invalid }
        guard (properties.fileSize ?? 0) <= maximum else { throw ArchiveFileError.oversized }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Foundation.Data()
        guard data.count <= maximum else { throw ArchiveFileError.oversized }
        guard let body = try JSONSerialization.jsonObject(with: data) as? JSONObject,
              body.text("format") == "interleave-archive-v1", !body.rows("conversations").isEmpty
        else { throw ArchiveFileError.invalid }
        return Self(name: url.lastPathComponent, body: body)
    }
}

private struct ArchiveImportView: View {
    let item: ArchiveImport
    var onImport: (JSONObject) -> Void

    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var failure = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DetailSheetHeader(title: "Import read-only history", description: item.name)
            Text("Read-only history. Importing leaves runs and permissions untouched.")
            List(Array(item.body.rows("conversations").enumerated()), id: \.offset) { item in
                Label(item.element.text("title"), systemImage: "bubble.left")
            }
            Text("\(item.body.rows("artifacts").count) files").font(.caption).foregroundStyle(.secondary)
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import Archive") { importArchive() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!host.detailReady)
            }
        }
        .padding(24)
        .frame(width: 540, height: 365)
    }

    private func importArchive() {
        failure = ""
        Task {
            do {
                let result = try await host.command("import", ["archive": item.body])
                dismiss()
                onImport(result)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct ArchiveExportView: View {
    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []
    @State private var paths: Set<String> = []
    @State private var preview: String?
    @State private var failure = ""

    private var records: [JSONObject] { host.snapshot.rows("conversations") }

    private var eligibleFiles: [JSONObject] {
        let hasLive = records.contains { chosen.contains($0.text("id")) && !$0.flag("imported") }
        return host.snapshot.rows("artifacts").filter { file in
            let owner = file.text("conversation_id")
            return owner.isEmpty ? hasLive : chosen.contains(owner)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let preview {
                DetailSheetHeader(title: "Review and redact archive", description: "Interleave masks recognized credentials and paths. Check the JSON for other private text before saving.")
                TextEditor(text: Binding(get: { self.preview ?? preview }, set: { self.preview = $0 }))
                    .font(.system(.callout, design: .monospaced))
                    .border(.quaternary)
                    .accessibilityLabel("Archive JSON")
            } else {
                DetailSheetHeader(title: "Export Archive", description: "Choose conversations and files to include in the archive.")
                HSplitView {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionLabel("Conversations")
                        List(records, id: \.idForDetail) { row in
                            let id = row.text("id")
                            Toggle(row.text("title"), isOn: choice(id, values: $chosen))
                                .disabled(!chosen.contains(id) && chosen.count >= 30)
                        }
                    }.frame(minWidth: 190, idealWidth: 270)
                    VStack(alignment: .leading, spacing: 6) {
                        SectionLabel("Files")
                        if eligibleFiles.isEmpty {
                            Text("Select a conversation to see which files you can include.")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                        } else {
                            List(eligibleFiles, id: \.pathForDetail) { row in
                                let path = row.text("path")
                                Toggle(path, isOn: choice(path, values: $paths))
                                    .disabled(!paths.contains(path) && paths.count >= 10)
                            }
                        }
                    }.frame(minWidth: 190, maxWidth: .infinity, alignment: .leading)
                }
            }
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                if preview != nil {
                    Button("Back") {
                        preview = nil
                        failure = ""
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let preview {
                    Button("Save Archive…") { save(preview) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Review Archive") { prepare() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!host.detailReady || chosen.isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 640, height: 480)
        .onChange(of: chosen) {
            paths.formIntersection(eligibleFiles.map { $0.text("path") })
        }
    }

    private func choice(_ item: String, values: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { values.wrappedValue.contains(item) }, set: { include in
            if include { values.wrappedValue.insert(item) }
            else { values.wrappedValue.remove(item) }
        })
    }

    private func prepare() {
        let ids = records.map { $0.text("id") }.filter(chosen.contains)
        let included = eligibleFiles.map { $0.text("path") }.filter(paths.contains)
        failure = ""
        Task {
            do {
                let archive = try await host.command("export", ["ids": ids, "paths": included])
                let bytes = try JSONSerialization.data(withJSONObject: archive, options: [.prettyPrinted, .sortedKeys])
                preview = String(decoding: bytes, as: UTF8.self)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func save(_ redacted: String) {
        do {
            let data = try ArchiveReviewEncoding.encode(redacted)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "interleave-export.json"
            if panel.runModal() == .OK, let url = panel.url {
                try data.write(to: url, options: .atomic)
                dismiss()
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}

enum ArchiveReviewEncoding {
    static func encode(_ source: String) throws -> Foundation.Data {
        let maximum = 1_500_000
        let input = Foundation.Data(source.utf8)
        guard input.count <= 2_000_000 else { throw ArchiveFileError.exportLimit }
        let parsed = try JSONSerialization.jsonObject(with: input)
        guard let archive = parsed as? JSONObject,
              archive.text("format") == "interleave-archive-v1",
              !archive.rows("conversations").isEmpty
        else { throw ArchiveFileError.invalid }
        let compact = try JSONSerialization.data(withJSONObject: archive, options: [.sortedKeys, .withoutEscapingSlashes])

        // The host uses ASCII-escaped JSON to enforce the archive size limit.
        let hex = Array("0123456789abcdef".utf8)
        var encoded = Foundation.Data()
        encoded.reserveCapacity(compact.count)
        for unit in String(decoding: compact, as: UTF8.self).utf16 {
            if unit < 127 {
                encoded.append(UInt8(unit))
            } else {
                encoded.append(contentsOf: [92, 117, hex[Int(unit >> 12)], hex[Int((unit >> 8) & 15)],
                                           hex[Int((unit >> 4) & 15)], hex[Int(unit & 15)]])
            }
            guard encoded.count <= maximum else { throw ArchiveFileError.exportLimit }
        }
        return encoded
    }
}
