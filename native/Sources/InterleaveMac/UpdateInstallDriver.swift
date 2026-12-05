import Darwin
import Foundation

struct UpdateInstallResult {
    let version: String
    let succeeded: Bool
    let message: String
}

struct UpdateInstallDriver: Sendable {
    struct PreparedUpdate: Sendable {
        fileprivate let directory: URL
        fileprivate let arguments: [String]

        fileprivate var helper: URL { directory.appendingPathComponent("update-interleave.sh") }
    }

    private enum Failure: String, LocalizedError {
        case busy
        case anotherInstance
        case offer
        case owner
        case tap
        case download
        case signature
        case launch
        case install
        case interrupted

        var errorDescription: String? {
            switch self {
            case .busy: "An update is already running."
            case .anotherInstance: "Close the other Interleave window and try again."
            case .offer: "The available update changed. Check for updates again."
            case .owner: "Homebrew could not verify this installation. Open the release page to update."
            case .tap: "Homebrew has not picked up this release yet. Try again in a few minutes."
            case .download: "The update could not be downloaded. Check your connection and try again."
            case .signature: "The update could not be verified. Check for updates again."
            case .launch: "Interleave could not start the updater. Try again."
            case .install: "Homebrew could not install the update. Try again or update in Terminal."
            case .interrupted: "The update was interrupted. Check for updates again."
            }
        }
    }

    private let app: URL
    private let helper: URL?
    private let storage: URL
    private let brews: [URL]

    init(
        bundle: Bundle = .main,
        helperURL: URL? = nil,
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Interleave/Updates", isDirectory: true)
    ) {
        app = bundle.bundleURL.standardizedFileURL
        helper = helperURL ?? bundle.url(forResource: "update-interleave", withExtension: "sh")
        storage = directory.standardizedFileURL
        #if arch(arm64)
        let paths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        #else
        let paths = ["/usr/local/bin/brew", "/opt/homebrew/bin/brew"]
        #endif
        brews = paths.map { URL(fileURLWithPath: $0) }
    }

    func isManagedInstallation(currentVersion: String) async -> Bool {
        await Task.detached(priority: .utility) {
            self.owningBrew(currentVersion: currentVersion) != nil
        }.value
    }

    func prepare(currentVersion: String, version: String, sha256: String) async throws -> PreparedUpdate {
        try await Task.detached(priority: .utility) {
            guard let helper = self.helper,
                  let current = StableUpdateVersion(currentVersion),
                  let target = StableUpdateVersion(version),
                  current < target,
                  UpdateRelease(version: target, sha256: sha256) != nil
            else { throw Failure.offer }
            guard let brew = self.owningBrew(currentVersion: currentVersion) else { throw Failure.owner }
            try self.ensureStorage()
            let directory = self.storage.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let prepared = PreparedUpdate(directory: directory, arguments: [self.app.path, currentVersion, version, sha256, brew.path])
            do {
                try FileManager.default.copyItem(at: helper, to: prepared.helper)
                let process = self.process(helper: prepared.helper, arguments: ["prepare", directory.path] + prepared.arguments)
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    let outcome = try? String(contentsOf: directory.appendingPathComponent("preparation"), encoding: .utf8)
                    throw outcome.flatMap { Failure(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .interrupted
                }
                return prepared
            } catch {
                self.discard(prepared)
                throw error
            }
        }.value
    }

    func start(_ update: PreparedUpdate) throws {
        let files = FileManager.default
        guard update.directory.deletingLastPathComponent() == storage,
              files.fileExists(atPath: update.directory.appendingPathComponent("ready").path)
        else { throw Failure.launch }
        let launchLock = storage.appendingPathComponent("launch.lock")
        let descriptor = Darwin.open(launchLock.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.launch }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }

        let lock = storage.appendingPathComponent("updating", isDirectory: true)
        removeAbandonedLock(lock)
        guard mkdir(lock.path, 0o700) == 0 else { throw Failure.busy }
        do {
            let helper = process(helper: update.helper, arguments: [
                "install", update.directory.path,
            ] + update.arguments + [String(getpid())])
            try helper.run()
            try (String(helper.processIdentifier) + "\n").write(
                to: lock.appendingPathComponent("pid"), atomically: true, encoding: .utf8
            )
        } catch {
            try? files.removeItem(at: lock)
            throw Failure.launch
        }
    }

    func discard(_ update: PreparedUpdate) {
        try? FileManager.default.removeItem(at: update.directory)
    }

    func takeResult() -> UpdateInstallResult? {
        let file = storage.appendingPathComponent("last-result")
        guard let value = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file)
        let fields = value.split(separator: "\n")
        guard fields.count == 2,
              StableUpdateVersion(String(fields[0])) != nil
        else { return nil }
        let version = String(fields[0])
        if fields[1] == "installed" {
            return UpdateInstallResult(version: version, succeeded: true, message: "Interleave was updated to \(version).")
        }
        let failure = Failure(rawValue: String(fields[1])) ?? .interrupted
        return UpdateInstallResult(version: version, succeeded: false, message: failure.localizedDescription)
    }

    private func owningBrew(currentVersion: String) -> URL? {
        guard let helper, StableUpdateVersion(currentVersion) != nil else { return nil }
        return brews.first { brew in
            guard FileManager.default.isExecutableFile(atPath: brew.path) else { return false }
            let check = process(helper: helper, arguments: ["check", app.path, currentVersion, brew.path])
            do {
                try check.run()
                check.waitUntilExit()
                return check.terminationStatus == 0
            } catch {
                return false
            }
        }
    }

    private func process(helper: URL, arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["--noprofile", "--norc", helper.path] + arguments
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LC_ALL": "C",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
        ]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func ensureStorage() throws {
        let files = FileManager.default
        try files.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(storage.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), chmod(storage.path, 0o700) == 0
        else { throw Failure.launch }
    }

    private func removeAbandonedLock(_ lock: URL) {
        let files = FileManager.default
        let pidFile = lock.appendingPathComponent("pid")
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 {
            if kill(pid, 0) == -1, errno == ESRCH {
                try? files.removeItem(at: lock)
            }
        } else if let date = try? lock.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  Date().timeIntervalSince(date) > 120 {
            try? files.removeItem(at: lock)
        }
    }

}
