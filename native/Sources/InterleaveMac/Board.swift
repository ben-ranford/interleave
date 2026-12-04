import SwiftUI

struct BoardLaneAnchor: Equatable {
    let cardID: String
    var atBottom = false
}

private struct BoardCardBounds: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct BoardPresentation {
    var engine = ""
    var status: BoardLane?
    var leadingLane: BoardLane?
    var laneAnchors: [BoardLane: BoardLaneAnchor] = [:]
    var selectedID: String?
    var returnFromLane: BoardLane?

    mutating func restoreSelection(in lanes: [(BoardLane, [BoardActivity])]) -> String? {
        guard let previousLane = returnFromLane else { return nil }
        returnFromLane = nil
        guard let selectedID,
              let lane = lanes.first(where: { $0.1.contains { $0.id == selectedID } })?.0 else { return nil }
        if lane != previousLane {
            leadingLane = lane
            laneAnchors[lane] = BoardLaneAnchor(cardID: selectedID)
        }
        return selectedID
    }
}

struct BoardView: View {
    @EnvironmentObject private var host: HostModel
    @Binding var presentation: BoardPresentation
    let openConversation: (String, String?) -> Void
    let chooseProject: () -> Void
    let newRun: () -> Void
    @State private var showingHerdr = false
    @State private var followUp: BoardActivity?
    @FocusState private var focusedCardID: String?
    @State private var restoringCardID: String?
    @State private var visibleCards: [BoardLane: Set<String>] = [:]

    private let minimumLaneWidth: CGFloat = 164
    private let laneSpacing: CGFloat = 10

    private var engines: [String] {
        let known = host.snapshot.rows("engines").map(\.rowID)
        let used = host.snapshot.rows("runs").map { $0.text("engine") }
        let planned = host.snapshot.rows("conversations").map { $0.text("engine") }
        return Set(known + used + planned).filter { !$0.isEmpty }.sorted {
            engineName($0, in: host.snapshot).localizedStandardCompare(engineName($1, in: host.snapshot)) == .orderedAscending
        }
    }

    private var hasFilters: Bool { !presentation.engine.isEmpty || presentation.status != nil }

