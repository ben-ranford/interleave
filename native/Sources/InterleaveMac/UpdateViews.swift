import AppKit
import SwiftUI

@MainActor
func updatePresentationWindow() -> NSWindow? {
    var window = NSApp.mainWindow ?? NSApp.keyWindow
    while let parent = window?.sheetParent { window = parent }
    return window
}

struct UpdateCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var updates: UpdateModel
    @Binding var checkingFromMenu: Bool

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                let window = updatePresentationWindow()
                if window == nil { openWindow(id: "workbench") }
                checkingFromMenu = true
                Task { await checkForUpdates(in: window) }
            }
            .disabled(checkingFromMenu || updates.isChecking || updates.installing)
        }
    }

    @MainActor
    private func checkForUpdates(in originalWindow: NSWindow?) async {
        defer { checkingFromMenu = false }
        guard let result = await updates.check(manual: true) else { return }
        let detail: String
        switch result {
        case .upToDate:
            detail = "Interleave \(updates.currentVersion) is the latest version."
        case .failed(let message):
            detail = message
        default:
            return
        }
        guard let window = originalWindow ?? updatePresentationWindow() else { return }
        // SwiftUI and AppKit manage their sheets separately. Wait until the editor closes.
        while window.isVisible && (window.attachedSheet != nil || NSApp.modalWindow != nil) {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        guard window.isVisible, !Task.isCancelled else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = result.title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        _ = await alert.beginSheetModal(for: window)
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
                    Text(updates.status.title)
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if case let .failed(message) = updates.status {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if updates.isChecking {
                        Text("You can keep working.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let date = updates.lastChecked {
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
                Button(checkActionTitle) { Task { await updates.check(manual: true) } }
                    .disabled(updates.isChecking || updates.installing)
                    .accessibilityIdentifier("check-for-updates")
            }
            if let result = updates.installationResult {
                VStack(alignment: .leading, spacing: 6) {
                    Label(result.succeeded ? "Update installed" : "Couldn’t install the update",
                          systemImage: result.succeeded ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.body.weight(.medium))
                    Text(result.message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    AdaptiveControls {
                        if !result.succeeded {
                            if let version = StableUpdateVersion(result.version),
                               let url = URL(string: UpdateRelease.repository + "/releases/tag/v\(version)") {
                                Link("Release Notes…", destination: url)
                            }
                            Button("Try Again") {
                                updates.dismissInstallationResult()
                                Task { await updates.check(manual: true) }
                            }
                            .disabled(updates.isChecking)
                        }
                        Button("Dismiss") { updates.dismissInstallationResult() }
                    }
                }
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Interleave checks when it opens and once a day while it’s running.")
                .foregroundStyle(.secondary)
        }
    }

    private var checkActionTitle: String {
        if case .failed = updates.status { return "Try Again" }
        return "Check Now"
    }
}

struct UpdateOfferView: View {
    @EnvironmentObject private var updates: UpdateModel
    @EnvironmentObject private var host: HostModel
    @EnvironmentObject private var drafts: WorkbenchDrafts
    @Environment(\.openURL) private var openURL
    @State private var otherInterleaveIsRunning = false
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
                if updates.installing {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView("Downloading Interleave \(release.version.description)…")
                            .controlSize(.small)
                        Text("Keep Interleave open until the download finishes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView("Checking installation…").controlSize(.small)
                }
            }
            if let error = (updates.route == .homebrew ? installBlocker(otherInstance: otherInterleaveIsRunning) : nil) ?? updates.installError {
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
                        Task {
                            await updates.install(blocker: { installBlocker(otherInstance: anotherInterleaveIsRunning()) }) {
                                NSApplication.shared.terminate(nil)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(updates.route != .homebrew || updates.installing ||
                              installBlocker(otherInstance: otherInterleaveIsRunning) != nil)
                }
            }
        }
        .padding(24)
        .frame(width: 424)
        .tint(.accentColor)
        .interactiveDismissDisabled(updates.installing)
        .onAppear { otherInterleaveIsRunning = anotherInterleaveIsRunning() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            otherInterleaveIsRunning = anotherInterleaveIsRunning()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            otherInterleaveIsRunning = anotherInterleaveIsRunning()
        }
    }

    private func anotherInterleaveIsRunning() -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        }
    }

    private func installBlocker(otherInstance: Bool) -> String? {
        if otherInstance { return "Quit the other copy of Interleave before updating." }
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
