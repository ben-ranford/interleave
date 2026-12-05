import SwiftUI

struct HerdrTaskView: View {
    let session: JSONObject
    @EnvironmentObject private var host: HostModel
    @State private var message = ""
    @State private var output: String?
    @State private var failure = ""
    @State private var sending = false

    private var fields: JSONObject { ["run_id": session.text("run_id")] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Agent session", systemImage: "terminal").font(.headline)
            if !session.text("detail").isEmpty {
                Text(session.text("detail")).foregroundStyle(.secondary)
            }
            AdaptiveControls {
                if session.flag("can_read") {
                    Button(output == nil ? "Show Output" : "Refresh Output") { readOutput() }
                }
                if session.flag("can_attach") {
                    Button("Open in Terminal") { openTerminal() }
                }
            }
            if let output {
                DetailReviewText(text: output.isEmpty ? "No terminal output yet." : output, monospaced: true)
                    .frame(height: 175)
            }
            if session.flag("can_reply") || !message.isEmpty {
                TextField("Message to agent", text: $message, axis: .vertical)
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("herdr-agent-message")
                Button("Send to Agent") { send() }
                    .buttonStyle(.borderedProminent)
                    .help("Paste this message and press Return in the agent’s terminal.")
                    .disabled(!session.flag("can_reply") || sending || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !failure.isEmpty { DetailError(message: failure) }
        }
        .detailCard()
        .disabled(!host.detailReady)
    }

    private func readOutput() {
        failure = ""
        Task {
            do {
                let result = try await host.command("herdr_agent_output", fields)
                guard let text = result["text"] as? String else { throw HostError.invalidResponse }
                output = text
            } catch { failure = error.localizedDescription }
        }
    }

    private func openTerminal() {
        failure = ""
        let terminal = session.text("terminal")
        Task {
            do {
                let result = try await host.command("herdr_agent_attachment", fields)
                guard result.text("terminal") == terminal,
                      let command = HerdrAttachment.command(socket: result.text("socket"), terminal: terminal) else {
                    throw HostError.invalidResponse
                }
                try await HerdrAttachment.open(command)
            } catch { failure = error.localizedDescription }
        }
    }

    private func send() {
        let submitted = message
        sending = true
        failure = ""
        Task {
            defer { sending = false }
            do {
                let result = try await host.command("herdr_agent_reply", ["run_id": session.text("run_id"), "text": submitted])
                if result.text("status") == "uncertain" {
                    failure = result.text("detail")
                } else if message == submitted {
                    message = ""
                }
            } catch { failure = error.localizedDescription }
        }
    }
}