    var body: some View {
        GeometryReader { geometry in
            let lanes = presentation.status.map { [$0] } ?? BoardLane.allCases
            let groups = lanes.map { ($0, boardActivities(in: $0, snapshot: host.snapshot, engine: presentation.engine)) }
            let availableWidth = geometry.size.width - 40
            let gaps = laneSpacing * CGFloat(lanes.count - 1)
            let laneWidth = max(minimumLaneWidth, (availableWidth - gaps) / CGFloat(lanes.count))
            let selectedLane = groups.first { $0.1.contains { $0.id == presentation.selectedID } }
            let selected = selectedLane?.1.first { $0.id == presentation.selectedID }
            VStack(alignment: .leading, spacing: 12) {
                ScreenHeading("Board", subtitle: "")
                filters(showLaneMenu: minimumLaneWidth * CGFloat(lanes.count) + gaps > availableWidth)
                if hasFilters && groups.allSatisfy({ $0.1.isEmpty }) {
                    Button("Clear Filters") {
                        presentation.engine = ""
                        presentation.status = nil
                    }
                }
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: laneSpacing) {
                        ForEach(groups, id: \.0) { lane, entries in
                            laneColumn(lane, entries: entries)
                                .frame(width: laneWidth)
                                .id(lane)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollPosition(id: $presentation.leadingLane, anchor: .leading)
                .accessibilityLabel("Board lanes")
                if let selected, let lane = selectedLane?.0 {
                    selectionDetails(selected, in: lane)
                }
                HStack {
                    Label("Herdr sessions", systemImage: "terminal")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Button("Show Sessions") { showingHerdr = true }
                }
                .detailCard(padding: 8)
            }
            .padding(20)
            .onAppear {
                restoringCardID = presentation.restoreSelection(in: groups)
            }
        }
        .sheet(isPresented: $showingHerdr) {
            herdrSessionSheet
        }
        .sheet(item: $followUp) { entry in
            QueueView(conversationID: entry.conversationID, selectedID: entry.followUpID)
        }
    }

    private func filters(showLaneMenu: Bool) -> some View {
        AdaptiveControls {
            Picker("Engine", selection: $presentation.engine) {
                Text("All engines").tag("")
                ForEach(engines, id: \.self) { id in
                    Text(engineName(id, in: host.snapshot)).tag(id)
                }
            }
            Picker("Status", selection: $presentation.status) {
                Text("All statuses").tag(Optional<BoardLane>.none)
                ForEach(BoardLane.allCases, id: \.self) { lane in
                    Text(lane.rawValue).tag(Optional(lane))
                }
            }
            if showLaneMenu {
                Menu("Jump to Lane") {
                    ForEach(BoardLane.allCases, id: \.self) { lane in
                        Button(lane.rawValue) { presentation.leadingLane = lane }
                    }
                }
            }
            Button("New Run…", action: newRun)
                .disabled(!host.detailReady || !host.snapshot.obj("project").flag("available")
                          || !host.snapshot.rows("engines").contains { $0.flag("available") })
        }
    }

    private func laneColumn(_ lane: BoardLane, entries: [BoardActivity]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Circle().fill(lane.tint).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(lane.rawValue)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 2)
                Text(entries.count, format: .number)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .background(Color.secondary.opacity(0.1), in: Capsule())
            }
            .padding(.horizontal, 2)
            Divider()
            laneCards(lane, entries: entries)
        }
        .detailCard(background: Color(nsColor: .underPageBackgroundColor), padding: 7)
    }

    private func laneCards(_ lane: BoardLane, entries: [BoardActivity]) -> some View {
        GeometryReader { viewport in
            ScrollViewReader { scroll in
                let saved = presentation.laneAnchors[lane]
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        if entries.isEmpty {
                            Text(lane == .queued ? "No queued follow-ups" : "No runs")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .detailCard(padding: 8)
                        }
                        ForEach(entries) { entry in
                            laneCard(entry)
                                .id(entry.id)
                                .background {
                                    GeometryReader { row in
                                        Color.clear.preference(key: BoardCardBounds.self,
                                            value: [entry.id: row.frame(in: .named(lane))])
                                    }
                                }
                        }
                    }
                    .padding(2)
                }
                .coordinateSpace(name: lane)
                .accessibilityLabel(lane.rawValue + " cards")
                .onAppear {
                    if let saved {
                        scroll.scrollTo(saved.cardID, anchor: saved.atBottom ? .bottom : .top)
                    }
                }
                .onPreferenceChange(BoardCardBounds.self) { bounds in
                    let visible = entries.map(\.id).filter {
                        guard let frame = bounds[$0] else { return false }
                        return frame.maxY > 0 && frame.minY < viewport.size.height
                    }
                    let cards = Set(visible)
                    if visibleCards[lane] != cards { visibleCards[lane] = cards }
                    guard let first = visible.first else { return }
                    var anchor = BoardLaneAnchor(cardID: first)
                    if first != entries.first?.id, let last = entries.last?.id,
                       let frame = bounds[last], frame.maxY <= viewport.size.height {
                        anchor = BoardLaneAnchor(cardID: last, atBottom: true)
                    }
                    if presentation.laneAnchors[lane] != anchor {
                        presentation.laneAnchors[lane] = anchor
                    }
                }
                .onChange(of: restoringCardID, initial: true) { _, cardID in
                    guard let cardID, entries.contains(where: { $0.id == cardID }) else { return }
                    if let saved {
                        scroll.scrollTo(saved.cardID, anchor: saved.atBottom ? .bottom : .top)
                    }
                    scroll.scrollTo(cardID)
                }
            }
        }
    }

    private func laneCard(_ entry: BoardActivity) -> some View {
        let isSelected = presentation.selectedID == entry.id
        return Button {
            presentation.selectedID = entry.id
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.callout.weight(.semibold)).lineLimit(3)
                Text(entry.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Text(nativeStatus(entry.status)).font(.caption.weight(.medium))
            }
            .detailCard(
                background: isSelected ? workbenchAccent.opacity(0.12) : nil,
                outline: isSelected ? workbenchAccent : nil,
                padding: 8
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focusedCardID, equals: entry.id)
        .onKeyPress(.space) {
            presentation.selectedID = entry.id
            return .handled
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("board-" + entry.id)
        .task(id: restoringCardID == entry.id) {
            guard restoringCardID == entry.id else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedCardID = entry.id
            restoringCardID = nil
        }
    }

    private func selectionDetails(_ entry: BoardActivity, in lane: BoardLane) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                SectionLabel(entry.followUpID == nil ? "Selected run" : "Selected follow-up")
                Text(entry.title).font(.headline).lineLimit(1)
                Text([entry.subtitle, nativeStatus(entry.status)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(entry.followUpID == nil ? "Open in Workbench" : "Open Queue") {
                if entry.followUpID != nil {
                    followUp = entry
                } else {
                    if visibleCards[lane]?.contains(entry.id) != true {
                        presentation.laneAnchors[lane] = BoardLaneAnchor(cardID: entry.id)
                    }
                    presentation.returnFromLane = lane
                    openConversation(entry.conversationID, entry.runID)
                }
            }
            .buttonStyle(.borderedProminent)
            .fixedSize(horizontal: true, vertical: false)
        }
        .detailCard(padding: 10)
    }

    private var herdrSessionSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            DetailSheetHeader(title: "Herdr sessions", description: "")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HerdrSessionsView()
                    if host.isDemoWorkspace {
                        Button("Open Project…") {
                            showingHerdr = false
                            chooseProject()
                        }
                    }
                    let observed = host.snapshot.obj("observed_terminal")
                    if !observed.isEmpty {
                        Divider()
                        HerdrCard(observed: observed, online: host.phase == "online"
                                  && host.snapshot.obj("project").flag("available"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done") { showingHerdr = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 535, height: 400)
    }
}

enum BoardLane: String, CaseIterable {
    case running = "Running"
    case waiting = "Needs input"
    case queued = "Queued"
    case recover = "Review or recover"
    case finished = "Finished"

    var tint: Color {
        switch self {
        case .running: .green
        case .waiting, .recover: .orange
        case .queued: workbenchAccent
        case .finished: .secondary
        }
    }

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
    let followUpID: String?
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
                             status: status, followUpID: nil)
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
                                 status: followUpStatus, followUpID: followUp.rowID)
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
