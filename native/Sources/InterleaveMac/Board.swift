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
    @State private var handoff: BoardActivity?
    @FocusState private var focusedCardID: String?
    @State private var restoringCardID: String?
    @State private var visibleCards: [BoardLane: Set<String>] = [:]

    private let minimumLaneWidth: CGFloat = 164
    private let laneSpacing: CGFloat = 10

    private var engines: [String] {
        let known = host.snapshot.rows("engines")
            .filter { $0.rowID.hasPrefix("fixture-") == host.isDemoWorkspace }
            .map(\.rowID)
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
                HStack {
                    ScreenHeading("Board", subtitle: "")
                    Spacer()
                    updateStatus
                }
                let hasCards = groups.contains { !$0.1.isEmpty }
                controls(showFilters: hasCards || hasFilters,
                         showLaneMenu: minimumLaneWidth * CGFloat(lanes.count) + gaps > availableWidth)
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
        .sheet(item: $handoff, onDismiss: {
            if restoringCardID == nil { restoringCardID = presentation.selectedID }
        }) { entry in
            HandoffView(conversationID: entry.conversationID,
                        taskFallback: originalTask(in: host.snapshot, conversationID: entry.conversationID),
                        onStart: showHandoffRun)
        }
    }

    private var updateStatus: some View {
        TimelineView(.periodic(from: .now, by: 2)) { context in
            let status = BoardUpdateStatus(phase: host.phase, updated: host.snapshotUpdatedAt, now: context.date)
            StatusPill(status.rawValue, tint: status == .live ? .green : .secondary)
                .help(host.snapshotUpdatedAt.map { "Last checked " + $0.formatted(date: .abbreviated, time: .standard) }
                      ?? "Waiting for the host")
        }
    }

    private func controls(showFilters: Bool, showLaneMenu: Bool) -> some View {
        HStack(spacing: 8) {
            Button("New Task…", action: newRun)
                .buttonStyle(.borderedProminent)
                .disabled(!host.detailReady || !host.snapshot.obj("project").flag("available"))

            if showFilters {
                Menu {
                    Menu("Engine") {
                        Picker("Engine", selection: $presentation.engine) {
                            Text("All engines").tag("")
                            ForEach(engines, id: \.self) { id in
                                Text(engineName(id, in: host.snapshot)).tag(id)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                    Menu("Status") {
                        Picker("Status", selection: $presentation.status) {
                            Text("All statuses").tag(Optional<BoardLane>.none)
                            ForEach(BoardLane.allCases, id: \.self) { lane in
                                Text(lane.rawValue).tag(Optional(lane))
                            }
                        }
                        .pickerStyle(.inline)
                    }
                    if hasFilters {
                        Divider()
                        Button("Clear Filters") {
                            presentation.engine = ""
                            presentation.status = nil
                        }
                    }
                } label: {
                    Label("Filters", systemImage: hasFilters
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .accessibilityValue(hasFilters ? "Filters applied" : "")
                if showLaneMenu {
                    Menu("Jump to Lane") {
                        ForEach(BoardLane.allCases, id: \.self) { lane in
                            Button(lane.rawValue) { presentation.leadingLane = lane }
                        }
                    }
                }
            }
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
                if !entry.conversationTitle.isEmpty {
                    Text(entry.conversationTitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                engineDetails(entry)
                HStack(spacing: 5) {
                    Circle().fill(nativeStatusColor(entry.status))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(boardStatus(entry, in: host.snapshot)).font(.caption.weight(.medium))
                }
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
        .contextMenu { changeEngineButton(entry) }
        .task(id: restoringCardID == entry.id) {
            guard restoringCardID == entry.id else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedCardID = entry.id
            restoringCardID = nil
        }
    }

    private func engineDetails(_ entry: BoardActivity) -> some View {
        let name = engineName(entry.engineID, in: host.snapshot)
        return VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .accessibilityLabel((entry.followUpID == nil ? "Run engine: " : "Engine: ") + name)
            if !entry.conversationEngineID.isEmpty && entry.engineID != entry.conversationEngineID {
                Text("Next run: " + engineName(entry.conversationEngineID, in: host.snapshot))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func selectionDetails(_ entry: BoardActivity, in lane: BoardLane) -> some View {
        let blocker = engineChangeBlocker(entry)
        return VStack(alignment: .leading, spacing: 5) {
            Text(entry.title).font(.headline).lineLimit(1)
            if !entry.conversationTitle.isEmpty {
                Text(entry.conversationTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            engineDetails(entry)
            Text([boardStatus(entry, in: host.snapshot), entry.updated].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let blocker {
                Text(blocker)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AdaptiveControls {
                Button(entry.followUpID == nil ? "Open Conversation" : "Open Queue") {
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
                changeEngineButton(entry)
            }
        }
        .detailCard(padding: 10)
    }

    private func engineChangeBlocker(_ entry: BoardActivity) -> String? {
        boardEngineChangeBlocker(entry, snapshot: host.snapshot, phase: host.phase, isDemo: host.isDemoWorkspace)
    }

    private func changeEngineButton(_ entry: BoardActivity) -> some View {
        Button("Change Engine…", systemImage: "arrow.left.arrow.right") {
            presentation.selectedID = entry.id
            handoff = entry
        }
        .disabled(engineChangeBlocker(entry) != nil || !host.detailReady)
    }

    private func showHandoffRun(_ runID: String) {
        guard let run = host.snapshot.rows("runs").first(where: { $0.rowID == runID }),
              let lane = BoardLane.allCases.first(where: { $0.runStatuses.contains(run.text("status")) })
        else { return }
        if let filter = presentation.status, filter != lane { presentation.status = nil }
        if presentation.engine != run.text("engine") { presentation.engine = "" }
        let cardID = "run-" + runID
        presentation.selectedID = cardID
        presentation.leadingLane = lane
        presentation.laneAnchors[lane] = BoardLaneAnchor(cardID: cardID)
        restoringCardID = cardID
    }

    private var herdrSessionSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            DetailSheetHeader(title: "Herdr sessions", description: "")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HerdrSessionsView()
                    if host.isDemoWorkspace {
                        Button("New Project…") {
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
        case .finished: ["succeeded", "ended", "reconciled", "imported"]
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
    let conversationTitle: String
    let engineID: String
    let conversationEngineID: String
    let updated: String
    let status: String
    let followUpID: String?
}

func boardStatus(_ entry: BoardActivity, in snapshot: JSONObject) -> String {
    guard let runID = entry.runID, entry.status == "running", entry.engineID.hasPrefix("herdr-"),
          let session = snapshot.rows("herdr_agent_tasks").first(where: { $0.text("run_id") == runID }) else {
        return nativeStatus(entry.status)
    }
    switch session.text("reported_status") {
    case "idle": return "Agent idle"
    case "working": return "Agent working"
    case "done": return "Agent done"
    case "error": return "Agent error"
    default: return "Session open"
    }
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
        return BoardActivity(id: "run-" + run.rowID, conversationID: run.text("conversation_id"),
                             runID: run.rowID, title: conversation.text("title"), conversationTitle: "", engineID: route,
                             conversationEngineID: conversation.text("engine"),
                             updated: displayHostTime(run["updated"] ?? run["created"]),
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
            return BoardActivity(id: "queue-" + followUp.rowID, conversationID: conversationID,
                                 runID: linkedRun?.rowID, title: followUp.text("text"),
                                 conversationTitle: conversation.text("title"), engineID: route,
                                 conversationEngineID: conversation.text("engine"), updated: "",
                                 status: followUpStatus, followUpID: followUp.rowID)
        }
        entries.append(contentsOf: followUps)
    }
    return entries
}

func boardEngineChangeBlocker(_ entry: BoardActivity, snapshot: JSONObject, phase: String, isDemo: Bool) -> String? {
    guard phase == "online" else { return "Reconnect to change engines." }
    guard snapshot.obj("project").flag("available") else { return "Reopen the project to change engines." }
    let conversation = snapshot.rows("conversations").first { $0.rowID == entry.conversationID } ?? [:]
    guard !conversation.isEmpty else { return "The conversation is unavailable." }
    guard !conversation.flag("imported") else { return "Imported conversations are read-only." }
    let latest = snapshot.rows("runs").last { $0.text("conversation_id") == entry.conversationID }
    if let blocker = handoffRunBlocker(latest?.text("status") ?? "") { return blocker }
    let alternatives = handoffRoutes(in: snapshot, source: conversation.text("engine"), isDemo: isDemo)
    guard !alternatives.isEmpty else { return "Set up another engine to switch." }
    return nil
}

enum BoardUpdateStatus: String {
    case live = "Live"
    case delayed = "Updates delayed"
    case lastKnown = "Last known status"

    init(phase: String, updated: Date?, now: Date) {
        guard phase == "online" else {
            self = .lastKnown
            return
        }
        self = updated.map { now.timeIntervalSince($0) < 5 } == true ? .live : .delayed
    }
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
