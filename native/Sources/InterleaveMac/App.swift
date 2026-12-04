import AppKit
import SwiftUI

@main
struct InterleaveApp: App {
    @StateObject private var host = HostModel()
    @StateObject private var workbenchDrafts = WorkbenchDrafts()
    @State private var destination: Destination = .inbox
    @State private var selection: SessionSelection?
    @State private var inboxSelection: String?
    @State private var showingGettingStarted = GettingStartedStep.opensOnLaunch(
        hasFinished: UserDefaults.standard.bool(forKey: GettingStartedStep.finishedKey),
        arguments: ProcessInfo.processInfo.arguments
    )

    var body: some Scene {
        Window("Interleave", id: "workbench") {
            AppShell(destination: $destination, selection: $selection, inboxSelection: $inboxSelection,
                     showingGettingStarted: $showingGettingStarted, navigate: navigate)
                .environmentObject(host)
                .environmentObject(workbenchDrafts)
                .tint(workbenchAccent)
                .frame(minWidth: 700, minHeight: 500)
                .task {
                    if ProcessInfo.processInfo.arguments.contains("--demo"), host.phase == "idle" {
                        host.startDemo()
                    }
                }
        }
        .defaultSize(width: 1280, height: 790)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    destination = .settings
                    NSApplication.shared.activate()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            GettingStartedCommands {
                showingGettingStarted = true
                destination = .inbox
            }
            CommandMenu("Workspace") {
                ForEach(Array(Destination.allCases.enumerated()), id: \.element) { index, item in
                    Button(item.title) { navigate(to: item) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
                Divider()
                Button("Refresh Host") { Task { await host.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(host.phase != "online")
            }
        }

        MenuBarExtra {
            AppMenu(inboxSelection: $inboxSelection, openInbox: { navigate(to: .inbox) })
                .environmentObject(host)
                .tint(workbenchAccent)
        } label: {
            let count = host.phase == "online" ? pendingInboxRequests(host.snapshot).count : 0
            Label(count == 0 ? "Interleave" : "Interleave, \(count) requests",
                  systemImage: count == 0 ? "rectangle.stack" : "rectangle.stack.badge.person.crop")
        }
        .menuBarExtraStyle(.window)
    }

    private func navigate(to target: Destination) {
        if target == .inbox && !host.snapshot.obj("project").text("id").isEmpty {
            showingGettingStarted = false
        }
        destination = target
    }
}

private struct GettingStartedCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let showGuide: () -> Void

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Getting Started…") {
                showGuide()
                openWindow(id: "workbench")
                NSApplication.shared.activate()
            }
        }
    }
}

enum Destination: String, CaseIterable, Hashable {
    case inbox, board, workbench, data, settings

    var title: String { rawValue.capitalized }

    var icon: String {
        switch self {
        case .inbox: "tray"
        case .board: "rectangle.split.2x2"
        case .workbench: "rectangle.split.3x1"
        case .data: "archivebox"
        case .settings: "gearshape"
        }
    }
}

struct SessionSelection: Hashable {
    let conversationID: String
    let runID: String?
}

private struct AppShell: View {
    @EnvironmentObject private var host: HostModel
    @Binding var destination: Destination
    @Binding var selection: SessionSelection?
    @Binding var inboxSelection: String?
    @Binding var showingGettingStarted: Bool
    let navigate: (Destination) -> Void
    @State private var projectCandidate: ProjectCandidate?
    @State private var startRequested = false
    @State private var boardPresentation = BoardPresentation()
    @State private var query = ""
    @State private var columns: NavigationSplitViewVisibility = .automatic

