import Foundation
import Testing
@testable import InterleaveMac

struct OnboardingTests {
    @Test
    func firstTaskPrefersAnAvailableLiveToolAndKeepsDemoSeparate() {
        let fixture: JSONObject = ["id": "fixture-question", "available": true]
        let unavailable: JSONObject = ["id": "claude", "available": false]
        let configured: JSONObject = ["id": "codex", "available": true]
        #expect(preferredTaskRoute([fixture, unavailable, configured], isDemo: false) == "codex")
        #expect(preferredTaskRoute([fixture, unavailable, configured], isDemo: true) == "fixture-question")
        #expect(preferredTaskRoute([fixture, unavailable], isDemo: false).isEmpty)
        let second: JSONObject = ["id": "grok", "available": true]
        #expect(preferredTaskRoute([configured, second], isDemo: false, lastUsed: "grok") == "grok")
        #expect(preferredTaskRoute([fixture, unavailable, configured], isDemo: false, lastUsed: "claude") == "codex")
    }

    @Test
    func returningProjectTrustRequiresTheSameFolder() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = try createProjectDirectory(temp.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try createProjectDirectory(root.appendingPathComponent("App"))
        let trusted = try #require(ProjectFolderIdentity(folder))
        #expect(ProjectFolderIdentity(folder) == trusted)
        let moved = root.appendingPathComponent("Old")
        try FileManager.default.moveItem(at: folder, to: moved)
        #expect(ProjectFolderIdentity(folder) == nil)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(ProjectFolderIdentity(folder) == nil)
        try FileManager.default.removeItem(at: folder)
        _ = try createProjectDirectory(folder)
        #expect(ProjectFolderIdentity(folder) != trusted)
        #expect(recentProjectLabel("/one/App", among: ["/one/App", "/two/App"]) == "/one/App")
    }

    @Test
    func projectCreationIsExclusiveAndPreservesExistingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Juniper", isDirectory: true)
        let created = try createProjectDirectory(target)
        #expect(created == target.resolvingSymlinksInPath())
        let marker = created.appendingPathComponent("notes.txt")
        try Data("Keep this".utf8).write(to: marker)
        #expect(throws: CocoaError.self) { try createProjectDirectory(target) }
        let contents = try Data(contentsOf: marker)
        #expect(contents == Data("Keep this".utf8))
    }

    @MainActor
    @Test
    func selectedHostDiscoveryRequiresAnExplicitRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defer { preferences.removePersistentDomain(forName: root.lastPathComponent) }
        let executable = root.appendingPathComponent("custom-host")
        let marker = root.appendingPathComponent("called")
        let script = #"""
        #!/bin/sh
        printf 'started' > "$MARKER"
        printf '%s\n' '{"tools":[{"id":"herdr","name":"Herdr","status":"detected","detail":"Terminal sessions."}]}'
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        preferences.set(executable.path, forKey: "HostExecutable")
        let host = HostModel(preferences: preferences, environment: ["MARKER": marker.path])
        #expect(host.hasSelectedHostExecutable)
        #expect(await host.discoverTools() == nil)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let explicit = await host.discoverTools(useSelectedHost: true)
        #expect(explicit?.first?.id == "herdr")
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func discoveryRunsTheOneShotCommandAndParsesItsReportedStatus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("host")
        let script = #"""
        #!/bin/sh
        test "$#" -eq 1 && test "$1" = "--discover" || exit 2
        printf '%s\n' '{"tools":[{"id":"herdr","name":"Herdr","status":"needs_setup","detail":"Check Terminal."}]}'
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let tools = try #require(ToolDiscoveryProcess.run(executable: executable, environment: [:]))
        #expect(tools.count == 1)
        #expect(tools.first?.id == "herdr")
        #expect(tools.first?.status == .needsSetup)
    }
}
