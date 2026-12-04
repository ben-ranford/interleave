import SwiftUI

struct BoardView: View {
    @EnvironmentObject private var host: HostModel
    let openConversation: (String, String?) -> Void
    let chooseProject: () -> Void
    let newRun: () -> Void
    @State private var engine = ""
    @State private var status: BoardLane?

    private var runs: [JSONObject] { host.snapshot.rows("runs") }
    private var engines: [String] {
        let ids = Set(host.snapshot.rows("engines").map(\.rowID)).union(runs.map { $0.text("engine") })
        return ids.filter { !$0.isEmpty }.sorted {
            engineName($0, in: host.snapshot).localizedStandardCompare(engineName($1, in: host.snapshot)) == .orderedAscending
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let observed = host.snapshot.obj("observed_terminal")
            let showAside = geometry.size.width >= 755
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    boardContent(includeObserved: !showAside, observed: observed)
                }
                if showAside && !observed.isEmpty {
                    Divider()
                    ScrollView {
                        HerdrCard(observed: observed, online: observationAvailable)
                            .padding(18)
                    }
                    .frame(width: 270)
                    .background(Color(nsColor: .underPageBackgroundColor).opacity(0.4))
                }
            }
        }
    }

    private func boardContent(includeObserved: Bool, observed: JSONObject) -> some View {
        let groups = status.map { [$0] } ?? BoardLane.allCases
        let grouped = groups.map { ($0, boardActivities(in: $0, snapshot: host.snapshot, engine: engine)) }
        return VStack(alignment: .leading, spacing: 17) {
            ScreenHeading("Board", subtitle: "")
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HerdrSessionsView()
                    if host.isDemoWorkspace {
                        Button("Open Project…", action: chooseProject)
                    }
                }
                .padding(6)
            } label: {
                Label("Herdr sessions", systemImage: "terminal")
            }
            filters
            if grouped.allSatisfy({ $0.1.isEmpty }) {
                ContentUnavailableView {
                    Label("No matching runs or follow-ups", systemImage: "rectangle.split.2x2")
                } description: {
                    Text("Start a run or change the Board filters.")
                } actions: {
                    Button("New Run…", action: newRun)
                        .disabled(host.phase != "online" || host.pending || host.busy
                                  || !host.snapshot.obj("project").flag("available"))
                }
                .padding(.vertical, 22)
            } else {
                ForEach(grouped, id: \.0) { lane, entries in
                    if !entries.isEmpty {
                        group(lane, entries: entries)
                    }
                }
            }
            if includeObserved && !observed.isEmpty {
                HerdrCard(observed: observed, online: observationAvailable)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var filters: some View {
        AdaptiveControls {
            Picker("Engine", selection: $engine) {
                Text("All engines").tag("")
                ForEach(engines, id: \.self) { id in
                    Text(engineName(id, in: host.snapshot)).tag(id)
                }
            }
            Picker("Status", selection: $status) {
                Text("All statuses").tag(Optional<BoardLane>.none)
                ForEach(BoardLane.allCases, id: \.self) { group in
                    Text(group.rawValue).tag(Optional(group))
                }
            }
        }
    }

    private var observationAvailable: Bool {
        host.phase == "online" && host.snapshot.obj("project").flag("available")
    }

    private func group(_ lane: BoardLane, entries: [BoardActivity]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(lane.rawValue)
            ForEach(entries) { entry in
                Button {
                    openConversation(entry.conversationID, entry.runID)
                } label: {
                    ShellRow(title: entry.title, subtitle: entry.subtitle,
                             icon: entry.isFollowUp ? "text.badge.plus" : "text.bubble",
                             badge: nativeStatus(entry.status), tint: nativeStatusColor(entry.status))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

enum BoardLane: String, CaseIterable {
    case running = "Running"
    case waiting = "Needs input"
    case queued = "Queued"
    case recover = "Review or recover"
    case finished = "Finished"

    var runStatuses: Set<String> {
        switch self {
        case .running: ["starting", "running"]
        case .waiting: ["awaiting_input"]
        case .queued: []
        case .recover: ["interrupted", "failed", "cancelled"]
        case .finished: ["succeeded", "reconciled", "imported"]
        }
    }

    var followUpStatus: String? {
        switch self {
        case .queued: "queued"
        case .recover: "uncertain"
        default: nil
        }
    }
}

struct BoardActivity: Identifiable {
    let id: String
    let conversationID: String
    let runID: String?
    let title: String
    let subtitle: String
    let status: String
    let isFollowUp: Bool
}

func boardActivities(in lane: BoardLane, snapshot: JSONObject, engine: String = "") -> [BoardActivity] {
    let runs = snapshot.rows("runs")
    let conversations = snapshot.rows("conversations")
    let runStatuses = lane.runStatuses
    var entries: [BoardActivity] = runs.reversed().compactMap { run in
        let status = run.text("status")
        let route = run.text("engine")
        guard runStatuses.contains(status), engine.isEmpty || route == engine else { return nil }
        let conversation = conversations.first { $0.rowID == run.text("conversation_id") } ?? [:]
        let subtitle = [engineName(route, in: snapshot), displayHostTime(run["created"])]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return BoardActivity(id: "run-" + run.rowID, conversationID: run.text("conversation_id"),
                             runID: run.rowID, title: conversation.text("title"), subtitle: subtitle,
                             status: status, isFollowUp: false)
    }

    if let followUpStatus = lane.followUpStatus {
        let followUps: [BoardActivity] = snapshot.rows("queue").compactMap { followUp in
            guard followUp.text("status") == followUpStatus else { return nil }
            let conversationID = followUp.text("conversation_id")
            let conversation = conversations.first { $0.rowID == conversationID } ?? [:]
            let linkedRun = runs.first {
                $0.rowID == followUp.text("run_id") && $0.text("conversation_id") == conversationID
            }
            let route = linkedRun?.text("engine") ?? conversation.text("engine")
            guard engine.isEmpty || route == engine else { return nil }
            let subtitle = [conversation.text("title"), engineName(route, in: snapshot)]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            return BoardActivity(id: "queue-" + followUp.rowID, conversationID: conversationID,
                                 runID: linkedRun?.rowID, title: followUp.text("text"), subtitle: subtitle,
                                 status: followUpStatus, isFollowUp: true)
        }
        entries.append(contentsOf: followUps)
    }
    return entries
}

struct HerdrCard: View {
    let observed: JSONObject
    let online: Bool

    private var phase: String { online ? observed.text("state") : "unavailable" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionLabel("Observed sessions")
            Label("Herdr terminal \(observed.text("terminal"))", systemImage: "terminal")
                .font(.headline)
            Text("Read-only · This Mac")
                .font(.callout)
                .foregroundStyle(.secondary)
            StatusPill(phase == "live" ? "Terminal live" : nativeStatus(phase), tint: nativeStatusColor(phase))
            if phase == "live" {
                let report = nativeStatus(observed.text("reported_status"))
                let reason = observed.text("reported_block_reason")
                Text("Program reports \(report.lowercased())" + (reason.isEmpty ? "" : " · \(reason)"))
                    .foregroundStyle(.secondary)
            } else if phase == "unavailable" {
                Text(online && !observed.text("detail").isEmpty
                     ? observed.text("detail")
                     : "Interleave could not verify this terminal’s status.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
