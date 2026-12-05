import AppKit
import CryptoKit
import Foundation

struct NewTaskDelivery: Equatable {
    let operationID: String
    let projectID: String
    let engineID: String
    let prompt: String
    let conversationID: String
    let runID: String

    init?(projectID: String, request: JSONObject, result: JSONObject) {
        guard request.text("action") == "start", request.text("conversation_id").isEmpty else { return nil }
        operationID = request.text("op_id")
        self.projectID = projectID
        engineID = request.text("engine")
        prompt = request.text("text")
        conversationID = result.text("conversation_id")
        runID = result.text("run_id")
        guard !operationID.isEmpty, !projectID.isEmpty, !engineID.isEmpty, !prompt.isEmpty,
              !conversationID.isEmpty, !runID.isEmpty else { return nil }
    }

    func matchesDraft(projectID: String, engineID: String, prompt: String) -> Bool {
        self.projectID == projectID && (engineID.isEmpty || self.engineID == engineID) && self.prompt == prompt
    }
}

@MainActor
final class HostModel: ObservableObject {
    @Published private(set) var snapshot: JSONObject = [:]
    private(set) var snapshotUpdatedAt: Date?
    @Published private(set) var phase = "idle"
    @Published private(set) var errorMessage: String?
    @Published private(set) var busy = false
    @Published private(set) var pending = false
    @Published private(set) var retryAllowed = false
    @Published private(set) var newTaskDelivery: NewTaskDelivery?
    @Published var hostExecutable: URL? {
        didSet { preferences.set(hostExecutable?.path, forKey: "HostExecutable") }
    }

    var hasSelectedHostExecutable: Bool {
        hostExecutable != nil || environment["INTERLEAVE_HOST_EXECUTABLE"] != nil
    }

    var resolvedHostExecutable: URL? {
        if let hostExecutable {
            return isExecutable(hostExecutable) ? hostExecutable : nil
        }
        if let configured = environment["INTERLEAVE_HOST_EXECUTABLE"] {
            let url = URL(fileURLWithPath: configured)
            return configured.hasPrefix("/") && isExecutable(url) ? url : nil
        }
        return automaticHostExecutable
    }

    private var automaticHostExecutable: URL? {
        if isHomebrewBundle {
            guard let packagedHost else { return nil }
            let executable = packagedHost.executable.resolvingSymlinksInPath()
            return executable.path.hasPrefix(packagedHost.root.path + "/") && isExecutable(executable) ? executable : nil
        }
        return ["/opt/homebrew/bin/interleave", "/usr/local/bin/interleave", NSHomeDirectory() + "/.local/bin/interleave"]
            .map { URL(fileURLWithPath: $0) }
            .first(where: isExecutable)
    }

    private enum Workspace {
        case demo
        case project(URL, database: URL?)
    }

    private static let reads: Set<String> = ["artifact_read", "handoff_preview", "export", "operation_status", "herdr_attachment",
                                             "herdr_agent_attachment", "herdr_agent_output"]
    private let preferences: UserDefaults
    private let environment: [String: String]
    private let pendingDirectory: URL
    private let isHomebrewBundle: Bool
    private let packagedHost: (executable: URL, root: URL)?
    private var workspace: Workspace?
    private var generation = 0
    private var revision = 0
    @Published private var process: HostProcess?
    private var client: HostClient?
    private var startupDeadline: Task<Void, Never>?
    private var polls: Task<Void, Never>?
    private var refreshing = false
    private var pendingBody: Data?
    private var recoveryUnavailable = false
    private var terminationObserver: NSObjectProtocol?

