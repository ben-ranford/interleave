import Darwin
import Foundation

@MainActor
final class HostProcess {
    private let process = Process()
    private let output = Pipe()
    private let errors = Pipe()
    private var startupOutput = Data()
    private var startupError = Data()
    private var interruptRequested = false
    private static let interruptGrace: TimeInterval = 5
    private static let terminateGrace: TimeInterval = 1

    var onLaunch: ((Result<HostEndpoint, Error>) -> Void)?
    var onExit: ((Bool) -> Void)?

    func start(executable: URL, arguments: [String], environment: [String: String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { self?.readLaunchOutput(chunk) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self, self.startupError.count < 2048 else { return }
                self.startupError.append(chunk.prefix(2048 - self.startupError.count))
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.didExit() }
        }
        do {
            try process.run()
        } catch {
            closePipes()
            throw HostError.unavailable("Interleave could not start the selected host. Choose an installed Interleave executable in Settings.")
        }
    }

    func stop() {
        guard requestInterrupt() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.interruptGrace) { [weak self] in
            self?.terminateIfRunning()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.interruptGrace + Self.terminateGrace) { [weak self] in
            self?.killIfRunning()
        }
    }

    func terminateOnQuit() {
        _ = requestInterrupt()
        // The normal app run loop is about to stop. Let the host cancel its
        // workers and reap provider processes before any signal escalation.
        waitForExit(upTo: Self.interruptGrace)
        terminateIfRunning()
        waitForExit(upTo: Self.terminateGrace)
        killIfRunning()
    }

    private func requestInterrupt() -> Bool {
        onLaunch = nil
        guard process.isRunning, !interruptRequested else { return false }
        interruptRequested = true
        process.interrupt()
        return true
    }

    private func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }

    private func killIfRunning() {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    private func waitForExit(upTo timeout: TimeInterval) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func readLaunchOutput(_ chunk: Data) {
        guard onLaunch != nil else { return }
        guard startupOutput.count + chunk.count <= 512 else {
            reportLaunch(.failure(HostError.invalidResponse))
            return
        }
        startupOutput.append(chunk)
        guard let newline = startupOutput.firstIndex(of: 10) else { return }
        guard let line = String(data: startupOutput[..<newline], encoding: .utf8) else {
            reportLaunch(.failure(HostError.invalidResponse))
            return
        }
        reportLaunch(Result { try HostEndpoint(launchLine: line) })
    }

    private func reportLaunch(_ result: Result<HostEndpoint, Error>) {
        let handler = onLaunch
        onLaunch = nil
        startupOutput.removeAll()
        handler?(result)
    }

    private func didExit() {
        let wasStarting = onLaunch != nil
        if wasStarting {
            // Surface known startup errors without exposing raw process output.
            let diagnostic = String(decoding: startupError, as: UTF8.self)
            let message = diagnostic.contains("already owns this database")
                ? "This workspace is already open in another Interleave host. Close that host and reconnect."
                : "The local host stopped before opening the workspace. Check the folder and host. If this workspace is already open, close the other host and reconnect."
            reportLaunch(.failure(HostError.unavailable(message)))
        }
        startupError.removeAll()
        closePipes()
        onExit?(wasStarting)
        onExit = nil
    }

    private func closePipes() {
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
    }
}
