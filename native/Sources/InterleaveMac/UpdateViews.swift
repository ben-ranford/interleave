import SwiftUI

struct UpdateCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var updates: UpdateModel
    let openSettings: () -> Void

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                openSettings()
                openWindow(id: "workbench")
                NSApplication.shared.activate()
                Task { await updates.check(manual: true) }
            }
            .disabled(updates.isChecking || updates.installing)
        }
    }
}

struct UpdateSettingsSection: View {
    @EnvironmentObject private var updates: UpdateModel

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $updates.automaticallyChecks)
                .toggleStyle(.switch)
                .tint(.accentColor)
                .accessibilityIdentifier("automatic-update-checks")
            LabeledContent("Installed version", value: updates.currentVersion)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(statusText)
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if let date = updates.lastChecked {
                        Text("Last checked \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if updates.isChecking {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Checking for updates")
                } else if case .available = updates.status {
                    Button("View Update…") { updates.offerAvailableUpdate() }
                }
                Button("Check Now") { Task { await updates.check(manual: true) } }
                    .disabled(updates.isChecking || updates.installing)
                    .accessibilityIdentifier("check-for-updates")
            }
            if let result = updates.installationResult {
                AdaptiveControls {
                    Label(result.message, systemImage: result.succeeded ? "checkmark.circle" : "exclamationmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Dismiss") { updates.dismissInstallationResult() }
                }
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Interleave checks when it opens and once a day while it’s running.")
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch updates.status {
        case .ready: "Check for updates"
        case .checking: "Checking for updates…"
        case .upToDate: "You’re up to date"
        case .available(let release): "Interleave \(release.version.description) is available"
        case .failed(let message): message
        }
    }
}

struct UpdateOfferView: View {
    @EnvironmentObject private var updates: UpdateModel
    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var drafts: WorkbenchDrafts
    @Environment(\.openURL) private var openURL
    let release: UpdateRelease
    let hasUnsentTask: () -> Bool
    let projectDialogOpen: () -> Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Interleave \(release.version.description) is available")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(explanation)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if updates.route == .checking || updates.installing {
                ProgressView(updates.installing ? "Preparing update…" : "Checking installation…")
                    .controlSize(.small)
            }
            if let error = (updates.route == .homebrew ? installBlocker() : nil) ?? updates.installError {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if updates.route != .download {
                    Link("Release Notes…", destination: release.notesURL)
                }
                Spacer(minLength: 8)
                Button("Later") { updates.later() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(updates.installing)
                if updates.route == .download {
                    Button("Open Release Page") { openURL(release.notesURL) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Update and Relaunch") {
                        Task { await updates.install(blocker: installBlocker) { NSApplication.shared.terminate(nil) } }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(updates.route != .homebrew || updates.installing || installBlocker() != nil)
                }
            }
        }
        .padding(24)
        .frame(width: 424)
        .tint(.accentColor)
        .interactiveDismissDisabled(updates.installing)
    }

    private func installBlocker() -> String? {
        if host.pending { return "Check the last action before updating." }
        if host.snapshot.rows("runs").contains(where: { activeDetailRuns.contains($0.text("status")) }) {
            return "Finish the running tasks, then close the project in Settings."
        }
        if hasUnsentTask() || drafts.hasUnsavedChanges {
            return "Save or clear your drafts before updating."
        }
        if host.hasOpenWorkspace {
            return "Close the project in Settings before updating. Your saved work stays in the project."
        }
        if !host.canInstallUpdate || projectDialogOpen() {
            return "Finish closing the project before updating."
        }
        return nil
    }

    private var explanation: String {
        switch updates.route {
        case .checking: "You’re using \(updates.currentVersion)."
        case .homebrew: "You’re using \(updates.currentVersion). Interleave will reopen after installing the update."
        case .download: "You’re using \(updates.currentVersion). Download the Mac update from the release page, quit Interleave, then replace the app in Applications."
        }
    }
}