    init(
        preferences: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) {
        self.preferences = preferences
        self.environment = environment
        let hasBundledHost = bundle.object(forInfoDictionaryKey: "InterleaveBundledHost") as? Bool == true
        isHomebrewBundle = hasBundledHost || bundle.object(forInfoDictionaryKey: "InterleaveHomebrew") as? Bool == true
        let installedBundle = bundle.bundleURL.resolvingSymlinksInPath()
        let keg = installedBundle.deletingLastPathComponent()
        let rack = keg.deletingLastPathComponent()
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        if hasBundledHost {
            packagedHost = (installedBundle.appendingPathComponent("Contents/Resources/host/bin/interleave"), installedBundle)
        } else if isHomebrewBundle, installedBundle.lastPathComponent == "Interleave.app",
                  rack.lastPathComponent == "interleave",
                  rack.deletingLastPathComponent().lastPathComponent == "Cellar",
                  let version, let kegVersion = keg.lastPathComponent.split(separator: "_", maxSplits: 1).first,
                  kegVersion == version {
            packagedHost = (keg.appendingPathComponent("bin/interleave"), keg)
        } else {
            packagedHost = nil
        }
        hostExecutable = preferences.string(forKey: "HostExecutable").map { URL(fileURLWithPath: $0) }
        let stateDirectory = environment["XDG_STATE_HOME"].flatMap { override in
            override.hasPrefix("/") ? URL(fileURLWithPath: override, isDirectory: true) : nil
        } ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        pendingDirectory = stateDirectory.appendingPathComponent("InterleaveMac/Pending", isDirectory: true)
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownForTermination() }
        }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    var isDemoWorkspace: Bool {
        if case .demo = workspace { return true }
        return false
    }

    private var stateDirectory: URL {
        let base = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state")
        return base.appendingPathComponent("interleave", isDirectory: true)
    }

    var hasFolderHistory: Bool {
        let folder = stateDirectory.appendingPathComponent("projects", isDirectory: true)
        let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        return files?.contains { $0.hasSuffix(".sqlite3") } == true
    }

    var hasOpenWorkspace: Bool { workspace != nil }

    var canInstallUpdate: Bool {
        !hasOpenWorkspace && process == nil && !busy && !pending
    }

    var projectFolder: URL? {
        if case .project(let folder, _) = workspace { return folder }
        return nil
    }

    private var childEnvironment: [String: String] {
        var child = environment
        let standardPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        child["PATH"] = [environment["PATH"], standardPath].compactMap { $0 }.joined(separator: ":")
        return child
    }

    func discoverTools(useSelectedHost: Bool = false) async -> [DiscoveredTool]? {
        guard useSelectedHost || !hasSelectedHostExecutable,
              let executable = useSelectedHost ? resolvedHostExecutable : automaticHostExecutable else { return nil }
        let environment = childEnvironment
        return await Task.detached {
            ToolDiscoveryProcess.run(executable: executable, environment: environment)
        }.value
    }

    func startDemo() {
        workspace = .demo
        reconnect()
    }

    func openProject(_ url: URL, savedProject: (id: UUID, folder: WorkingFolder)? = nil) {
        guard url.isFileURL else { return }
        let database = savedProject.map { saved in
            let identity = saved.folder.identity
            let key = [url.path, String(identity.device), String(identity.inode),
                       String(identity.created), String(identity.nanoseconds)].joined(separator: "\0")
            let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return stateDirectory.appendingPathComponent("named-projects")
                .appendingPathComponent(saved.id.uuidString)
                .appendingPathComponent(digest + ".sqlite3")
        }
        workspace = .project(url, database: database)
        reconnect()
    }

    func disconnect() {
        workspace = nil
        resetConnection()
        phase = "idle"
        process?.stop()
    }

    func shutdownForTermination() {
        workspace = nil
        resetConnection()
        phase = "idle"
        process?.terminateOnQuit()
    }

    func reconnect() {
        guard workspace != nil else { return }
        resetConnection()
        phase = "connecting"
        if let process {
            // A late termination owns no newer connection. It releases the old
            // database lock before opening whichever workspace the operator chose last.
            process.stop()
        } else {
            launch()
        }
    }

    func refresh() async {
        guard let client, !refreshing, !busy else { return }
        let current = generation
        let requestRevision = revision
        refreshing = true
        defer { if current == generation { refreshing = false } }
        do {
            let value = try await client.state()
            guard current == generation, requestRevision == revision else { return }
            try ingest(value)
        } catch {
            guard current == generation, requestRevision == revision else { return }
            phase = "offline"
            if snapshot.isEmpty {
                errorMessage = "The local host could not open this folder. Reconnect to try again."
            }
        }
    }

    func command(_ action: String, _ fields: JSONObject = [:]) async throws -> JSONObject {
        let changesState = !Self.reads.contains(action)
        guard let client, phase == "online", !busy else {
            throw HostError.unavailable("The local host is busy or offline. Try again when it is ready.")
        }
        if changesState && (pending || recoveryUnavailable) { throw HostError.uncertain }
        var body = fields
        body["action"] = action
        if changesState { body["op_id"] = UUID().uuidString.lowercased() }
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        if changesState { try storePending(payload) }
        let current = generation
        let result = try await send(payload, using: client, changesState: changesState)
        guard current == generation else { throw CancellationError() }
        publishNewTaskDelivery(for: body, result: result)
        return result
    }

    func checkPending() async {
        guard let pendingBody, let stored = try? JSONSerialization.jsonObject(with: pendingBody) as? JSONObject,
              !busy, phase == "online" else { return }
        let current = generation
        do {
            retryAllowed = false
            let receipt = try await command("operation_status", ["id": stored.text("op_id")])
            guard current == generation else { return }
            switch receipt.text("status") {
            case "committed":
                guard let result = receipt["result"] as? JSONObject else { throw HostError.invalidResponse }
                try storePending(nil)
                publishNewTaskDelivery(for: stored, result: result)
                errorMessage = result.text("status") == "uncertain" ? result.text("detail") : nil
            case "unknown":
                retryAllowed = true
                errorMessage = nil
            default:
                throw HostError.invalidResponse
            }
        } catch {
            guard current == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    func retryPending() async {
        guard let pendingBody, let client, retryAllowed, !busy, phase == "online",
              let stored = try? JSONSerialization.jsonObject(with: pendingBody) as? JSONObject else { return }
        retryAllowed = false
        let current = generation
        do {
            let result = try await send(pendingBody, using: client, changesState: true)
            guard current == generation else { return }
            publishNewTaskDelivery(for: stored, result: result)
        } catch {
            guard current == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func publishNewTaskDelivery(for request: JSONObject, result: JSONObject) {
        if let delivery = NewTaskDelivery(projectID: snapshot.obj("project").rowID, request: request, result: result) {
            newTaskDelivery = delivery
        }
    }

    private func launch() {
        guard let workspace else { return }
        guard let executable = resolvedHostExecutable else {
            if isHomebrewBundle, hostExecutable == nil, environment["INTERLEAVE_HOST_EXECUTABLE"] == nil {
                failLaunch("Reinstall Interleave with Homebrew, or choose the host in Settings.")
                return
            }
            failLaunch("Install the Interleave host or select its executable in Settings.")
            return
        }
        var arguments = ["--no-browser"]
        switch workspace {
        case .demo:
            arguments.append("--demo")
        case .project(let directory, let database):
            arguments += ["--project", directory.path]
            if let database { arguments += ["--db", database.path] }
        }
        let owned = HostProcess()
        process = owned
        let current = generation
        owned.onLaunch = { [weak self, weak owned] result in
            guard let self, let owned, current == generation else { return }
            startupDeadline?.cancel()
            switch result {
            case .success(let endpoint):
                let connected = HostClient(endpoint: endpoint)
                client = connected
                polls = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let self, current == generation else { return }
                        await self.refresh()
                        try? await Task.sleep(for: self.phase == "online" ? .milliseconds(700) : .seconds(2))
                    }
                }
            case .failure(let error):
                failLaunch(error.localizedDescription)
                owned.stop()
            }
        }
        owned.onExit = { [weak self, weak owned] wasStarting in
            guard let self, let owned, process === owned else { return }
            process = nil
            if generation != current {
                if self.workspace != nil { launch() }
            } else if !wasStarting {
                // Invalidate in-flight responses as soon as the child exits.
                generation += 1
                client?.close()
                client = nil
                polls?.cancel()
                busy = false
                if phase == "online" || phase == "connecting" || errorMessage == nil {
                    failLaunch("The local host stopped. Reconnect to reopen the folder.")
                }
            }
        }
        do {
            try owned.start(executable: executable, arguments: arguments, environment: childEnvironment)
            startupDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, current == generation else { return }
                failLaunch("The local host took too long to start. Reconnect to try again.")
                owned.stop()
            }
        } catch {
            process = nil
            failLaunch(error.localizedDescription)
        }
    }

    private func resetConnection() {
        generation += 1
        revision = 0
        client?.close()
        client = nil
        polls?.cancel()
        polls = nil
        startupDeadline?.cancel()
        startupDeadline = nil
        snapshotUpdatedAt = nil
        snapshot = [:]
        newTaskDelivery = nil
        errorMessage = nil
        busy = false
        refreshing = false
        pendingBody = nil
        pending = false
        retryAllowed = false
        recoveryUnavailable = false
    }

    private func failLaunch(_ message: String) {
        phase = "offline"
        errorMessage = message
    }

    private func send(
        _ body: Data, using client: HostClient, changesState: Bool
    ) async throws -> JSONObject {
        let current = generation
        revision += 1
        busy = true
        defer { if current == generation { busy = false } }
        do {
            let reply = try await client.command(body)
            guard current == generation else { throw CancellationError() }
            try ingest(reply.state)
            if changesState { try storePending(nil) }
            errorMessage = reply.result.text("status") == "uncertain" ? reply.result.text("detail") : nil
            return reply.result
        } catch {
            guard current == generation else { throw CancellationError() }
            if changesState, let response = error as? HostError, response.isDefinitiveRejection {
                try storePending(nil)
            }
            if changesState && pending { throw HostError.uncertain }
            throw error
        }
    }

    private func ingest(_ value: JSONObject) throws {
        let project = value.obj("project").text("id")
        let currentProject = snapshot.obj("project").text("id")
        guard value["cursor"] is Int, projectFile(project) != nil, currentProject.isEmpty || project == currentProject else {
            throw HostError.invalidResponse
        }
        guard value.number("cursor") >= snapshot.number("cursor") else { return }
        snapshotUpdatedAt = .now
        snapshot = value
        phase = "online"
        if currentProject.isEmpty {
            errorMessage = nil
            loadPending(for: project)
        }
    }

    private func projectFile(_ project: String) -> URL? {
        guard project.utf8.count == 32,
              project.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return pendingDirectory.appendingPathComponent(project).appendingPathExtension("json")
    }

    private func loadPending(for project: String) {
        guard let file = projectFile(project) else { return }
        do {
            let data = try Data(contentsOf: file)
            guard let body = try JSONSerialization.jsonObject(with: data) as? JSONObject,
                  UUID(uuidString: body.text("op_id")) != nil,
                  !body.text("action").isEmpty, !Self.reads.contains(body.text("action")) else {
                throw HostError.invalidResponse
            }
            pendingBody = data
            pending = true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            recoveryUnavailable = true
            errorMessage = "Interleave could not read the saved status of your last action."
        }
    }

    private func storePending(_ data: Data?) throws {
        guard let file = projectFile(snapshot.obj("project").text("id")) else { throw HostError.invalidResponse }
        do {
            if let data {
                try FileManager.default.createDirectory(
                    at: pendingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
                try data.write(to: file, options: .atomic)
                pendingBody = data
                pending = true
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } else {
                try FileManager.default.removeItem(at: file)
                pendingBody = nil
                pending = false
            }
            retryAllowed = false
        } catch {
            throw HostError.unavailable("Interleave could not save the status of your last action.")
        }
    }

    private func isExecutable(_ url: URL) -> Bool {
        guard url.isFileURL, url.path.hasPrefix("/") else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
    }
}
