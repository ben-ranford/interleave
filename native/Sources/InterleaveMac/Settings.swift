import AppKit
import SwiftUI

struct MacSettings: View {
    @EnvironmentObject private var host: HostModel
    let chooseProject: () -> Void
    let openDemo: () -> Void
    @State private var hostCandidate: HostCandidate?

    private struct HostCandidate: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var projectOpen: Bool { !host.snapshot.obj("project").rowID.isEmpty }
    private var connected: Bool { host.phase == "online" }
    private var observed: JSONObject { host.snapshot.obj("observed_terminal") }
    private var engines: [JSONObject] { host.snapshot.rows("engines") }

    var body: some View {
        Form {
            ScreenHeading("Settings", subtitle: "")
                .listRowBackground(Color.clear)

            Section("Local host") {
                LabeledContent {
                    HostIndicator(phase: host.phase)
                } label: {
                    Text("Status")
                }
                if let url = host.resolvedHostExecutable {
                    LabeledContent("Executable") {
                        Text(url.path)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                } else {
                    Text("Install Interleave with Homebrew or choose the installed executable.")
                        .foregroundStyle(.secondary)
                }
                AdaptiveControls {
                    Button("Choose Executable…", action: chooseHost)
                    if host.hostExecutable != nil {
                        Button("Find Host Automatically") { host.hostExecutable = nil }
                    }
                    if host.phase == "offline" || connected {
                        Button(connected ? "Refresh" : "Reconnect") {
                            if connected {
                                Task { await host.refresh() }
                            } else {
                                host.reconnect()
                            }
                        }
                    }
                }
                .disabled(host.busy || host.phase == "connecting")
                if connected {
                    Text("Host changes apply the next time you open a workspace.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Managed engines") {
                if engines.isEmpty {
                    Text("Open a workspace to see which engines are available.")
                        .foregroundStyle(.secondary)
                }
                ForEach(engines, id: \.rowID) { engine in
                    engineRow(engine)
                }
            }

            Section("Herdr observation") {
                Text("View the status of a terminal in this project. Use Herdr to enter commands.")
                    .foregroundStyle(.secondary)
                TextField("Socket path", text: $host.herdrSocketPath, prompt: Text("/absolute/path/to/herdr.sock"))
                TextField("Terminal ID", text: $host.herdrTerminalID, prompt: Text("t7"))
                Text("Enter both values to observe a terminal. Clear both to stop. Changes apply when you open a project.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !observed.isEmpty {
                    HerdrCard(observed: observed, online: connected && host.snapshot.obj("project").flag("available"))
                }
            }

            Section("Workspace") {
                AdaptiveControls {
                    Button("Open Project…", action: chooseProject)
                    Button("Open Offline Demo", action: openDemo)
                    if projectOpen || connected {
                        Button("Disconnect") { host.disconnect() }
                    }
                }
                .disabled(host.busy || host.phase == "connecting")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $hostCandidate) { candidate in
            confirmExecutable(candidate.url)
        }
    }

    private func engineRow(_ engine: JSONObject) -> some View {
        let ready = connected && engine.flag("available")
        let route = [engine.text("account"), engine.text("model")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let capabilities = [
            engine.flag("questions") ? "Questions" : nil,
            engine.flag("approvals") ? "Approvals" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(engine.text("name"))
                    .font(.body.weight(.semibold))
                if !route.isEmpty {
                    Text(route)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !engine.text("detail").isEmpty {
                    Text(engine.text("detail"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !capabilities.isEmpty {
                    Text(capabilities)
                        .font(.caption.weight(.semibold))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            StatusPill(ready ? "Ready" : connected ? "Setup required" : "Host offline",
                       tint: ready ? .green : .orange)
        }
    }

    private func chooseHost() {
        let panel = NSOpenPanel()
        panel.title = "Choose Interleave Executable"
        panel.prompt = "Review Executable"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            if response == .OK, let url = panel.url {
                hostCandidate = HostCandidate(url: url.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
    }

    private func confirmExecutable(_ url: URL) -> some View {
        let canExecute = FileManager.default.isExecutableFile(atPath: url.path)
        return VStack(alignment: .leading, spacing: 15) {
            ScreenHeading("Use this executable?", subtitle: "Interleave will run this local program when you open a workspace.")
            Text(url.path)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            if !canExecute {
                Text("Choose an executable file.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { hostCandidate = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Use Executable") {
                    host.hostExecutable = url
                    hostCandidate = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canExecute || host.busy)
            }
        }
        .padding(24)
        .frame(width: 450)
    }
}