    private struct ProjectCandidate: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var project: JSONObject { host.snapshot.obj("project") }
    private var hasWorkspace: Bool { !project.text("id").isEmpty }
    private var canStart: Bool {
        host.phase == "online" && !host.pending && !host.busy && project.flag("available")
            && host.snapshot.rows("engines").contains { $0.flag("available") }
    }
    private var conversations: [JSONObject] { Array(host.snapshot.rows("conversations").reversed()) }
    private var searchInput: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showingGuide: Bool { showingGettingStarted && destination == .inbox }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    SectionLabel("Workspace")
                    Text(hasWorkspace ? project.text("name") : "Interleave")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .help(project.text("name"))
                    Text(hasWorkspace ? "This Mac · Local project" : "This Mac")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 13)
                .padding(.bottom, 10)

                List {
                    ForEach(Destination.allCases, id: \.self) { item in
                        sidebarLink(item.title, icon: item.icon, selected: item == destination) {
                            query = ""
                            navigate(item)
                        } trailing: {
                            let count = pendingInboxRequests(host.snapshot).count
                            if item == .inbox, host.phase == "online", count > 0 {
                                Text(count, format: .number)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !conversations.isEmpty {
                        Section("Recent") {
                            ForEach(Array(conversations.prefix(7)), id: \.rowID) { conversation in
                                sidebarLink(conversation.text("title"), icon: "text.bubble",
                                            selected: destination == .workbench &&
                                                selection?.conversationID == conversation.text("id")) {
                                    showConversation(conversation.text("id"), nil)
                                } trailing: {
                                    EmptyView()
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)

                Divider()
                Menu {
                    Button("Open Project…", action: chooseProject)
                    Button("Open Offline Demo", action: openDemo)
                    if host.phase != "idle" {
                        Button("Disconnect Host") { host.disconnect() }
                            .disabled(host.busy)
                    }
                } label: {
                    Label("Switch Workspace", systemImage: "folder")
                }
                .menuStyle(.borderlessButton)
                .disabled(host.busy || host.phase == "connecting")
                .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 183, ideal: 214, max: 260)
        } detail: {
            VStack(spacing: 0) {
                if let errorMessage = host.errorMessage, !host.pending, host.phase == "online" {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                    Divider()
                }
                if host.pending || (host.phase == "offline" && hasWorkspace) {
                    connectionBanner
                    Divider()
                }
                Group {
                    if showingGuide {
                        gettingStartedScreen
                    } else if hasWorkspace && destination != .settings {
                        screen.searchable(text: $query, placement: .toolbar, prompt: "Search this workspace")
                    } else {
                        screen
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if destination != .settings && !showingGuide {
                        Button("New Run…", systemImage: "square.and.pencil") { startRequested = true }
                            .disabled(!canStart)
                            .keyboardShortcut("n", modifiers: .command)
                    }
                    if destination != .settings {
                        let indicator = HostIndicator(phase: host.phase)
                        Button { destination = .settings } label: {
                            indicator.labelStyle(.iconOnly)
                        }
                        .help("\(indicator.title). Open host settings.")
                        .accessibilityLabel(indicator.title)
                        .accessibilityHint("Opens host settings")
                    }
                }
            }
            .navigationTitle("Interleave")
        }
        .sheet(item: $projectCandidate) { candidate in
            projectReview(candidate.url)
        }
        .sheet(isPresented: $startRequested) {
            StartRunSheet { conversationID, runID in
                if showingGuide { finishGettingStarted() }
                showConversation(conversationID, runID)
            }
            .environmentObject(host)
        }
        .onChange(of: showingGuide) { _, _ in query = "" }
        .onChange(of: project.text("id")) { _, _ in
            selection = nil
            inboxSelection = nil
            boardPresentation = BoardPresentation()
            query = ""
            startRequested = false
        }
    }

    @ViewBuilder
    private var screen: some View {
        if destination == .settings {
            VStack(alignment: .leading, spacing: 0) {
                if showingGettingStarted {
                    Button("Back to Getting Started", systemImage: "chevron.left") {
                        destination = .inbox
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                }
                MacSettings(chooseProject: chooseProject, openDemo: openDemo)
            }
        } else if !hasWorkspace {
            welcomeScreen
        } else if !searchInput.isEmpty {
            searchScreen
        } else {
            switch destination {
            case .inbox:
                InboxView(selectedID: $inboxSelection, openConversation: showConversation) {
                    startRequested = true
                }
            case .board:
                BoardView(presentation: $boardPresentation, openConversation: showConversation, chooseProject: chooseProject) {
                    startRequested = true
                }
            case .workbench:
                if let current = selection ?? conversations.first.map({
                    SessionSelection(conversationID: $0.text("id"), runID: nil)
                }) {
                    WorkbenchView(conversationID: current.conversationID, runID: current.runID) { requestID in
                        inboxSelection = requestID
                        navigate(.inbox)
                    }
                    .id(current)
                } else {
                    ContentUnavailableView {
                        Label("No conversations yet", systemImage: "text.bubble")
                    } description: {
                        Text("Start a run to open its conversation.")
                    } actions: {
                        Button("New Run…") { startRequested = true }
                            .disabled(!canStart)
                    }
                }
            case .data:
                DataView(openConversation: { showConversation($0, nil) })
            case .settings:
                EmptyView()
            }
        }
    }

    private var gettingStartedScreen: some View {
        GettingStartedView(
            step: GettingStartedStep(phase: host.phase, hasWorkspace: hasWorkspace),
            isDemo: host.isDemoWorkspace,
            canStart: canStart,
            hostError: host.errorMessage,
            openDemo: openDemo,
            chooseProject: chooseProject,
            reconnect: host.reconnect,
            openSettings: { destination = .settings },
            finish: { finishGettingStarted() },
            startRun: { startRequested = true },
            openBoard: { finishGettingStarted(at: .board) }
        )
    }

    private var welcomeScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScreenHeading("Open a workspace", subtitle: "Conversation history stays on this Mac.")
                VStack(alignment: .leading, spacing: 10) {
                    Button(action: openDemo) {
                        ShellRow(title: "Juniper demo", subtitle: "Try questions and approvals without an account.",
                                 icon: "sparkles", badge: "Offline", tint: .indigo)
                    }
                    .buttonStyle(.plain)
                    Button(action: chooseProject) {
                        ShellRow(title: "Open Project…", subtitle: "Choose the folder Interleave can read.",
                                 icon: "folder", badge: "This Mac", tint: .secondary)
                    }
                    .buttonStyle(.plain)
                }
                .disabled(host.phase == "connecting")
                if host.phase == "connecting" {
                    ProgressView("Starting the local host…")
                        .controlSize(.small)
                }
                if host.phase == "offline" {
                    if let errorMessage = host.errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    AdaptiveControls {
                        Button("Try Again") { host.reconnect() }
                        Button("Open Settings") { destination = .settings }
                    }
                }
            }
            .padding(26)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var searchScreen: some View {
        let matches = conversations.filter { $0.text("title").localizedCaseInsensitiveContains(searchInput) }
        let requests = host.snapshot.rows("requests").reversed().filter {
            $0.text("text").localizedCaseInsensitiveContains(searchInput)
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ScreenHeading("Search results", subtitle: "Conversations and requests in this workspace")
                if matches.isEmpty && requests.isEmpty {
                    ContentUnavailableView.search(text: searchInput)
                }
                if !matches.isEmpty {
                    SectionLabel("Conversations")
                    ForEach(matches, id: \.rowID) { conversation in
                        searchResult(conversation.text("title")) {
                            showConversation(conversation.text("id"), nil)
                        }
                    }
                }
                if !requests.isEmpty {
                    SectionLabel("Requests")
                    ForEach(requests, id: \.rowID) { request in
                        searchResult(request.text("text")) {
                            inboxSelection = request.text("id")
                            navigate(.inbox)
                            query = ""
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func searchResult(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(workbenchAccent)
        }
        .buttonStyle(.plain)
    }

    private var connectionBanner: some View {
        AdaptiveControls {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(host.pending ? "Delivery unconfirmed" : "Local host offline")
                        .font(.callout.weight(.semibold))
                    if host.pending {
                        Text(host.retryAllowed
                             ? "The host has no receipt. Retrying uses the same operation ID."
                             : "Check for a receipt before sending anything again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            AdaptiveControls {
                if host.phase == "offline" {
                    Button("Reconnect") { host.reconnect() }
                } else {
                    Button("Check Delivery") { Task { await host.checkPending() } }
                        .disabled(host.busy || host.phase != "online")
                    if host.retryAllowed {
                        Button("Retry Same Action") { Task { await host.retryPending() } }
                            .disabled(host.busy || host.phase != "online")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(.quaternary.opacity(0.3))
    }

    private func sidebarLink<Trailing: View>(
        _ title: String, icon: String, selected: Bool, action: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Label(title, systemImage: icon)
                    .lineLimit(1)
                Spacer(minLength: 0)
                trailing()
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .foregroundStyle(selected ? workbenchAccent : Color.primary)
            .background(selected ? workbenchAccent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 7, bottom: 0, trailing: 7))
    }

    private func showConversation(_ conversationID: String, _ runID: String?) {
        guard !conversationID.isEmpty else { return }
        selection = SessionSelection(conversationID: conversationID, runID: runID)
        query = ""
        destination = .workbench
    }

    private func finishGettingStarted(at target: Destination = .inbox) {
        UserDefaults.standard.set(true, forKey: GettingStartedStep.finishedKey)
        showingGettingStarted = false
        query = ""
        destination = target
    }

    private func openDemo() {
        query = ""
        destination = .inbox
        host.startDemo()
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.title = "Open Project"
        panel.prompt = "Review Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { result in
            if result == .OK, let url = panel.url {
                projectCandidate = ProjectCandidate(url: url.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
    }

    private func projectReview(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            ScreenHeading("Trust this project folder?", subtitle: "Interleave can read files in this folder. Saving an edit requires your approval.")
            Text(url.path)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            Text("The engine receives the task and any file excerpts you select for a handoff.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { projectCandidate = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Trust & Open") {
                    projectCandidate = nil
                    destination = .inbox
                    query = ""
                    host.openProject(url)
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.busy || host.phase == "connecting")
            }
        }
        .padding(24)
        .frame(width: 470)
    }
}

private struct AppMenu: View {
    @EnvironmentObject private var host: HostModel
    @Environment(\.openWindow) private var openWindow
    @Binding var inboxSelection: String?
    let openInbox: () -> Void

    var body: some View {
        let requests = host.phase == "online" ? pendingInboxRequests(host.snapshot) : []
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("Interleave", systemImage: "rectangle.stack")
                    .font(.headline)
                Spacer()
                let indicator = HostIndicator(phase: host.phase)
                indicator
                    .labelStyle(.iconOnly)
                    .help(indicator.title)
            }
            Divider()
            if requests.isEmpty {
                Text(host.phase == "online" ? "No requests need input." : "Open the workbench to connect a workspace.")
                    .foregroundStyle(.secondary)
            } else {
                Text("\(requests.count) waiting for input")
                    .font(.callout.weight(.semibold))
                ForEach(Array(requests.prefix(2).enumerated()), id: \.offset) { index, request in
                    Button {
                        inboxSelection = request.text("id")
                        showInbox()
                    } label: {
                        Label(request.text("kind") == "approval" ? "Review approval" : "Reply to question",
                              systemImage: request.text("kind") == "approval"
                                  ? "hand.raised" : "questionmark.bubble")
                    }
                    .accessibilityIdentifier("menu-request-\(index)")
                }
            }
            Button(host.phase == "online" ? "Open Inbox" : "Open Workbench", action: showInbox)
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(width: 306)
    }

    private func showInbox() {
        openInbox()
        NSApplication.shared.activate()
        openWindow(id: "workbench")
    }
}
