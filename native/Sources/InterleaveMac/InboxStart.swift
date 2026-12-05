import SwiftUI

struct StartRunSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onStart: (String, String?) -> Void
    @State private var prompt = ""

    var body: some View {
        StartRunForm(prompt: $prompt, cancel: { dismiss() }) { conversationID, runID in
            dismiss()
            onStart(conversationID, runID)
        }
        .padding(24)
        .frame(width: 500)
    }
}

func preferredTaskRoute(_ routes: [JSONObject], isDemo: Bool) -> String {
    routes.first {
        $0.flag("available") && $0.rowID.hasPrefix("fixture-") == isDemo
    }?.rowID ?? ""
}

struct StartRunForm: View {
    @EnvironmentObject private var host: HostModel
    @Binding var prompt: String
    var firstTask = false
    let cancel: () -> Void
    var openSettings: (() -> Void)? = nil
    var openHerdr: (() -> Void)? = nil
    let onStart: (String, String?) -> Void
    @State private var engineID = ""
    @State private var review: RunReview?
    @State private var errorMessage = ""
    @State private var submitting = false
    @FocusState private var promptFocused: Bool

    private struct RunReview {
        let engineID: String
        let engineName: String
        let account: String
        let model: String
        let projectID: String
        let projectName: String
        let prompt: String

        var destination: String {
            [account, model].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private var routes: [JSONObject] {
        host.snapshot.rows("engines").filter {
            !firstTask || $0.rowID.hasPrefix("fixture-") == host.isDemoWorkspace
        }
    }
    private var preferredEngine: String { preferredTaskRoute(routes, isDemo: host.isDemoWorkspace) }
    private var selected: JSONObject? { routes.first { $0.rowID == engineID } }
    private var project: JSONObject { host.snapshot.obj("project") }
    private var text: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool {
        host.phase == "online" && !host.busy && !host.pending && !submitting && project.flag("available")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let review {
                reviewForm(review)
            } else {
                inputForm
            }
            if !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            engineID = preferredEngine
            promptFocused = true
        }
        .onChange(of: preferredEngine) { previous, current in
            if engineID.isEmpty || engineID == previous {
                engineID = current
            }
        }
    }

    private var inputForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenHeading(firstTask ? "Start your first task" : "New run", subtitle: "")
            if firstTask {
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.text("name"))
                        .font(.headline)
                    if let folder = host.projectFolder {
                        Text(folder.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path)
                    }
                }
            }
            Picker(firstTask ? "Tool" : "Engine", selection: $engineID) {
                if engineID.isEmpty { Text("Choose a tool").tag("") }
                ForEach(routes, id: \.rowID) { route in
                    Text(route.text("name") + (route.flag("available") ? "" : " · Setup required"))
                        .tag(route.rowID)
                }
            }
            if let selected, !firstTask || !selected.flag("available") {
                Text(selected.text("detail"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if firstTask && preferredEngine.isEmpty {
                Text("Set up a coding tool before you send this task.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if firstTask, selected?.flag("available") != true, let openSettings {
                Button("Check Tool Setup", action: openSettings)
            }
            TextField(firstTask ? "What do you want to work on?" : "Task", text: $prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(4...8)
                .focused($promptFocused)
                .accessibilityIdentifier("new-run-task")
            HStack {
                Button(firstTask ? "Go to Inbox" : "Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Review Destination") {
                    guard let selected else { return }
                    errorMessage = ""
                    review = RunReview(engineID: selected.rowID, engineName: selected.text("name"),
                                       account: selected.text("account"), model: selected.text("model"),
                                       projectID: project.rowID, projectName: project.text("name"), prompt: text)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selected?.flag("available") != true || text.isEmpty || !canSend)
            }
            if let openHerdr {
                Button("Open Herdr Sessions…", systemImage: "terminal", action: openHerdr)
                    .buttonStyle(.borderless)
            }
        }
    }

    private func reviewForm(_ review: RunReview) -> some View {
        let unchanged = routes.contains {
            $0.rowID == review.engineID && $0.flag("available")
                && $0.text("account") == review.account && $0.text("model") == review.model
        } && project.rowID == review.projectID
        return VStack(alignment: .leading, spacing: 14) {
            ScreenHeading("Review destination", subtitle: "")
            LabeledContent("Project", value: review.projectName)
            LabeledContent("Host", value: "This Mac")
            LabeledContent("Engine", value: review.engineName)
            if !review.destination.isEmpty {
                LabeledContent("Account and model", value: review.destination)
            }
            SectionLabel("Task")
            ScrollView {
                Text(review.prompt)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 130)
            if !unchanged {
                Label("The destination changed or is unavailable. Go back to review it.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Back") {
                    self.review = nil
                    errorMessage = ""
                    promptFocused = true
                }
                Spacer()
                if !firstTask {
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                }
                Button("Start Run") { submit(review) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend || !unchanged)
            }
        }
    }

    private func submit(_ review: RunReview) {
        guard canSend, project.rowID == review.projectID else { return }
        submitting = true
        errorMessage = ""
        Task {
            defer { submitting = false }
            do {
                let result = try await host.command("start", [
                    "engine": review.engineID, "expected_account": review.account,
                    "expected_model": review.model, "text": review.prompt,
                ])
                onStart(result.text("conversation_id"), result.text("run_id"))
            } catch {
                if host.pending && !firstTask {
                    cancel()
                } else {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
