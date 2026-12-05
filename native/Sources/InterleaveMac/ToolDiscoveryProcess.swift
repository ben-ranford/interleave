import Darwin
import Foundation

enum ToolDiscoveryProcess {
    static func run(executable: URL, environment: [String: String]) -> [DiscoveredTool]? {
        let process = Process()
        let output = Pipe()
        let done = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["--discover"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        if done.wait(timeout: .now() + 5) == .timedOut {
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + .milliseconds(250)) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }

        // Discovery prints one small JSON document. A process that inherits the
        // output handle should never keep the first-run screen waiting for EOF.
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let length = read(descriptor, &buffer, buffer.count)
        guard length > 0, length < buffer.count else { return nil }
        let result = try? JSONDecoder().decode(ToolDiscoveryResult.self, from: Data(buffer.prefix(length)))
        return result?.tools
    }
}
