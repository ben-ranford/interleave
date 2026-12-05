import AppKit
import SwiftUI

struct NewProjectView: View {
    let existing: WorkingProject?
    let onSave: (String, [WorkingFolder]) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var folders: [WorkingFolder]
    @State private var choosingFolders = false
    @State private var folderError = ""

    init(existing: WorkingProject? = nil, onSave: @escaping (String, [WorkingFolder]) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _folders = State(initialValue: existing?.folders ?? [])
    }

    private var projectName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            DetailSheetHeader(title: existing == nil ? "New Project" : "Edit Project", description: "")

            VStack(alignment: .leading, spacing: 6) {
                Text("Project name").font(.headline)
                TextField("Project name", text: $name, prompt: Text("For example, Website redesign"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .accessibilityIdentifier("new-project-name")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Working folders").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if !folders.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(folders) { folder in
                                folderRow(folder)
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: CGFloat(min(folders.count, 3)) * 48)
                    .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 6))
                }

                Button(folders.isEmpty ? "Choose Working Folders…" : "Add Folders…",
                       systemImage: "folder.badge.plus", action: chooseWorkingFolders)
                    .accessibilityIdentifier("choose-working-folders")
                    .disabled(projectName.isEmpty || choosingFolders)

                if !folderError.isEmpty {
                    Label(folderError, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(choosingFolders)
                Button(existing == nil ? "Create Project" : "Save Changes", action: saveProject)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("create-project")
                    .disabled(projectName.isEmpty || folders.isEmpty || choosingFolders)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task { nameFocused = true }
    }

    private func folderRow(_ folder: WorkingFolder) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.name).lineLimit(1)
                Text(folder.url.deletingLastPathComponent().path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(folder.path)
            if !folder.isAvailable {
                StatusPill("Unavailable", tint: .orange)
            }
            Button {
                folders.removeAll { $0.id == folder.id }
                folderError = ""
            } label: {
                Image(systemName: "minus.circle")
            }
            .accessibilityLabel("Remove \(folder.name)")
            .accessibilityHint(folder.path)
            .help("Remove \(folder.name)")
        }
    }

    private func chooseWorkingFolders() {
        guard !projectName.isEmpty, !choosingFolders else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Working Folders"
        panel.prompt = "Add Folders"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        choosingFolders = true
        let finish: (NSApplication.ModalResponse) -> Void = { result in
            choosingFolders = false
            guard result == .OK else { return }
            folderError = ""
            for url in panel.urls {
                guard let folder = WorkingFolder(url: url) else {
                    folderError = "A selected folder is unavailable. Choose its current location."
                    continue
                }
                if let index = folders.firstIndex(where: { $0.id == folder.id }) {
                    folders[index] = folder
                } else {
                    folders.append(folder)
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window.attachedSheet ?? window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    private func saveProject() {
        guard !projectName.isEmpty, !folders.isEmpty, !choosingFolders else { return }
        let registeredFolders = existing?.folders ?? []
        guard folders.allSatisfy({ registeredFolders.contains($0) || $0.isAvailable }) else {
            folderError = "A working folder changed or is unavailable. Remove it and choose its current location."
            return
        }
        dismiss()
        onSave(projectName, folders)
    }
}
