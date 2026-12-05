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
    let newProject: () -> Void
    let chooseProject: () -> Void
    let openRecent: (URL) -> Void
    let openDemo: () -> Void
    let scan: () -> Void
    let reconnect: () -> Void
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenHeading("Start a project", subtitle: "Choose where Interleave can work.")
                AdaptiveControls {
                    Button("New Project…", systemImage: "folder.badge.plus", action: newProject)
                        .buttonStyle(.borderedProminent)
                    Button("Open Existing Folder…", systemImage: "folder", action: chooseProject)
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

                if !recentProjects.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        SectionLabel("Recent projects")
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
                    }
                    .disabled(phase == "connecting")
                }

                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        SectionLabel("Tools on this Mac")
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

func createProjectDirectory(_ selected: URL, fileManager: FileManager = .default) throws -> URL {
    try fileManager.createDirectory(at: selected, withIntermediateDirectories: false)
    return selected.standardizedFileURL.resolvingSymlinksInPath()
}

enum ProjectEntry: Equatable {
    case firstTask, inbox, conversation(String)
}

func projectEntry(_ snapshot: JSONObject) -> ProjectEntry {
    if !pendingInboxRequests(snapshot).isEmpty { return .inbox }
    if let recent = snapshot.rows("conversations").last, !recent.rowID.isEmpty {
        return .conversation(recent.rowID)
    }
    return .firstTask
}
