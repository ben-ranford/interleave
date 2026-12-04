import SwiftUI

let activeDetailRuns = ["starting", "running", "awaiting_input"]
let reviewableDetailRuns = ["interrupted", "failed", "cancelled"]

@MainActor
extension HostModel {
    var detailReady: Bool { phase == "online" && !busy && !pending }
}

extension Dictionary where Key == String, Value == Any {
    var detailEngineRoute: JSONObject {
        ["expected_account": text("account"), "expected_model": text("model")]
    }

    var detailEngineLabel: String {
        [text("name"), text("account"), text("model")].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct DetailError: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.callout)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

struct DetailCardStyle: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    var background: Color?
    var outline: Color?
    var padding: CGFloat

    func body(content: Content) -> some View {
        content.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if let background {
                    RoundedRectangle(cornerRadius: 9).fill(background)
                } else {
                    RoundedRectangle(cornerRadius: 9).fill(.background)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(outline ?? (scheme == .light
                        ? Color(red: 0.86, green: 0.88, blue: 0.93) : .secondary.opacity(0.28)))
            }
    }
}

extension View {
    func detailCard(background: Color? = nil, outline: Color? = nil, padding: CGFloat = 14) -> some View {
        modifier(DetailCardStyle(background: background, outline: outline, padding: padding))
    }
}

struct DetailSheetHeader: View {
    let title: String
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if !description.isEmpty {
                Text(description).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DetailReviewText: View {
    var text: String
    var monospaced = false

    var body: some View {
        ScrollView {
            Text(text)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 6))
        .defaultScrollAnchor(.top)
    }
}
