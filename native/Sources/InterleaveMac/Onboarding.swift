import Darwin
import SwiftUI

struct DiscoveredTool: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let status: Status
    let detail: String

    var title: String {
        switch id {
        case "grok": "\(name) · API"
        case "antigravity": "\(name) · SDK"
        case "herdr": "\(name) · Terminal sessions"
        default: name
        }
    }

    var statusLabel: String {
        if id == "grok" && status == .notFound { return "Not configured" }
        return status.label
    }

    enum Status: String, Decodable {
        case detected
        case configured
        case needsSetup = "needs_setup"
        case notFound = "not_found"

        var label: String {
            switch self {
            case .detected: "Found"
            case .configured: "Configured"
            case .needsSetup: "Setup required"
            case .notFound: "Not found"
            }
        }

        var tint: Color {
            switch self {
            case .detected, .configured: .blue
            case .needsSetup: .orange
            case .notFound: .secondary
            }
        }
    }
}

struct ToolDiscoveryResult: Decodable {
    let tools: [DiscoveredTool]
}

enum ToolCheck: Equatable {
    case checking, results([DiscoveredTool]), selectedHost, failed
}

struct ProjectStartView: View {
    let phase: String
    let hostError: String?
    let tools: ToolCheck
    let hasSelectedHost: Bool
    let recentProjects: [String]
    let savedProjects: [WorkingProject]
    let openSaved: (WorkingProject) -> Void
    let newProject: () -> Void
    let openRecent: (URL) -> Void
    let findPreviousFolder: () -> Void
    let hasFolderHistory: Bool
    let openDemo: () -> Void
    let scan: () -> Void
    let reconnect: () -> Void
    let openSettings: () -> Void

    @State private var toolsExpanded = false

    private var discoverySummary: String {
        switch tools {
        case .checking: return "Checking for tools…"
        case .failed: return "Tool check unavailable"
        case .selectedHost: return "Check tools on this Mac"
        case .results(let found):
            let names = found.filter { $0.status == .configured || $0.status == .detected }.map(\.name)
            return names.isEmpty ? "No tools configured" : names.formatted(.list(type: .and))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenHeading("Projects", subtitle: "")
                AdaptiveControls {
                    Button("New Project…", systemImage: "folder.badge.plus", action: newProject)
                        .buttonStyle(.borderedProminent)
                }
                .disabled(phase == "connecting")

                if phase == "connecting" {
                    ProgressView("Opening project…")
                        .controlSize(.small)
                } else if phase == "offline" {
                    Label(hostError ?? "Interleave couldn’t open this project.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    AdaptiveControls {
                        Button("Try Again", action: reconnect)
                        Button("Open Settings", action: openSettings)
                    }
                }

                if !savedProjects.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionLabel("Your projects")
                        ForEach(savedProjects) { item in
                            Button { openSaved(item) } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).font(.headline)
                                        Text(item.folders.count == 1 ? item.folders[0].name : "\(item.folders.count) working folders")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: { Image(systemName: "folder") }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.name)
                            .padding(.vertical, 4)
                        }
                    }
                    .disabled(phase == "connecting")
                }

                if !recentProjects.isEmpty || hasFolderHistory {
                    DisclosureGroup("Previously opened folders") {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(recentProjects, id: \.self) { path in
                                let url = URL(fileURLWithPath: path, isDirectory: true)
                                Button { openRecent(url) } label: {
                                    Label {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(url.lastPathComponent).font(.callout.weight(.medium))
                                            Text(url.deletingLastPathComponent().path)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    } icon: {
                                        Image(systemName: "folder")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(path)
                            }
                            Button("Find Previous Folder…", action: findPreviousFolder)
                        }
                        .padding(.top, 6)
                    }
                    .disabled(phase == "connecting")
                }

                DisclosureGroup(isExpanded: $toolsExpanded) {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Spacer()
                            Button(hasSelectedHost ? "Check with Selected Host" : "Check Again", action: scan)
                                .disabled(tools == .checking)
                        }
                        switch tools {
                        case .checking:
                            ProgressView("Checking for tools…")
                                .controlSize(.small)
                        case .selectedHost:
                            Text("Check for tools using the Interleave executable selected for this Mac.")
                                .foregroundStyle(.secondary)
                        case .failed:
                            Text("Interleave couldn’t check for tools.")
                                .foregroundStyle(.secondary)
                            Button("Check Host Setup", action: openSettings)
                        case .results(let found):
                            if !found.contains(where: { $0.id != "herdr" && [.configured, .detected].contains($0.status) }) {
                                Text("You can set up a coding tool after opening a project.")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(found) { tool in
                                DisclosureGroup {
                                    Text(tool.detail)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 3)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(tool.title)
                                            .font(.callout.weight(.medium))
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 0)
                                        StatusPill(tool.statusLabel, tint: tool.status.tint)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 5)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tools on this Mac").font(.callout.weight(.medium))
                        Text(discoverySummary).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .detailCard(padding: 12)
                Button("Try Offline Demo", action: openDemo)
                    .buttonStyle(.borderless)
                    .disabled(phase == "connecting")
            }
            .padding(24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

struct ProjectFolderIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let created: Int
    let nanoseconds: Int

    init?(_ folder: URL) {
        guard folder.isFileURL, folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else { return nil }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = info.st_dev
        inode = info.st_ino
        created = info.st_birthtimespec.tv_sec
        nanoseconds = info.st_birthtimespec.tv_nsec
    }
}

func recentProjectLabel(_ path: String, among paths: [String]) -> String {
    let name = URL(fileURLWithPath: path).lastPathComponent
    return paths.contains { $0 != path && URL(fileURLWithPath: $0).lastPathComponent == name } ? path : name
}
