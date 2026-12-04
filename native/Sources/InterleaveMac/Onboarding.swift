import SwiftUI

enum GettingStartedStep: Equatable {
    case welcome, connecting, recover, orientation

    static let finishedKey = "HasFinishedGettingStarted"

    static func opensOnLaunch(hasFinished: Bool, arguments: [String]) -> Bool {
        !hasFinished && !arguments.contains("--demo")
    }

    init(phase: String, hasWorkspace: Bool) {
        switch phase {
        case "connecting": self = .connecting
        case "offline": self = .recover
        case "online" where hasWorkspace: self = .orientation
        default: self = .welcome
        }
    }

    var title: String {
        switch self {
        case .welcome, .connecting, .recover: "Welcome to Interleave"
        case .orientation: "Your workspace is open"
        }
    }
}

struct GettingStartedView: View {
    let step: GettingStartedStep
    let isDemo: Bool
    let canStart: Bool
    let hostError: String?
    let openDemo: () -> Void
    let chooseProject: () -> Void
    let reconnect: () -> Void
    let openSettings: () -> Void
    let finish: () -> Void
    let startDemoRun: () -> Void
    @AccessibilityFocusState private var headingFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "rectangle.stack")
                        .font(.title)
                        .foregroundStyle(workbenchAccent)
                        .accessibilityHidden(true)
                    Text(step.title)
                        .font(.largeTitle.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($headingFocused)
                    if step != .orientation || isDemo {
                        Text(step == .orientation
                             ? "Juniper uses sample files and runs offline."
                             : "Follow agent runs and answer requests from one workspace.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if step == .orientation {
                    orientation
                } else {
                    workspaceChoices
                }
            }
            .padding(28)
            .frame(maxWidth: 610, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: step, initial: true) { _, _ in
            headingFocused = true
        }
    }

    private var workspaceChoices: some View {
        VStack(alignment: .leading, spacing: 16) {
            if step == .connecting {
                ProgressView("Starting the local host…")
                    .controlSize(.small)
            }
            if step == .recover {
                Label(hostError ?? "Interleave couldn’t open the workspace.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                AdaptiveControls {
                    Button("Try Again", action: reconnect)
                    Button("Open Settings", action: openSettings)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                option("Try Offline Demo", detail: "Use sample files. No account needed.",
                       symbol: "play.circle", action: openDemo, prominent: true)
                option("Open Project…", detail: "Choose a folder and review what Interleave can access.",
                       symbol: "folder", action: chooseProject)
            }
            .disabled(step == .connecting)
            Button("Skip Setup", action: finish)
                .buttonStyle(.borderless)
        }
    }

    private var orientation: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                feature("Inbox", detail: "Reply to questions and review approvals.", symbol: "tray")
                feature("Board", detail: "See which runs are active or need input.", symbol: "rectangle.split.2x2")
                feature("Workbench", detail: "Read a conversation and inspect its files.", symbol: "rectangle.split.3x1")
            }
            Divider()
            AdaptiveControls {
                if isDemo {
                    Button("Start a Demo Run…", action: startDemoRun)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canStart)
                    Button("Open Inbox", action: finish)
                        .buttonStyle(.bordered)
                } else {
                    Button("Open Inbox", action: finish)
                        .buttonStyle(.borderedProminent)
                    Button("Review Engines", action: openSettings)
                }
            }
        }
    }

    private func option(
        _ title: String, detail: String, symbol: String, action: @escaping () -> Void, prominent: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if prominent {
                Button(title, systemImage: symbol, action: action)
                    .buttonStyle(.borderedProminent)
            } else {
                Button(title, systemImage: symbol, action: action)
                    .buttonStyle(.bordered)
            }
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func feature(_ title: String, detail: String, symbol: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(workbenchAccent)
                .accessibilityHidden(true)
        }
    }
}
