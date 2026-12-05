import SwiftUI

func preferredTaskRoute(_ routes: [JSONObject], isDemo: Bool, lastUsed: String = "") -> String {
    let available = routes.filter {
        $0.flag("available") && $0.rowID.hasPrefix("fixture-") == isDemo
    }
    return available.first { $0.rowID == lastUsed }?.rowID ?? available.first?.rowID ?? ""
}

struct StartRunForm: View {
    @EnvironmentObject private var host: HostModel
    @Binding var prompt: String
    @Binding var engineID: String
    let cancel: () -> Void
    let openSettings: () -> Void
    let openHerdr: (() -> Void)?
    @State private var errorMessage = ""
    @State private var submitting = false
    @FocusState private var promptFocused: Bool

    private var routes: [JSONObject] {
        host.snapshot.rows("engines").filter { $0.rowID.hasPrefix("fixture-") == host.isDemoWorkspace }
    }
    private var suggestedEngine: String {
        preferredTaskRoute(routes, isDemo: host.isDemoWorkspace, lastUsed: host.snapshot.rows("runs").last?.text("engine") ?? "")
    }
    private var selected: JSONObject? { routes.first { $0.rowID == engineID } }
    private var project: JSONObject { host.snapshot.obj("project") }
    private var canSend: Bool {
        host.detailReady && !submitting && project.flag("available") && selected?.flag("available") == true
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenHeading("New task", subtitle: "")
            LabeledContent("Working folder", value: project.text("name"))
                .font(.callout)
            TextField("What do you want to work on?", text: $prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(4...8)
                .focused($promptFocused)
                .accessibilityIdentifier("new-run-task")
            Picker("Engine", selection: $engineID) {
                if engineID.isEmpty { Text("Choose an engine").tag("") }
                ForEach(routes, id: \.rowID) { route in
                    Text(route.text("name") + (route.flag("available") ? "" : " · Setup required"))
                        .tag(route.rowID)
                }
            }
            if let selected, selected.flag("available") {
                let destination = [selected.text("account"), selected.text("model")].filter { !$0.isEmpty }
                if selected.rowID.hasPrefix("herdr-") {
                    Text(selected.text("detail")).font(.callout).foregroundStyle(.secondary)
                } else if !destination.isEmpty {
                    LabeledContent("Account and model", value: destination.joined(separator: " · "))
                        .font(.callout)
                }
            } else {
                Text(selected?.text("detail") ?? "Set up a coding tool to start this task.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Check Tool Setup", action: openSettings)
            }
            if !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
            let displayedEngine = selected
            let displayedProject = project.rowID
            HStack {
                Button("Back to Board", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Start Task") {
                    guard canSend, let displayedEngine, project.rowID == displayedProject else { return }
                    submit(displayedEngine)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSend)
            }
            if let openHerdr {
                Button("Open Herdr Sessions…", systemImage: "terminal", action: openHerdr)
                    .buttonStyle(.borderless)
            }
        }
        .onAppear {
            if engineID.isEmpty { engineID = suggestedEngine }
            promptFocused = true
        }
        .onChange(of: suggestedEngine) {
            if engineID.isEmpty { engineID = suggestedEngine }
        }
    }

    private func submit(_ engine: JSONObject) {
        submitting = true
        errorMessage = ""
        let body: JSONObject = ["engine": engine.rowID, "expected_account": engine.text("account"),
                                "expected_model": engine.text("model"), "text": prompt]
        Task {
            defer { submitting = false }
            do {
                _ = try await host.command("start", body)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
