import Foundation
import Testing
@testable import InterleaveMac

struct HostTests {
    @Test func testLaunchURLAcceptsOnlyCanonicalIPv4Loopback() throws {
        let token = String(repeating: "a", count: 43)
        let endpoint = try HostEndpoint(launchLine: "http://127.0.0.1:49152/#\(token)")
        #expect(endpoint.origin.absoluteString == "http://127.0.0.1:49152")
        for address in [
            "https://127.0.0.1:49152/#\(token)",
            "http://localhost:49152/#\(token)",
            "http://127.0.0.2:49152/#\(token)",
            "http://127.0.0.1.evil.test:49152/#\(token)",
            "http://operator@127.0.0.1:49152/#\(token)",
            "http://127.0.0.1:0/#\(token)",
            "http://127.0.0.1:65536/#\(token)",
            "http://127.0.0.1:49152/other#\(token)",
            "http://127.0.0.1:49152/?host=local#\(token)",
            "http://127.0.0.1:49152/#short",
            "http://127.0.0.1:49152/#%61\(token.dropFirst())",
        ] {
            #expect(throws: HostError.self) { try HostEndpoint(launchLine: address) }
        }
    }

    @MainActor
    @Test func testHostReadsAStartupLineWrittenInTwoParts() async throws {
        let host = HostProcess()
        var launch: Result<HostEndpoint, Error>?
        host.onLaunch = { launch = $0 }
        defer { host.terminateOnQuit() }
        let line = "http://127.0.0.1:49152/#"
        let token = String(repeating: "a", count: 43)
        try host.start(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s' "$1"; /bin/sleep 0.1; printf '%s\n' "$2"; exec /bin/sleep 15"#,
                        "interleave-startup", line, token],
            environment: [:]
        )
        try await eventually { launch != nil }
        let endpoint = try #require(launch).get()
        #expect(endpoint.origin.absoluteString == "http://127.0.0.1:49152")
    }

    @MainActor
    @Test func testRealHostReceivesQuestionAndDenialAndKeepsReceipts() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let source = URL(fileURLWithPath: #filePath)
        let repository = (0..<4).reduce(source) { path, _ in path.deletingLastPathComponent() }
        let model = try harness.model(
            command: #"exec /usr/bin/env python3 -m interleave "$@""#,
            extra: ["PYTHONPATH": repository.path]
        )
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        let initialProject = model.snapshot.obj("project").text("id")
        let engines = model.snapshot.rows("engines")
        #expect(Set(engines.map { $0.text("id") }) == ["fixture-question", "fixture-approval"])
        let artifact = try await model.command("artifact_read", ["path": "station.diff"])
        #expect(!artifact.isEmpty)

        for engine in engines {
            let started = try await model.command("start", [
                "engine": engine.text("id"),
                "expected_account": engine.text("account"),
                "expected_model": engine.text("model"),
                "text": "Review the native fixture.",
            ])
            #expect(model.newTaskDelivery?.runID == started.text("run_id"))
            #expect(model.newTaskDelivery?.conversationID == started.text("conversation_id"))
        }
        try await eventually {
            model.snapshot.rows("requests").filter { $0.text("status") == "pending" }.count == 2
        }
        for request in model.snapshot.rows("requests") {
            var fields: JSONObject = [
                "id": request.text("id"), "run_id": request.text("run_id"),
                "conversation_id": request.text("conversation_id"), "digest": request.text("digest"),
            ]
            if request.text("kind") == "question" {
                fields["text"] = "Juniper"
                _ = try await model.command("answer", fields)
            } else {
                fields["decision"] = "deny"
                _ = try await model.command("decide", fields)
            }
        }
        try await eventually {
            let runs = model.snapshot.rows("runs")
            return runs.count == 2 && runs.allSatisfy { $0.text("status") == "succeeded" }
        }
        #expect(model.snapshot.rows("receipts").filter { $0.text("kind") == "decision" && $0.text("status") == "delivered" }.count == 2)
        model.reconnect()
        try await expectOnline(model)
        #expect(model.snapshot.obj("project").text("id") == initialProject)
        #expect(model.snapshot.rows("runs").count == 2)
    }

    @MainActor
    @Test func namedProjectsKeepSeparateHistoriesForTheSameWorkingFolder() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let source = URL(fileURLWithPath: #filePath)
        let repository = (0..<4).reduce(source) { path, _ in path.deletingLastPathComponent() }
        let model = try harness.model(command: #"exec /usr/bin/env python3 -m interleave "$@""#,
                                      extra: ["PYTHONPATH": repository.path])
        defer { model.shutdownForTermination() }
        let api = try #require(WorkingFolder(url: try createFixtureDirectory(harness.directory.appendingPathComponent("API"))))
        let web = try #require(WorkingFolder(url: try createFixtureDirectory(harness.directory.appendingPathComponent("Web"))))
        let project = UUID()

        func history(_ folder: WorkingFolder, _ id: UUID?) async throws -> String {
            model.openProject(folder.url, savedProject: id.map { ($0, folder) })
            try await expectOnline(model)
            return try #require(model.snapshot.obj("project")["id"] as? String)
        }
        let original = try await history(api, project)
        let otherFolder = try await history(web, project)
        let otherProject = try await history(api, UUID())
        let oldHistory = try await history(api, nil)
        let reopened = try await history(api, project)
        #expect(Set([original, otherFolder, otherProject, oldHistory]).count == 4)
        #expect(reopened == original)
        let files = try FileManager.default.contentsOfDirectory(atPath: api.path)
        #expect(files.isEmpty)
    }

    @MainActor
    @Test func testQuitReapsTheProviderForAnActiveOfflineRequest() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let source = URL(fileURLWithPath: #filePath)
        let repository = (0..<4).reduce(source) { path, _ in path.deletingLastPathComponent() }
        let wrapper = harness.directory.appendingPathComponent("instrumented-host.py")
        try Self.instrumentedHost.write(to: wrapper, atomically: true, encoding: .utf8)
        let model = try harness.model(
            command: #"exec /usr/bin/env python3 "$INTERLEAVE_TEST_SERVER" "$@""#,
            extra: ["PYTHONPATH": repository.path, "INTERLEAVE_TEST_SERVER": wrapper.path]
        )
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        _ = try await model.command("start", [
            "engine": "fixture-question", "expected_account": "Offline", "expected_model": "",
            "text": "Verify cleanup while this offline request waits for an answer.",
        ])
        try await eventually {
            model.snapshot.rows("requests").contains { $0.text("status") == "pending" }
        }
        let providerStopped = harness.directory.appendingPathComponent("provider-cleanup")
        #expect(!FileManager.default.fileExists(atPath: providerStopped.path))
        model.shutdownForTermination()
        #expect(try String(contentsOf: providerStopped, encoding: .utf8) == "reaped")
        // Reopen the same workspace to also verify release of the database lock.
        model.startDemo()
        try await expectOnline(model)
        #expect(model.snapshot.rows("runs").first?.text("status") == "interrupted")
    }

    private static let instrumentedHost = #"""
        import os
        import pathlib
        import sys

        from interleave import __main__, host
        from interleave.engines import _provider

        run_fixture = host.run_fixture
        marker = pathlib.Path(os.environ["XDG_STATE_HOME"]) / "provider-cleanup"

        def observe_cleanup(engine, project, prompt, emit, cancel):
            command = [sys.executable, "-c", "from time import sleep; sleep(15)"]
            with _provider(command, project, os.environ, cancel) as stream:
                run_fixture(engine, project, prompt, emit, cancel)
            if stream.process.poll() is not None:
                marker.write_text("reaped", encoding="utf-8")

        host.run_fixture = observe_cleanup
        sys.exit(__main__.main())
        """#

    @MainActor
    @Test func testLostCommittedResponseSurvivesReconnectWithoutASecondWrite() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let model = try harness.mockHost(mode: "commit")
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        await expectUncertainWrite(model)
        #expect(model.pending)
        #expect(!model.retryAllowed)
        model.reconnect()
        try await expectOnline(model)
        #expect(model.pending)
        #expect(!model.retryAllowed)
        #expect(model.newTaskDelivery == nil)
        await model.checkPending()
        #expect(!model.pending)
        let delivery = try #require(model.newTaskDelivery)
        #expect(delivery.runID == "started-run")
        #expect(delivery.conversationID == "started-conversation")
        #expect(delivery.projectID == model.snapshot.obj("project").rowID)
        #expect(delivery.matchesDraft(projectID: delivery.projectID, engineID: "fixture-question", prompt: "Synthetic request"))
        #expect(!delivery.matchesDraft(projectID: delivery.projectID, engineID: "fixture-question", prompt: " Synthetic request"))
        #expect(!delivery.matchesDraft(projectID: delivery.projectID, engineID: "fixture-approval", prompt: "Synthetic request"))
        #expect(!delivery.matchesDraft(projectID: "other", engineID: "fixture-question", prompt: "Synthetic request"))
        let attempts = try harness.commandAttempts()
        #expect(attempts.count == 1)
        #expect(attempts.first?.contains(delivery.operationID) == true)
    }

    @MainActor
    @Test func testUnknownDeliveryAllowsOnlyExplicitByteIdenticalRetry() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let model = try harness.mockHost(mode: "unknown")
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        await expectUncertainWrite(model)
        await model.retryPending()
        #expect(try harness.commandAttempts().count == 1)
        await model.checkPending()
        #expect(model.retryAllowed)
        #expect(try harness.commandAttempts().count == 1)
        #expect(model.newTaskDelivery == nil)
        await model.retryPending()
        #expect(!model.pending)
        let delivery = try #require(model.newTaskDelivery)
        #expect(delivery.runID == "started-run")
        let attempts = try harness.commandAttempts()
        #expect(attempts.count == 2)
        #expect(attempts.first == attempts.last)
        #expect(attempts.first?.contains(delivery.operationID) == true)
    }

    @Test func newTaskRecoveryIgnoresFollowUpsAndOtherCommands() {
        let fields: JSONObject = ["op_id": "op", "engine": "codex", "text": "Check output"]
        let result: JSONObject = ["conversation_id": "conversation", "run_id": "run"]
        var request = fields
        request["action"] = "handoff_commit"
        #expect(NewTaskDelivery(projectID: "project", request: request, result: result) == nil)
        request["action"] = "start"
        request["conversation_id"] = "existing"
        #expect(NewTaskDelivery(projectID: "project", request: request, result: result) == nil)
    }

    @MainActor
    @Test func testRedirectKeepsPendingAndNeverReachesLocation() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let model = try harness.mockHost(mode: "redirect")
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        await expectUncertainWrite(model)
        #expect(model.pending)
        #expect(!FileManager.default.fileExists(atPath: harness.directory.appendingPathComponent("redirect").path))
    }

    @MainActor
    @Test func testWorkspaceSwitchFencesAnInFlightCommand() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let model = try harness.mockHost(mode: "delayed")
        defer { model.disconnect() }
        model.startDemo()
        try await expectOnline(model)
        let originalProject = model.snapshot.obj("project").text("id")
        let sending = Task { try await model.command("start", ["text": "Synthetic request"]) }
        try await eventually { ((try? harness.commandAttempts().count) ?? 0) == 1 }
        model.openProject(harness.directory)
        try await expectOnline(model)
        #expect(model.snapshot.obj("project").text("id") != originalProject)
        #expect(!model.pending)
        #expect(!model.busy)
        do {
            _ = try await sending.value
            Issue.record("Expected the previous workspace’s command result to be fenced.")
        } catch is CancellationError {
            #expect(!model.pending)
        }
        model.startDemo()
        try await expectOnline(model)
        #expect(model.snapshot.obj("project").text("id") == originalProject)
        #expect(model.pending)
        #expect(!model.retryAllowed)
    }

    @MainActor
    @Test func testHomebrewAppFindsCompanionWhenInstalledUnderAnotherPrefix() throws {
        let fixture = try Harness()
        defer { fixture.remove() }
        let files = FileManager.default
        let keg = fixture.directory.appendingPathComponent("Cellar/interleave/1.0.0")
        let host = keg.appendingPathComponent("bin/interleave")
        let app = keg.appendingPathComponent("Interleave.app")
        let contents = app.appendingPathComponent("Contents")
        try files.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: contents, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: host, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)

        let plist: [String: Any] = [
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.0", "InterleaveHomebrew": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let opt = fixture.directory.appendingPathComponent("opt")
        try files.createSymbolicLink(at: opt, withDestinationURL: keg)
        let bundle = try #require(Bundle(url: opt.appendingPathComponent("Interleave.app")))
        let model = HostModel(preferences: try #require(UserDefaults(suiteName: fixture.directory.path)),
                              environment: ["PATH": "/usr/bin:/bin"],
                              bundle: bundle)
        #expect(model.resolvedHostExecutable?.path == host.resolvingSymlinksInPath().path)

        model.hostExecutable = URL(fileURLWithPath: "/usr/bin/true")
        #expect(model.resolvedHostExecutable?.path == "/usr/bin/true")
        model.hostExecutable = nil
        let moved = fixture.directory.appendingPathComponent("Downloads/Interleave.app")
        try files.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: app, to: moved)
        try files.copyItem(at: host.deletingLastPathComponent(),
                           to: moved.deletingLastPathComponent().appendingPathComponent("bin"))
        let movedBundle = try #require(Bundle(url: moved))
        let movedModel = HostModel(preferences: try #require(UserDefaults(suiteName: moved.path)),
                                   environment: [:], bundle: movedBundle)
        #expect(movedModel.resolvedHostExecutable == nil)

        try files.removeItem(at: host)
        try files.createSymbolicLink(atPath: host.path, withDestinationPath: "/usr/bin/true")
        #expect(model.resolvedHostExecutable == nil)
    }

    @MainActor
    @Test func testApplicationsBundleUsesOnlyItsPackagedHost() throws {
        let fixture = try Harness()
        defer { fixture.remove() }
        let files = FileManager.default
        let app = fixture.directory.appendingPathComponent("Applications/Interleave.app")
        let contents = app.appendingPathComponent("Contents")
        let host = contents.appendingPathComponent("Resources/host/bin/interleave")
        try files.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.1", "InterleaveBundledHost": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try "#!/bin/sh\nexit 0\n".write(to: host, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)
        let bundle = try #require(Bundle(url: app))
        let preferences = try #require(UserDefaults(suiteName: fixture.defaultsKey))
        let model = HostModel(preferences: preferences, environment: ["PATH": "/usr/bin:/bin"], bundle: bundle)
        #expect(model.resolvedHostExecutable?.path == host.resolvingSymlinksInPath().path)

        let untrusted = app.deletingLastPathComponent().appendingPathComponent("bin/interleave")
        try files.createDirectory(at: untrusted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: host, to: untrusted)
        #expect(model.resolvedHostExecutable == nil)
        try files.createSymbolicLink(at: host, withDestinationURL: untrusted)
        #expect(model.resolvedHostExecutable == nil)

        let custom = HostModel(preferences: preferences,
                               environment: ["INTERLEAVE_HOST_EXECUTABLE": "/usr/bin/true"],
                               bundle: bundle)
        #expect(custom.resolvedHostExecutable?.path == "/usr/bin/true")
    }

    @MainActor
    @Test func testMissingExecutableCanBeReplaced() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let model = try harness.mockHost(mode: "unknown")
        defer { model.disconnect() }
        let valid = model.resolvedHostExecutable
        model.hostExecutable = harness.directory.appendingPathComponent("missing")
        model.startDemo()
        #expect(model.phase == "offline")
        #expect(model.errorMessage != nil)
        model.hostExecutable = valid
        model.reconnect()
        try await expectOnline(model)
    }

    @MainActor
    private func expectOnline(_ model: HostModel) async throws {
        try await eventually { model.phase == "online" || model.phase == "offline" }
        if model.phase == "offline" {
            Issue.record("\(model.errorMessage ?? "App failed to connect.")")
            throw HostError.invalidResponse
        }
    }

    @MainActor
    private func expectUncertainWrite(_ model: HostModel) async {
        do {
            _ = try await model.command("start", ["engine": "fixture-question", "text": "Synthetic request"])
            Issue.record("Expected an uncertain response.")
        } catch HostError.uncertain {
            #expect(model.pending)
        } catch {
            Issue.record(error)
        }
    }

    @MainActor
    private func eventually(_ predicate: () -> Bool) async throws {
        for _ in 0..<160 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out while waiting for a workbench state.")
        throw HostError.invalidResponse
    }
}

struct Harness {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaultsKey = "InterleaveMacTests.\(UUID().uuidString)"

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @MainActor
    func model(command: String, extra: [String: String] = [:]) throws -> HostModel {
        let executable = directory.appendingPathComponent("interleave-test-host")
        try ("#!/bin/sh\n" + command + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var environment = ProcessInfo.processInfo.environment
        environment["INTERLEAVE_HOST_EXECUTABLE"] = executable.path
        environment["XDG_STATE_HOME"] = directory.path
        environment.merge(extra) { _, value in value }
        let preferences = try #require(UserDefaults(suiteName: defaultsKey))
        return HostModel(preferences: preferences, environment: environment)
    }

    @MainActor
    func mockHost(mode: String) throws -> HostModel {
        let server = directory.appendingPathComponent("fault_host.py")
        try Self.faultHost.write(to: server, atomically: true, encoding: .utf8)
        return try model(
            command: #"exec /usr/bin/env python3 "$INTERLEAVE_TEST_SERVER" "$@""#,
            extra: ["INTERLEAVE_TEST_SERVER": server.path, "INTERLEAVE_TEST_MODE": mode]
        )
    }

    func commandAttempts() throws -> [Substring] {
        try String(contentsOf: directory.appendingPathComponent("attempts"), encoding: .utf8).split(separator: "\n")
    }

    func remove() {
        UserDefaults(suiteName: defaultsKey)?.removePersistentDomain(forName: defaultsKey)
        try? FileManager.default.removeItem(at: directory)
    }

    private static let faultHost = #"""
        import http.server, json, os, pathlib, socket, socketserver, sys, time

        directory = pathlib.Path(os.environ["XDG_STATE_HOME"])
        mode = os.environ["INTERLEAVE_TEST_MODE"]
        attempts = directory / "attempts"
        project = ("0" if "--demo" in sys.argv else "1") * 32
        state = {"cursor": 1, "project": {"id": project, "name": "Fault test"}}
        start_result = {"id": "1", "conversation_id": "started-conversation", "run_id": "started-run"}

        class Host(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def respond(self, object):
                data = json.dumps(object).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/location":
                    (directory / "redirect").touch()
                self.respond(state)

            def do_POST(self):
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                command = json.loads(raw)
                if self.path == "/location":
                    (directory / "redirect").touch()
                if command["action"] == "operation_status":
                    receipt = {"status": "unknown"}
                    if mode == "commit" and attempts.exists():
                        receipt = {"status": "committed", "result": start_result}
                    self.respond({"result": receipt, "state": state})
                    return
                earlier = attempts.exists()
                with attempts.open("ab") as output:
                    output.write(raw + b"\n")
                if earlier:
                    self.respond({"result": start_result, "state": state})
                elif mode == "redirect":
                    self.send_response(307)
                    self.send_header("Location", "/location")
                    self.end_headers()
                elif mode == "delayed":
                    time.sleep(1.5)
                    self.respond({"result": {"id": "1"}, "state": state})
                elif mode == "commit":
                    self.send_response(500)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"error":"Response generation failed"}')
                else:
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.connection.close()

        class FaultServer(http.server.HTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                self.server_name, self.server_port = self.server_address

        with FaultServer(("127.0.0.1", 0), Host) as server:
            port = server.server_port
            print(f"http://127.0.0.1:{port}/#" + "a" * 43, flush=True)
            server.serve_forever()
        """#
}
