import AppKit
import SwiftUI

@main
struct InterleaveApp: App {
    @StateObject private var host = HostModel()
    @StateObject private var workbenchDrafts = WorkbenchDrafts()
    @StateObject private var updates = UpdateModel()
    @State private var destination: Destination = .board
    @State private var selection: SessionSelection?
    @State private var inboxSelection: String?
    @State private var showingFirstTask = false
    @State private var checkingFromMenu = false

    var body: some Scene {
        Window("Interleave", id: "workbench") {
            AppShell(destination: $destination, selection: $selection, inboxSelection: $inboxSelection,
                     showingFirstTask: $showingFirstTask, navigate: navigate)
                .environmentObject(host)
                .environmentObject(workbenchDrafts)
                .environmentObject(updates)
                .tint(workbenchAccent)
                .frame(minWidth: 700, minHeight: 500)
                .task {
                    updates.start()
                    if ProcessInfo.processInfo.arguments.contains("--demo"), host.phase == "idle" {
                        host.startDemo()
                    }
                }
        }
        .defaultSize(width: 1280, height: 790)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Task…") {
                    destination = .board
                    showingFirstTask = true
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!host.detailReady || !host.snapshot.obj("project").flag("available") || showingFirstTask)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    destination = .settings
                    NSApplication.shared.activate()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            UpdateCommands(updates: updates, checkingFromMenu: $checkingFromMenu)
            GettingStartedCommands {
                navigate(to: .board)
            }
            CommandMenu("Project") {
                ForEach(Array(Destination.allCases.enumerated()), id: \.element) { index, item in
                    Button(item.title) { navigate(to: item) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
                Divider()
                Button("Refresh Board") { Task { await host.refresh() } }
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

    var title: String {
        switch self {
        case .workbench: "Conversations"
        case .data: "Import and Export"
        default: rawValue.capitalized
        }
    }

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
    @EnvironmentObject private var updates: UpdateModel
    @Binding var destination: Destination
    @Binding var selection: SessionSelection?
    @Binding var inboxSelection: String?
    @Binding var showingFirstTask: Bool
    let navigate: (Destination) -> Void
    @State private var projectCandidate: ProjectCandidate?
    @State private var projectError: String?
    @State private var editor: ProjectEditor?
    @State private var activeProjectID: UUID?
    @State private var missingFolderProject: MissingFolder?
    @State private var showingUpdateOffer = false
    @AppStorage(WorkingProjects.storageKey) private var workingProjectData = Data()

    private struct MissingFolder: Identifiable {
        let project: WorkingProject
        let folder: WorkingFolder
        var id: UUID { project.id }
    }

    private struct ProjectEditor: Identifiable {
        var project: WorkingProject?
        var id: String { project?.id.uuidString ?? "new" }
    }

    private var savedProjects: WorkingProjects { WorkingProjects(data: workingProjectData) }
    private var activeProject: WorkingProject? { savedProjects.projects.first { $0.id == activeProjectID } }
    @State private var pendingProjectChange: (() -> Void)?
    @State private var projectOpening: ProjectCandidate?
    @State private var firstPrompt = ""
    @State private var folderDrafts: [String: (text: String, engine: String)] = [:]
    @State private var toolCheck = ToolCheck.checking
    @State private var toolCheckVersion = 0
    @State private var showingFirstTaskHerdr = false
    @AppStorage("RecentProjectFolders") private var recentProjectData = Data()
    @AppStorage("RecentProjectIdentities") private var recentIdentityData = Data()
    @State private var taskEngine = ""
    @State private var boardPresentation = BoardPresentation()
    @State private var query = ""
    @State private var columns: NavigationSplitViewVisibility = .automatic

    private struct ProjectCandidate: Identifiable {
        let url: URL
        let identity: ProjectFolderIdentity?

        init(url: URL) {
            self.url = url
            self.identity = ProjectFolderIdentity(url)
        }

        var id: URL { url }
    }

    private var project: JSONObject { host.snapshot.obj("project") }
    private var hasWorkspace: Bool { !project.text("id").isEmpty }
    private var canStart: Bool {
        host.phase == "online" && !host.pending && !host.busy && project.flag("available")
    }
    private var conversations: [JSONObject] { Array(host.snapshot.rows("conversations").reversed()) }
    private var searchInput: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var recentProjects: [String] {
        (try? JSONDecoder().decode([String].self, from: recentProjectData)) ?? []
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            projectSidebar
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
                        screen.searchable(text: $query, placement: .toolbar, prompt: "Search tasks and requests")
                    } else {
                        screen
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if destination != .board && destination != .settings && hasWorkspace && !showingFirstTask {
                        Button("New Task…", systemImage: "square.and.pencil", action: newTask)
                            .disabled(!canStart)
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
            .navigationTitle(activeProject?.name ?? (hasWorkspace ? project.text("name") : "Interleave"))
        }
        .sheet(item: $editor) { item in
            NewProjectView(existing: item.project) { name, folders in
                saveProject(name: name, folders: folders, existing: item.project)
            }
        }
        .sheet(item: $missingFolderProject) { missing in
            let item = missing.project
            VStack(alignment: .leading, spacing: 14) {
                ScreenHeading("Choose a working folder", subtitle: item.name)
                Text("“" + missing.folder.name + "” moved or changed. Choose another folder or update the project.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(item.folders.filter(\.isAvailable)) { folder in
                    Button(recentProjectLabel(folder.path, among: item.folders.map(\.path))) {
                        missingFolderProject = nil
                        openNamedProject(item, folder: folder)
                    }
                }
                HStack {
                    Button("Cancel") { missingFolderProject = nil }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Edit Working Folders…") {
                        missingFolderProject = nil
                        editor = ProjectEditor(project: item)
                    }
                }
            }
            .padding(24)
            .frame(width: 440)
        }
        .task(id: updates.offeredRelease) {
            guard updates.offeredRelease != nil else {
                showingUpdateOffer = false
                return
            }
            guard !showingUpdateOffer else { return }
            // A check can finish while a project or draft editor is already open.
            while updatePresentationWindow()?.attachedSheet != nil || NSApp.modalWindow != nil {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            showingUpdateOffer = true
        }
        .sheet(isPresented: $showingUpdateOffer, onDismiss: { updates.later() }) {
            if let release = updates.offeredRelease {
                UpdateOfferView(
                    release: release,
                    hasUnsentTask: {
                        !firstPrompt.isEmpty || folderDrafts.values.contains { !$0.text.isEmpty }
                    },
                    projectDialogOpen: {
                        editor != nil || missingFolderProject != nil || projectCandidate != nil || pendingProjectChange != nil
                    }
                )
            }
        }
        .onChange(of: updates.installationResult?.message, initial: true) { _, message in
            if message != nil { destination = .settings }
        }
        .sheet(item: $projectCandidate) { candidate in
            projectReview(candidate)
        }
        .confirmationDialog("Leave this working folder?", isPresented: Binding(
            get: { pendingProjectChange != nil },
            set: { if !$0 { pendingProjectChange = nil } }
        ), titleVisibility: .visible, presenting: pendingProjectChange) { change in
            Button("Interrupt Tasks and Leave", role: .destructive) {
                guard !host.busy, !host.pending else { return }
                change()
            }
            Button("Stay in Folder", role: .cancel) {}
        } message: { _ in
            Text("Leaving interrupts running tasks in this folder.")
        }
        .alert("Project folder unavailable", isPresented: Binding(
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
                destination = .board
            }
        }
        .onChange(of: project.text("id")) { _, id in
            if id.isEmpty {
                resetWorkspaceSelection()
            } else {
                let draft = folderDrafts.removeValue(forKey: id)
                firstPrompt = draft?.text ?? ""
                taskEngine = draft?.engine ?? ""
            }
        }
        .onChange(of: host.newTaskDelivery) { _, delivery in
            guard let delivery, delivery.projectID == project.rowID else { return }
            if delivery.matchesDraft(projectID: project.rowID, engineID: taskEngine, prompt: firstPrompt) {
                firstPrompt = ""
            }
            showingFirstTask = false
            selection = SessionSelection(conversationID: delivery.conversationID, runID: delivery.runID)
            boardPresentation = BoardPresentation()
            boardPresentation.selectedID = "run-" + delivery.runID
            boardPresentation.returnFromLane = .queued
            query = ""
            destination = .board
        }
    }

    @ViewBuilder
    private var screen: some View {
        if destination == .settings {
            VStack(alignment: .leading, spacing: 0) {
                if showingFirstTask || !hasWorkspace {
                    Button(showingFirstTask && hasWorkspace ? "Back to Task" : "Back to Projects", systemImage: "chevron.left") {
                        destination = .board
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                }
                MacSettings(chooseProject: createProject, openDemo: openDemo, closeProject: closeProject)
            }
        } else if !hasWorkspace {
            welcomeScreen
        } else if showingFirstTask {
            ScrollView {
                StartRunForm(
                    prompt: $firstPrompt,
                    engineID: $taskEngine,
                    cancel: { showingFirstTask = false },
                    openSettings: { destination = .settings },
                    openHerdr: host.isDemoWorkspace ? nil : { showingFirstTaskHerdr = true }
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
                    newTask()
                }
            case .board:
                BoardView(presentation: $boardPresentation, openConversation: showConversation, chooseProject: createProject) {
                    newTask()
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
                        Text("Start a task to open its conversation.")
                    } actions: {
                        Button("New Task…", action: newTask)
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
            savedProjects: savedProjects.projects,
            openSaved: { openNamedProject($0) },
            newProject: createProject,
            openRecent: openRecent,
            findPreviousFolder: findPreviousFolder,
            hasFolderHistory: host.hasFolderHistory,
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
                ScreenHeading("Search results", subtitle: "Conversations and requests in this folder")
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
                             : "Check whether your last action went through before you try again.")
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
        taskEngine = ""
    }

    private var projectSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            projectSwitcher
                .padding(12)
            if let activeProject, hasWorkspace {
                workingFolderMenu(activeProject)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            List {
                ForEach(hasWorkspace ? [Destination.board, .inbox] : [], id: \.self) { item in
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
                Button("Conversations") { query = ""; navigate(.workbench) }
                Button("Import and Export…") { query = ""; navigate(.data) }
                Divider()
                Button("Settings…") { destination = .settings }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .accessibilityLabel("More project tools")
            .menuStyle(.borderlessButton)
            .padding(12)
        }
        .navigationSplitViewColumnWidth(min: 183, ideal: 214, max: 260)
    }

    private var projectSwitcher: some View {
        Menu {
            Button("New Project…", action: createProject)
            if let activeProject {
                Button("Edit Project…") { editor = ProjectEditor(project: activeProject) }
            }
            let otherProjects = savedProjects.projects.filter { $0.id != activeProjectID }
            if !otherProjects.isEmpty {
                Section("Your projects") {
                    ForEach(otherProjects) { item in
                        Button(item.name) { openNamedProject(item) }
                    }
                }
            }
            let others = recentProjects.filter { $0 != host.projectFolder?.path }
            if !others.isEmpty {
                Section("Previously opened folders") {
                    ForEach(others, id: \.self) { path in
                        let url = URL(fileURLWithPath: path, isDirectory: true)
                        Button(recentProjectLabel(path, among: recentProjects)) { openRecent(url) }
                    }
                }
            }
            Divider()
            Button("Try Offline Demo", action: openDemo)
            if host.phase != "idle" {
                Button("Close Project", action: closeProject)
            }
        } label: {
            Label(activeProject?.name ?? (hasWorkspace ? project.text("name") : "Projects"), systemImage: "folder")
                .font(.headline)
                .lineLimit(1)
        }
        .accessibilityLabel("Switch project")
        .help("Switch project")
        .disabled(host.busy || host.pending || host.phase == "connecting")
    }

    private func workingFolderMenu(_ item: WorkingProject) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Working folder").font(.caption).foregroundStyle(.secondary)
            Menu {
                ForEach(item.folders) { folder in
                    Button {
                        openNamedProject(item, folder: folder)
                    } label: {
                        let label = recentProjectLabel(folder.path, among: item.folders.map(\.path))
                        if folder == item.selectedFolder { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                }
                Divider()
                Button("Edit Working Folders…") { editor = ProjectEditor(project: item) }
            } label: {
                Text(item.selectedFolder?.name ?? "Choose Folder").lineLimit(1)
            }
            .accessibilityLabel("Working folder")
            .accessibilityValue(item.selectedFolder?.name ?? "")
            .help(item.selectedFolder?.path ?? "")
            .disabled(host.busy || host.pending || host.phase == "connecting")
        }
    }

    private func newTask() {
        query = ""
        destination = .board
        showingFirstTask = true
    }

    private func changeProject(_ change: @escaping () -> Void) {
        guard !host.busy, !host.pending else { return }
        let action = {
            if !project.rowID.isEmpty, !firstPrompt.isEmpty {
                folderDrafts[project.rowID] = (firstPrompt, taskEngine)
            }
            change()
        }
        if host.snapshot.rows("runs").contains(where: {
            activeDetailRuns.contains($0.text("status")) && !$0.text("engine").hasPrefix("herdr-")
        }) {
            pendingProjectChange = action
        } else {
            action()
        }
    }

    private func closeProject() {
        changeProject {
            host.disconnect()
            activeProjectID = nil
            projectOpening = nil
            destination = .board
            showingFirstTask = false
        }
    }

    private func openDemo() {
        if host.isDemoWorkspace && host.phase == "online" { navigate(.board); return }
        changeProject(startDemo)
    }

    private func startDemo() {
        activeProjectID = nil
        resetWorkspaceSelection()
        projectOpening = nil
        firstPrompt = ""
        showingFirstTask = false
        destination = .board
        host.startDemo()
    }

    private func findPreviousFolder() {
        let panel = NSOpenPanel()
        panel.title = "Open a previously used folder"
        panel.prompt = "Open Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.begin { result in
            if result == .OK, let url = panel.url {
                openRecent(url.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
    }

    private func openRecent(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            projectError = "Interleave couldn’t find “" + url.lastPathComponent + "”. Choose its current folder."
            return
        }
        let candidate = ProjectCandidate(url: url)
        if activeProjectID == nil, host.phase == "online", host.projectFolder?.standardizedFileURL.path == url.standardizedFileURL.path {
            navigate(.board)
            return
        }
        let trusted = (try? JSONDecoder().decode([String: ProjectFolderIdentity].self, from: recentIdentityData)) ?? [:]
        if let identity = candidate.identity, trusted[url.path] == identity {
            changeProject { openProject(candidate) }
        } else {
            projectCandidate = ProjectCandidate(url: url.resolvingSymlinksInPath())
        }
    }

    private func openProject(_ candidate: ProjectCandidate) {
        activeProjectID = nil
        resetWorkspaceSelection()
        projectOpening = candidate
        firstPrompt = ""
        showingFirstTask = false
        destination = .board
        host.openProject(candidate.url)
    }

    private func rememberProject(_ candidate: ProjectCandidate) {
        let path = candidate.url.path
        let projects = Array(([path] + recentProjects.filter { $0 != path }).prefix(5))
        if let data = try? JSONEncoder().encode(projects) { recentProjectData = data }
        var trusted = (try? JSONDecoder().decode([String: ProjectFolderIdentity].self, from: recentIdentityData)) ?? [:]
        trusted = trusted.filter { projects.contains($0.key) }
        trusted[path] = candidate.identity == ProjectFolderIdentity(candidate.url) ? candidate.identity : nil
        if let data = try? JSONEncoder().encode(trusted) { recentIdentityData = data }
    }

    private func createProject() {
        editor = ProjectEditor()
    }

    private func saveProject(name: String, folders: [WorkingFolder], existing: WorkingProject?) {
        guard var item = existing ?? WorkingProject(name: name, folders: folders),
              item.update(name: name, folders: folders) else { return }
        openNamedProject(item)
    }

    private func openNamedProject(_ item: WorkingProject, folder: WorkingFolder? = nil) {
        guard let folder = folder ?? item.selectedFolder else { return }
        var next = item
        guard next.selectFolder(folder) else {
            missingFolderProject = MissingFolder(project: item, folder: folder)
            return
        }
        func saveSelection() {
            var projects = savedProjects
            projects.save(next)
            workingProjectData = projects.data
        }
        if activeProjectID == item.id && activeProject?.selectedFolder == folder && host.phase == "online" && host.projectFolder?.path == folder.path {
            saveSelection()
            navigate(.board)
            return
        }
        changeProject {
            guard folder.isAvailable else {
                projectError = "“" + folder.name + "” moved or changed. Choose it again in Edit Project."
                return
            }
            saveSelection()
            activeProjectID = next.id
            projectOpening = nil
            resetWorkspaceSelection()
            firstPrompt = ""
            showingFirstTask = false
            destination = .board
            host.openProject(folder.url, savedProject: (next.id, folder))
        }
    }

    private func projectReview(_ candidate: ProjectCandidate) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            ScreenHeading("Trust this project folder?", subtitle: "Interleave can read files in this folder. Saving an edit requires your approval.")
            Text(candidate.url.path)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            Text("You choose which file excerpts to send when you change engines.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { projectCandidate = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Trust & Open") {
                    projectCandidate = nil
                    guard candidate.identity == ProjectFolderIdentity(candidate.url) else {
                        projectError = "The folder changed while it was open for review. Choose it again."
                        return
                    }
                    changeProject { openProject(candidate) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.busy || host.pending || host.phase == "connecting")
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
                Text(host.phase == "online" ? "No requests need input." : "Open a project to see its requests.")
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
            Button(host.phase == "online" ? "Open Inbox" : "Open Projects", action: showInbox)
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
