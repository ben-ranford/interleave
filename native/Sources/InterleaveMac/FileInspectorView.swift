import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct FileInspectorView: View {
    let files: [JSONObject]
    let readOnly: Bool

    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var location: FilePreviewLocation
    @State private var loadAttempt = 0
    @State private var artifact: JSONObject = [:]
    @State private var image: NSImage?
    @State private var search = ""
    @State private var failure = ""
    @State private var showEditor = false
    @State private var tab: Tab = .preview

    private enum Tab: String, CaseIterable {
        case preview = "Preview", source = "Source", diff = "Changes"
    }

    init(files: [JSONObject], readOnly: Bool, initialPath: String? = nil) {
        self.files = files
        self.readOnly = readOnly
        _location = State(initialValue: FilePreviewLocation(requestedPath: initialPath, files: files))
    }

    private var selectedPath: Binding<String?> {
        Binding(
            get: { location.path },
            set: { newPath in
                location = FilePreviewLocation(path: newPath, page: 1)
                tab = .preview
            }
        )
    }

    private var available: [JSONObject] {
        search.isEmpty ? files : files.filter { $0.text("path").localizedCaseInsensitiveContains(search) }
    }

    private var canEdit: Bool {
        !readOnly && !artifact.flag("read_only") && !artifact.text("revision").isEmpty
        && ["text", "markdown", "html"].contains(artifact.text("kind"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Files", description: readOnly ? "Imported files are read-only." : "")
            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Filter files", text: $search).textFieldStyle(.roundedBorder)
                    List(available, id: \.pathForDetail, selection: selectedPath) { file in
                        Label(file.text("path"), systemImage: fileIcon(file.text("kind")))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.text("path"))
                            .tag(file.text("path"))
                    }
                }
                .frame(minWidth: 160, idealWidth: 205)
                detail.frame(minWidth: 335, maxWidth: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 820, minHeight: 480, idealHeight: 580)
        .task(id: LoadRequest(location: location, attempt: loadAttempt)) {
            await load(location)
        }
        .sheet(isPresented: $showEditor) {
            FileEditor(artifact: artifact) { updated in
                artifact = updated
                tab = .source
            }
        }
    }

    private struct LoadRequest: Equatable {
        var location: FilePreviewLocation
        var attempt: Int
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !failure.isEmpty {
                DetailError(message: failure)
                Button("Reload File") {
                    loadAttempt += 1
                }.disabled(host.phase != "online")
            }
            if artifact.isEmpty {
                if location.path != nil && failure.isEmpty {
                    ProgressView("Opening file…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if failure.isEmpty {
                    ContentUnavailableView("Select a file", systemImage: "doc")
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(URL(fileURLWithPath: artifact.text("path")).lastPathComponent)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if canEdit {
                        Button("Edit Source", systemImage: "square.and.pencil") { showEditor = true }
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(!host.detailReady)
                    }
                }
                if !artifact.text("revision").isEmpty {
                    Text("Revision \(artifact.text("revision").prefix(12))")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if tabs.count > 1 {
                    Picker("File view", selection: $tab) {
                        ForEach(tabs, id: \.self) { item in Text(item.rawValue).tag(item) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("File view")
                }
                Group {
                    switch tab {
                    case .source:
                        DetailReviewText(text: artifact.text("text"), monospaced: true)
                    case .diff:
                        FileDiff(text: artifact.text("diff"))
                    case .preview:
                        preview
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.leading, 12)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var tabs: [Tab] {
        let kind = artifact.text("kind")
        var result: [Tab] = [.preview]
        if ["markdown", "html", "diff"].contains(kind) { result.append(.source) }
        if !artifact.text("diff").isEmpty { result.append(.diff) }
        return result
    }

    @ViewBuilder private var preview: some View {
        switch artifact.text("kind") {
        case "image", "pdf":
            raster
        case "diff":
            FileDiff(text: artifact.text("text"))
        case "markdown", "html":
            PassiveDocument(text: artifact.text("text"), isHTML: artifact.text("kind") == "html")
        default:
            DetailReviewText(text: artifact.text("text"), monospaced: true)
        }
    }

    private var raster: some View {
        let isPDF = artifact.text("kind") == "pdf"
        let page = location.page
        let pages = artifact.number("preview_pages")
        return VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(isPDF ? "PDF page \(page)" : artifact.text("path"))
            } else if artifact.text("preview_detail").isEmpty {
                ContentUnavailableView("Image preview unavailable", systemImage: "photo")
            }
            if !artifact.text("preview_detail").isEmpty {
                Text(artifact.text("preview_detail")).font(.callout).foregroundStyle(.secondary)
            }
            if isPDF {
                AdaptiveControls {
                    if pages > 0 {
                        Button("Previous Page", systemImage: "chevron.left") { location.page -= 1 }
                            .labelStyle(.iconOnly).disabled(page <= 1)
                        Text("Page \(page) of \(pages)").font(.callout)
                        Button("Next Page", systemImage: "chevron.right") { location.page += 1 }
                            .labelStyle(.iconOnly).disabled(page >= pages)
                    }
                    Button("Save PDF…", systemImage: "arrow.down.document") { savePDF() }
                }
            }
        }
    }

    @MainActor
    private func load(_ requested: FilePreviewLocation) async {
        guard !Task.isCancelled, requested == location else { return }
        artifact = [:]
        image = nil
        failure = ""
        guard let path = requested.path else { return }
        do {
            guard let listing = files.first(where: { $0.text("path") == path }) else {
                throw HostError.unavailable("This file is no longer listed. Close and reopen Files.")
            }
            let source = FilePreviewSource(listing)
            while host.busy {
                try await Task.sleep(for: .milliseconds(40))
            }
            try Task.checkCancellation()
            let item = try await host.command("artifact_read", ["path": path, "page": requested.page])
            guard !Task.isCancelled, requested == location else { return }
            try source.validate(item)
            artifact = item
            image = previewImage(item)
        } catch {
            guard !Task.isCancelled, requested == location else { return }
            failure = error.localizedDescription
        }
    }

    private func fileIcon(_ kind: String) -> String {
        switch kind {
        case "image": "photo"
        case "pdf": "doc.richtext"
        case "diff": "plus.forwardslash.minus"
        default: "doc.text"
        }
    }

    private func previewImage(_ item: JSONObject) -> NSImage? {
        let encoded: String
        switch item.text("kind") {
        case "pdf" where item.text("preview_mime") == "image/png":
            encoded = item.text("preview")
        case "image" where ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(item.text("mime")):
            encoded = item.text("data")
        default:
            return nil
        }
        guard let bytes = Foundation.Data(base64Encoded: encoded), !bytes.isEmpty,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8_192).contains(width), (1...8_192).contains(height), width * height <= 16_777_216,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
    }

    private func savePDF() {
        guard let bytes = Foundation.Data(base64Encoded: artifact.text("data")), !bytes.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = URL(fileURLWithPath: artifact.text("path")).lastPathComponent
        if panel.runModal() == .OK, let url = panel.url {
            do { try bytes.write(to: url, options: .atomic) }
            catch { failure = error.localizedDescription }
        }
    }
}

struct FilePreviewLocation: Equatable {
    var path: String?
    var page: Int

    init(path: String?, page: Int) {
        self.path = path
        self.page = page
    }

    init(requestedPath: String?, files: [JSONObject]) {
        self.init(path: requestedPath ?? files.first?.text("path"), page: 1)
    }
}

struct FilePreviewSource {
    let path: String
    let conversationID: String

    init(_ listing: JSONObject) {
        path = listing.text("path")
        conversationID = listing.text("conversation_id")
    }

    func validate(_ result: JSONObject) throws {
        guard !path.isEmpty, result.text("path") == path, result.text("conversation_id") == conversationID else {
            throw HostError.unavailable("This file no longer matches the listed path and source.")
        }
    }
}

private struct FileEditor: View {
    let artifact: JSONObject
    let onSave: (JSONObject) -> Void

    @EnvironmentObject private var host: HostModel
    @Environment(\.dismiss) private var dismiss
    @State private var proposed = ""
    @State private var baseRevision = ""
    @State private var current: JSONObject?
    @State private var failure = ""
    @State private var notice = ""
    @State private var saving = false

    private var path: String { artifact.text("path") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DetailSheetHeader(title: "Edit source", description: path)
            if let current {
                Text("Source on disk").font(.headline)
                DetailReviewText(text: current.text("text"), monospaced: true).frame(minHeight: 75, maxHeight: 120)
                HStack {
                    Button("Use On-Disk Source") {
                        proposed = current.text("text")
                        review(current)
                    }
                    Button("Keep My Edits") { review(current) }
                }
            }
            Text("Your edits").font(.headline)
            TextEditor(text: $proposed)
                .font(.system(.body, design: .monospaced))
                .border(.quaternary)
                .accessibilityLabel("Your edits")
            if !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if !failure.isEmpty { DetailError(message: failure) }
            HStack {
                Button("Compare with Disk") { Task { await compare() } }
                    .disabled(host.phase != "online" || saving)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Source") { save() }.buttonStyle(.borderedProminent)
                    .disabled(!host.detailReady || saving || current != nil)
            }
        }
        .padding(22)
        .frame(width: 660, height: 480)
        .onAppear {
            proposed = artifact.text("text")
            baseRevision = artifact.text("revision")
        }
    }

    private func review(_ item: JSONObject) {
        baseRevision = item.text("revision")
        current = nil
        failure = ""
        notice = "Latest revision reviewed."
    }

    private func compare() async {
        do {
            let latest = try await host.command("artifact_read", ["path": path])
            try FilePreviewSource(artifact).validate(latest)
            if latest.text("revision") != baseRevision {
                notice = ""
                current = latest
            } else {
                notice = "The file on disk has not changed."
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func save() {
        let text = proposed
        let revision = baseRevision
        saving = true
        failure = ""
        Task {
            defer { saving = false }
            let receipt: JSONObject
            do {
                receipt = try await host.command("artifact_save", [
                    "path": path, "text": text, "revision": revision
                ])
            } catch {
                failure = error.localizedDescription
                if !host.pending { await compare() }
                return
            }
            // The write has a receipt even if refreshing its preview later fails.
            var updated = artifact
            updated["text"] = text
            updated["revision"] = receipt.text("revision")
            updated.removeValue(forKey: "diff")
            do {
                let refreshed = try await host.command("artifact_read", ["path": path])
                try FilePreviewSource(artifact).validate(refreshed)
                updated = refreshed
            } catch {
                // The save receipt and submitted text still describe the working-copy write.
            }
            onSave(updated)
            dismiss()
        }
    }
}
