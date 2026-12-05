import SwiftUI

struct HarnessSetupView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose an engine in New Task. Check its account and model before sending.")
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("Setup instructions") {
                VStack(alignment: .leading, spacing: 9) {
                    setup("Codex", detail: "Install `codex` and run `codex login`. For structured questions, set `OPENAI_API_KEY` or point `INTERLEAVE_CODEX_HOME` to an authenticated Codex profile folder.")
                    setup("Claude Code", detail: "Install `claude`. Set `ANTHROPIC_API_KEY`, or configure `INTERLEAVE_ANTHROPIC_KEY_HELPER` or `INTERLEAVE_CLAUDE_SETTINGS` with an absolute path.")
                    setup("Herdr", detail: "Install Herdr Core and sign in to Codex or Claude Code. In New Task, choose the engine with “in Herdr” in its name.")
                    setup("Grok", detail: "Set `XAI_API_KEY`. To use a different model, set `INTERLEAVE_GROK_MODEL`.")
                    setup("Google Antigravity", detail: "Install `google-antigravity==0.1.24` in a Python environment. Set `GEMINI_API_KEY` and point `INTERLEAVE_ANTIGRAVITY_PYTHON` to that environment’s Python executable.")
                    Divider()
                    Text("If you set keys or paths in Terminal, quit Interleave and run this command in the same shell.")
                    Text(verbatim: "/Applications/Interleave.app/Contents/MacOS/InterleaveMac")
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            }
        }
    }

    private func setup(_ name: String, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).fontWeight(.semibold)
            Text(detail).foregroundStyle(.secondary)
        }
    }
}
