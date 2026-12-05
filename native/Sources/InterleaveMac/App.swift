import AppKit
import SwiftUI

@main
struct InterleaveApp: App {
    @StateObject private var host = HostModel()
    @StateObject private var workbenchDrafts = WorkbenchDrafts()
    @State private var destination: Destination = .inbox
    @State private var selection: SessionSelection?
    @State private var inboxSelection: String?
    @State private var showingFirstTask = false

    var body: some Scene {
        Window("Interleave", id: "workbench") {
            AppShell(destination: $destination, selection: $selection, inboxSelection: $inboxSelection,
                     showingFirstTask: $showingFirstTask, navigate: navigate)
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
                showingFirstTask = host.phase == "online" && projectEntry(host.snapshot) == .firstTask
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
        if target != .settings { showingFirstTask = false }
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
    @Binding var showingFirstTask: Bool
    let navigate: (Destination) -> Void
    @State private var projectCandidate: ProjectCandidate?
    @State private var projectError: String?
    @State private var projectOpening: URL?
    @State private var firstPrompt = ""
    @State private var toolCheck = ToolCheck.checking
    @State private var toolCheckVersion = 0
    @State private var showingFirstTaskHerdr = false
    @AppStorage("RecentProjectFolders") private var recentProjectData = Data()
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
    private var recentProjects: [String] {
        (try? JSONDecoder().decode([String].self, from: recentProjectData)) ?? []
    }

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
                    ForEach(hasWorkspace ? Destination.allCases : [.settings], id: \.self) { item in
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
                    Button("New Project…", action: createProject)
                    Button("Open Existing Folder…", action: chooseProject)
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
                    if hasWorkspace && destination != .settings && !showingFirstTask {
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
                    if destination != .settings && hasWorkspace && !showingFirstTask {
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
            StartRunSheet(onStart: showConversation)
                .environmentObject(host)
        }
        .alert("Couldn’t create project", isPresented: Binding(
            get: { projectError != nil },
            set: { if !$0 { projectError = nil } }
        )) {
            Button("OK") { projectError = nil }
        } message: {
            Text(projectError ?? "")
        }
        .onChange(of: hasWorkspace, initial: true) { _, open in
            columns = open ? .all : .detailOnly
        }
        .onChange(of: host.phase) { _, phase in
            if phase == "online", let projectOpening {
                rememberProject(projectOpening)
                self.projectOpening = nil
                resumeProject()
            }
        }
        .onChange(of: project.text("id")) { _, id in
            if id.isEmpty { resetWorkspaceSelection() }
        }
    }

    @ViewBuilder
    private var screen: some View {
        if destination == .settings {
            VStack(alignment: .leading, spacing: 0) {
                if showingFirstTask || !hasWorkspace {
                    Button(showingFirstTask && hasWorkspace ? "Back to Task" : "Back to Projects", systemImage: "chevron.left") {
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
        } else if showingFirstTask {
            ScrollView {
                StartRunForm(
                    prompt: $firstPrompt,
                    firstTask: true,
                    cancel: { showingFirstTask = false },
                    openSettings: { destination = .settings },
                    openHerdr: host.isDemoWorkspace ? nil : { showingFirstTaskHerdr = true },
                    onStart: { conversationID, runID in
                        firstPrompt = ""
                        showingFirstTask = false
                        showConversation(conversationID, runID)
                    }
                )
                .padding(24)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .sheet(isPresented: $showingFirstTaskHerdr) {
                VStack(alignment: .leading, spacing: 14) {
                    DetailSheetHeader(title: "Herdr sessions", description: "")
                    ScrollView { HerdrSessionsView() }
                        .frame(idealHeight: 200, maxHeight: 360)
                    Button("Done") { showingFirstTaskHerdr = false }
                        .keyboardShortcut(.cancelAction)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(24)
                .frame(width: 500)
            }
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

    private var welcomeScreen: some View {
        ProjectStartView(
            phase: host.phase,
            hostError: host.errorMessage,
            tools: toolCheck,
            hasSelectedHost: host.hasSelectedHostExecutable,
            recentProjects: recentProjects,
            newProject: createProject,
            chooseProject: chooseProject,
            openRecent: { projectCandidate = ProjectCandidate(url: $0.resolvingSymlinksInPath()) },
            openDemo: openDemo,
            scan: { Task { await checkTools(useSelectedHost: host.hasSelectedHostExecutable) } },
            reconnect: host.reconnect,
            openSettings: { destination = .settings }
        )
        .task(id: host.resolvedHostExecutable) { await checkTools() }
    }

    private func checkTools(useSelectedHost: Bool = false) async {
        toolCheckVersion += 1
        let version = toolCheckVersion
        if host.hasSelectedHostExecutable && !useSelectedHost {
            toolCheck = .selectedHost
            return
        }
        toolCheck = .checking
        let result = await host.discoverTools(useSelectedHost: useSelectedHost).map(ToolCheck.results) ?? .failed
        if !Task.isCancelled, version == toolCheckVersion { toolCheck = result }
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
        showingFirstTask = false
        selection = SessionSelection(conversationID: conversationID, runID: runID)
        query = ""
        destination = .workbench
    }

    private func resetWorkspaceSelection() {
        selection = nil
        inboxSelection = nil
        boardPresentation = BoardPresentation()
        query = ""
        startRequested = false
    }

    private func resumeProject() {
        switch projectEntry(host.snapshot) {
        case .firstTask:
            showingFirstTask = true
        case .inbox:
            showingFirstTask = false
            destination = .inbox
        case .conversation(let id):
            showingFirstTask = false
            showConversation(id, nil)
        }
    }

    private func openDemo() {
        resetWorkspaceSelection()
        projectOpening = nil
        firstPrompt = ""
        destination = .inbox
        showingFirstTask = true
        host.startDemo()
    }

    private func openProject(_ folder: URL) {
        resetWorkspaceSelection()
        projectOpening = folder
        firstPrompt = ""
        destination = .inbox
        showingFirstTask = true
        query = ""
        host.openProject(folder)
    }

    private func rememberProject(_ folder: URL) {
        let projects = [folder.path] + recentProjects.filter { $0 != folder.path }
        if let data = try? JSONEncoder().encode(Array(projects.prefix(5))) {
            recentProjectData = data
        }
    }

    private func createProject() {
        let panel = NSSavePanel()
        panel.title = "New Project"
        panel.prompt = "Create Project"
        panel.nameFieldLabel = "Project name:"
        panel.canCreateDirectories = true
        panel.begin { result in
            guard result == .OK, let selected = panel.url else { return }
            do {
                openProject(try createProjectDirectory(selected))
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                projectError = "An item already uses that name. Choose a different name or open the existing folder."
            } catch {
                projectError = "Interleave couldn’t create a folder in that location. Choose a different location and try again."
            }
        }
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
                    openProject(url)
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
