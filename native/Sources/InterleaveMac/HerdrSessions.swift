import AppKit
import SwiftUI

enum HerdrAttachment {
    static func command(socket: String, terminal: String) -> String? {
        guard socket.hasPrefix("/"), !socket.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              terminal.range(of: #"^t[1-9][0-9bcdfghjkmnpqrstvwxyz]{0,6}$"#, options: .regularExpression) != nil,
              !terminal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let quoted = socket.replacingOccurrences(of: "'", with: "'\\''")
        return "HC_SOCKET='\(quoted)' hc attach \(terminal)"
    }

    @MainActor static func open(_ command: String) async throws {
        guard let terminalApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw HostError.unavailable("Terminal could not be found. Copy the attach command and run it in your terminal.")
        }
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("Interleave-\(UUID().uuidString).command")
        let body = """
        #!/bin/sh
        /bin/rm -f -- "$0"
        export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        \(command)
        """
        guard FileManager.default.createFile(atPath: script.path, contents: Data(body.utf8),
                                             attributes: [.posixPermissions: 0o700]) else {
            throw HostError.unavailable("Could not open the attachment. Copy the command and run it in your terminal.")
        }
        do {
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminalApp,
                                                  configuration: NSWorkspace.OpenConfiguration())
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw error
        }
    }
}

struct HerdrSessionsView: View {
    @EnvironmentObject private var host: HostModel
    @State private var socket = ""
    @State private var showSocket = false
    @State private var notice = ""
    @State private var stopTarget: StopTarget?

    private struct StopTarget: Identifiable {
        let id: String
        let created: String
        let connection: String
    }

    private var manager: JSONObject { host.snapshot.obj("herdr_sessions") }
    private var connection: String { manager.text("connection_id") }
    private var connected: Bool { manager.text("state") == "connected" }
    private var available: Bool { host.phase == "online" && host.snapshot.obj("project").flag("available") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if host.isDemoWorkspace || !available {
                Text("Open a project to connect its Herdr terminals.")
            } else if connected {
                let sessions = manager.rows("sessions")
                Text(sessions.isEmpty ? "No terminals in this project. Open a new terminal here to start a harness."
                     : "Open a terminal to work with its harness. Press Control–Backslash in Terminal to detach.")
                    .foregroundStyle(.secondary)
                ForEach(sessions, id: \.herdrID) { session in
                    sessionRow(session)
                }
                AdaptiveControls {
                    Button("New Terminal") { perform("herdr_start", ["connection_id": connection]) }
                    Button("Disconnect Herdr") { perform("herdr_disconnect", ["connection_id": connection]) }
                }
            } else {
                Text("Connect to find terminals running in this project. If Herdr Core is stopped, run hc server start in Terminal.")
                    .fixedSize(horizontal: false, vertical: true)
                Link("Get Herdr Core", destination: URL(string: "https://herdr.dev/core/")!)
                DisclosureGroup("Custom socket", isExpanded: $showSocket) {
                    TextField("Socket path", text: $socket, prompt: Text("/absolute/path/to/default.sock"))
                        .textFieldStyle(.roundedBorder)
                }
                if !manager.text("detail").isEmpty {
                    Text(manager.text("detail")).foregroundStyle(.secondary)
                }
                AdaptiveControls {
                    Button("Connect Herdr") { perform("herdr_connect", ["socket": showSocket ? socket : ""]) }
                    if !connection.isEmpty {
                        Button("Disconnect Herdr") { perform("herdr_disconnect", ["connection_id": connection]) }
                    }
                }
            }
            if !notice.isEmpty {
                Text(notice).font(.callout).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(host.busy || host.pending)
        .onChange(of: host.snapshot.obj("project").rowID) { _, _ in
            socket = ""
            notice = ""
            stopTarget = nil
        }
        .alert(item: $stopTarget) { target in
            Alert(title: Text("Stop terminal \(target.id)?"),
                  message: Text("Herdr will end the program running in this terminal. To leave it running, detach in Terminal."),
                  primaryButton: .destructive(Text("Stop Terminal")) {
                      perform("herdr_stop", ["connection_id": target.connection, "terminal": target.id,
                                             "created_ms": target.created])
                  }, secondaryButton: .cancel())
        }
    }

    private func sessionRow(_ session: JSONObject) -> some View {
        let id = session.text("terminal")
        let name = session.text("name")
        let state = session.text("state")
        let status = session.text("reported_status")
        return VStack(alignment: .leading, spacing: 5) {
            Divider()
            Text(name.isEmpty ? id : "\(name) (\(id))").font(.headline)
            Text([state, status, session.text("reported_block_reason")]
                .filter { !$0.isEmpty && $0 != "unknown" }
                .map(nativeStatus).joined(separator: " · ")).foregroundStyle(.secondary)
            if state == "live" {
                AdaptiveControls {
                    Button("Open in Terminal") { attach(session, connectionID: connection, copy: false) }
                    Button("Copy Attach Command") { attach(session, connectionID: connection, copy: true) }
                    Button("Stop Terminal…") {
                        stopTarget = StopTarget(id: id, created: session.text("created_ms"), connection: connection)
                    }
                }
            }
        }
    }

    private func attach(_ session: JSONObject, connectionID: String, copy: Bool) {
        let id = session.text("terminal")
        Task {
            do {
                let result = try await host.command("herdr_attachment", [
                    "connection_id": connectionID, "terminal": id, "created_ms": session.text("created_ms"),
                ])
                guard result.text("terminal") == id,
                      let command = HerdrAttachment.command(socket: result.text("socket"), terminal: id) else {
                    throw HostError.invalidResponse
                }
                if copy {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    notice = "Paste the command in your terminal to attach to \(id)."
                } else {
                    try await HerdrAttachment.open(command)
                    notice = ""
                }
            } catch { notice = error.localizedDescription }
        }
    }

    private func perform(_ action: String, _ fields: JSONObject) {
        notice = ""
        Task {
            do {
                let result = try await host.command(action, fields)
                if result.text("status") == "uncertain" { notice = result.text("detail") }
                else if action == "herdr_start" { notice = "Open the new terminal and start your harness, for example codex or claude." }
            } catch { notice = error.localizedDescription }
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    var herdrID: String { text("terminal") }
}
