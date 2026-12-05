import AppKit
import SwiftUI

let workbenchAccent = Color(
    nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.70, green: 0.67, blue: 1.00, alpha: 1)
            : NSColor(srgbRed: 0.28, green: 0.27, blue: 0.72, alpha: 1)
    }
)

extension Dictionary where Key == String, Value == Any {
    var rowID: String { text("id") }
}

struct AdaptiveControls<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8, content: content)
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8, content: content)
        }
    }
}

struct StatusPill: View {
    let title: String
    let tint: Color

    init(_ title: String, tint: Color) {
        self.title = title
        self.tint = tint
    }

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint == .secondary ? Color.secondary : Color.primary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct ScreenHeading: View {
    let title: String
    let subtitle: String

    init(_ title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 28, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SectionLabel: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.85)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ShellRow: View {
    let title: String
    let subtitle: String
    let icon: String
    let badge: String
    let tint: Color
    var selected = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(selected ? workbenchAccent : Color.secondary)
                .frame(width: 20)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !badge.isEmpty {
                StatusPill(badge, tint: tint)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(selected ? workbenchAccent.opacity(0.065) : Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? workbenchAccent.opacity(0.45) : Color(nsColor: .separatorColor))
        }
        .contentShape(Rectangle())
    }
}

struct HostIndicator: View {
    let phase: String

    private var presentation: (title: String, symbol: String, color: Color) {
        switch phase {
        case "online": ("Local host online", "checkmark.circle.fill", .green)
        case "connecting": ("Connecting to local host", "arrow.triangle.2.circlepath", .secondary)
        case "offline": ("Local host offline", "exclamationmark.triangle.fill", .orange)
        default: ("No workspace open", "circle.dashed", .secondary)
        }
    }

    var title: String { presentation.title }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: presentation.symbol)
                .foregroundStyle(presentation.color)
        }
    }
}

func nativeStatus(_ raw: String) -> String {
    switch raw {
    case "pending", "awaiting_input": "Needs input"
    case "uncertain": "Needs review"
    case "claimed": "With adapter"
    case "decision_sent": "Decision sent"
    case "done": "Turn done"
    case "reconciled": "Reviewed"
    case "": "Unknown"
    default: raw.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

func nativeStatusColor(_ raw: String) -> Color {
    switch raw {
    case "running", "live", "working", "succeeded", "approved", "answered", "accepted", "finished", "sent":
        .green
    case "awaiting_input", "pending", "starting", "blocked", "interrupted", "uncertain", "unavailable", "expired":
        .orange
    case "failed", "rejected", "error":
        .red
    case "queued", "dispatching", "submitted":
        workbenchAccent
    default:
        .secondary
    }
}

func engineName(_ engineID: String, in snapshot: JSONObject) -> String {
    snapshot.rows("engines")
        .first(where: { $0.rowID == engineID })?.text("name") ?? (engineID.isEmpty ? "Unknown engine" : engineID)
}

func requestState(_ request: JSONObject, now: Date = .now) -> String {
    let status = request.text("status")
    if status == "pending", let expiry = hostDate(request["expires"]), expiry <= now {
        return "expired"
    }
    return status
}

func pendingInboxRequests(_ snapshot: JSONObject) -> [JSONObject] {
    snapshot.rows("requests").reversed().filter { requestState($0) == "pending" }
}

func hostDate(_ value: Any?) -> Date? {
    if let seconds = value as? NSNumber {
        return Date(timeIntervalSince1970: seconds.doubleValue)
    }
    return nil
}

func displayHostTime(_ value: Any?) -> String {
    hostDate(value)?.formatted(date: .abbreviated, time: .shortened) ?? ""
}
