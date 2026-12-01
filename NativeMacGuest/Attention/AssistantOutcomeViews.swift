import AppKit
import Combine
import ConferenceCore
import MeetingEngine
import SwiftUI

enum MeetingHistoryTab: String, CaseIterable, Identifiable {
    case summary = "Summary", transcript = "Transcript", tasks = "Tasks", notes = "Notes"
    var id: Self { self }
}

@MainActor final class MeetingHistoryNavigation: ObservableObject {
    @Published var selectedSessionID: UUID?
    @Published var tab: MeetingHistoryTab = .summary
    @Published var query = ""
    @Published var indexVisible = false
    @Published var taskID: UUID?
    @Published var source: NativeDesktopWorkspace.Section?
    @Published var eventID: String?

    func select(sessionID: UUID?, eventID: String?, tab: MeetingHistoryTab) {
        if selectedSessionID != sessionID { selectedSessionID = sessionID }
        if indexVisible { indexVisible = false }
        if taskID != nil { taskID = nil }
        if source != nil { source = nil }
        if self.eventID != eventID { self.eventID = eventID }
        if self.tab != tab { self.tab = tab }
    }
}

fileprivate struct HistoryDay: Hashable {
    let date: Date?
}

/// Memoizes derived history lists, meaningfulness filtering, search results,
/// outcome prompt windows, and decision-source lookups across clicks.
/// Holds no `@Published` properties so reading/updating during `body` never triggers
/// re-entrant SwiftUI state mutations.
@MainActor
private final class HistoryViewCache: ObservableObject {
    struct CatalogKey: Equatable {
        let cardsRevision: UInt64
        let sessionsRevision: UInt64
        let syncTopologyRevision: UInt64
        let liveSessionIDs: Set<UUID>
    }

    struct CatalogSnapshot {
        let key: CatalogKey
        let libraryCardIDs: Set<UUID>
        let sourceCards: [MeetingLibraryCard]
        let groupedCardsByHistoryID: [UUID: [MeetingLibraryCard]]
        let historyCards: [MeetingLibraryCard]
        let historyCardsByID: [UUID: MeetingLibraryCard]

        func groupedCards(for id: UUID) -> [MeetingLibraryCard] {
            groupedCardsByHistoryID[id] ?? []
        }
    }

    struct BaseKey: Equatable {
        let catalogKey: CatalogKey
        let outcomesRevision: UInt64
        let outcomeStatusKeys: Set<UUID>
        let snapshotSessionIDs: Set<UUID>
        let showEmptyMeetings: Bool
        let calendar: Calendar
    }

    struct BaseSnapshot {
        let key: BaseKey
        let catalog: CatalogSnapshot
        let outcomesByID: [UUID: MeetingOutcome]
        let visibleHistoryCards: [MeetingLibraryCard]
        let visibleHistoryCardIDs: [UUID]
        let allDays: [(key: HistoryDay, value: [MeetingLibraryCard])]

        var libraryCardIDs: Set<UUID> { catalog.libraryCardIDs }
        var historyCards: [MeetingLibraryCard] { catalog.historyCards }
        var historyCardsByID: [UUID: MeetingLibraryCard] { catalog.historyCardsByID }
        func groupedCards(for id: UUID) -> [MeetingLibraryCard] { catalog.groupedCards(for: id) }
    }

    struct SearchKey: Equatable {
        let baseKey: BaseKey
        let query: String
    }

    final class SearchSnapshot {
        let key: SearchKey
        let groups: [(key: HistoryDay, value: [MeetingLibraryCard])]
        var matchedEventIDs: [UUID: String?]

        init(key: SearchKey, groups: [(key: HistoryDay, value: [MeetingLibraryCard])], matchedEventIDs: [UUID: String?]) {
            self.key = key
            self.groups = groups
            self.matchedEventIDs = matchedEventIDs
        }
    }

    struct OutcomeWindowKey: Equatable {
        let sessionID: UUID
        let title: String
        let endedAt: Date
        let sessionsRevision: UInt64
        let cardsRevision: UInt64
        let syncTopologyRevision: UInt64
        let onDevice: Bool
        let contextTokens: Int?
    }

    struct OutcomeWindowSnapshot {
        let key: OutcomeWindowKey
        let window: AttentionWindow
        let fingerprint: String
    }

    struct VisibleEventsKey: Equatable {
        let sessionID: UUID
        let sessionsRevision: UInt64
        let cardsRevision: UInt64
        let syncTopologyRevision: UInt64
    }

    struct VisibleEventsIndex {
        let key: VisibleEventsKey
        let byID: [String: (order: Int, event: MeetingWorkspaceEvent)]
    }

    private var catalogCache: CatalogSnapshot?
    private var baseCache: BaseSnapshot?
    private var searchCache: SearchSnapshot?
    private var outcomeWindowCache: OutcomeWindowSnapshot?
    private var visibleEventsCache: VisibleEventsIndex?

    private func catalogSnapshot(
        key: CatalogKey,
        libraryCards: [MeetingLibraryCard],
        journal: MeetingWorkspaceJournal,
        sync: MacWorkspaceSyncCoordinator?
    ) -> CatalogSnapshot {
        if let catalogCache, catalogCache.key == key {
            return catalogCache
        }
        let libraryCardIDs = Set(libraryCards.map(\.sessionID))
        let journalOnly = journal.sessions.filter { $0.endedAt != nil && !libraryCardIDs.contains($0.id) }.map { entry in
            MeetingLibraryCard(
                sessionID: entry.id,
                title: entry.title,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                state: .ended,
                hasNotes: false,
                noteID: nil,
                noteRevision: 0,
                notePreview: nil,
                outcomeID: nil,
                outcomeState: .notStarted,
                updatedAt: entry.endedAt ?? entry.startedAt,
                startProvenance: .recorded,
                outcomeEndFallback: nil
            )
        }
        let sourceCards = (libraryCards + journalOnly).filter { card in
            !key.liveSessionIDs.contains(card.sessionID) &&
                (sync?.canonicalSessionID(card.sessionID) ?? card.sessionID) == card.sessionID
        }
        var groupedByID: [UUID: [MeetingLibraryCard]] = [:]
        var historyCards: [MeetingLibraryCard] = []
        historyCards.reserveCapacity(sourceCards.count)
        for card in sourceCards {
            let historyID = sync?.historySessionID(card.sessionID) ?? card.sessionID
            if historyID == card.sessionID {
                historyCards.append(card)
            }
            let groupKey = sync != nil ? historyID : card.sessionID
            groupedByID[groupKey, default: []].append(card)
        }
        for (groupKey, group) in groupedByID where group.count > 1 {
            groupedByID[groupKey] = group.sorted {
                ($0.sessionID != groupKey ? 1 : 0, $0.startedAt) < ($1.sessionID != groupKey ? 1 : 0, $1.startedAt)
            }
        }
        let historyCardsByID = Dictionary(historyCards.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        let snapshot = CatalogSnapshot(
            key: key,
            libraryCardIDs: libraryCardIDs,
            sourceCards: sourceCards,
            groupedCardsByHistoryID: groupedByID,
            historyCards: historyCards,
            historyCardsByID: historyCardsByID
        )
        catalogCache = snapshot
        return snapshot
    }

    func baseSnapshot(
        key: BaseKey,
        libraryCards: [MeetingLibraryCard],
        journal: MeetingWorkspaceJournal,
        outcomes: [MeetingOutcome],
        sync: MacWorkspaceSyncCoordinator?
    ) -> BaseSnapshot {
        if let baseCache, baseCache.key == key {
            return baseCache
        }
        let catalog = catalogSnapshot(key: key.catalogKey, libraryCards: libraryCards, journal: journal, sync: sync)
        let outcomesByID = Dictionary(outcomes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let visibleHistoryCards: [MeetingLibraryCard] = if key.showEmptyMeetings {
            catalog.historyCards
        } else {
            catalog.historyCards.filter { card in
                Self.isMeaningfulCard(
                    card,
                    catalog: catalog,
                    outcomesByID: outcomesByID,
                    outcomeStatusKeys: key.outcomeStatusKeys,
                    snapshotSessionIDs: key.snapshotSessionIDs,
                    journal: journal,
                    sync: sync
                )
            }
        }
        let visibleIDs = visibleHistoryCards.map(\.sessionID)
        let allDays = Self.groupedDays(visibleHistoryCards, calendar: key.calendar)
        let snapshot = BaseSnapshot(
            key: key,
            catalog: catalog,
            outcomesByID: outcomesByID,
            visibleHistoryCards: visibleHistoryCards,
            visibleHistoryCardIDs: visibleIDs,
            allDays: allDays
        )
        baseCache = snapshot
        return snapshot
    }

    func searchSnapshot(
        query: String,
        base: BaseSnapshot,
        journal: MeetingWorkspaceJournal,
        sync: MacWorkspaceSyncCoordinator?
    ) -> SearchSnapshot {
        let searchKey = SearchKey(baseKey: base.key, query: query)
        if let searchCache, searchCache.key == searchKey {
            return searchCache
        }
        guard !query.isEmpty else {
            let snapshot = SearchSnapshot(key: searchKey, groups: base.allDays, matchedEventIDs: [:])
            searchCache = snapshot
            return snapshot
        }
        var matchedEventIDs: [UUID: String?] = [:]
        var filteredCards: [MeetingLibraryCard] = []
        for card in base.visibleHistoryCards {
            if card.title.localizedStandardContains(query) ||
                card.notePreview?.localizedStandardContains(query) == true ||
                card.outcomeID.flatMap({ base.outcomesByID[$0] })?.summary.localizedStandardContains(query) == true {
                filteredCards.append(card)
            } else {
                let session = sync?.historyConversation(for: card.sessionID, in: journal) ?? journal.session(id: card.sessionID)
                let eventID = Self.firstMatchingVisibleEventID(in: session, query: query)
                matchedEventIDs[card.sessionID] = eventID
                if eventID != nil {
                    filteredCards.append(card)
                }
            }
        }
        let groups = Self.groupedDays(filteredCards, calendar: base.key.calendar)
        let snapshot = SearchSnapshot(key: searchKey, groups: groups, matchedEventIDs: matchedEventIDs)
        searchCache = snapshot
        return snapshot
    }

    func matchedEventID(
        for sessionID: UUID,
        query: String,
        in snapshot: SearchSnapshot,
        journal: MeetingWorkspaceJournal,
        sync: MacWorkspaceSyncCoordinator?
    ) -> String? {
        guard !query.isEmpty else { return nil }
        if let cached = snapshot.matchedEventIDs[sessionID] {
            return cached
        }
        let session = sync?.historyConversation(for: sessionID, in: journal) ?? journal.session(id: sessionID)
        let eventID = Self.firstMatchingVisibleEventID(in: session, query: query)
        snapshot.matchedEventIDs[sessionID] = eventID
        return eventID
    }

    func outcomeWindow(
        key: OutcomeWindowKey,
        card: MeetingLibraryCard,
        session: MeetingWorkspaceSession
    ) -> OutcomeWindowSnapshot {
        if let outcomeWindowCache, outcomeWindowCache.key == key {
            return outcomeWindowCache
        }
        let window = MeetingOutcomePrompt.historyWindow(
            title: card.title,
            events: session.events,
            endedAt: key.endedAt,
            onDevice: key.onDevice,
            contextTokens: key.contextTokens
        )
        let fingerprint = MeetingOutcomePrompt.fingerprint(window)
        let snapshot = OutcomeWindowSnapshot(key: key, window: window, fingerprint: fingerprint)
        outcomeWindowCache = snapshot
        return snapshot
    }

    func visibleEventsIndex(
        key: VisibleEventsKey,
        journal: MeetingWorkspaceJournal,
        sync: MacWorkspaceSyncCoordinator?
    ) -> VisibleEventsIndex? {
        if let visibleEventsCache, visibleEventsCache.key == key {
            return visibleEventsCache
        }
        guard let session = sync?.historyConversation(for: key.sessionID, in: journal) ?? journal.session(id: key.sessionID) else {
            return nil
        }
        var byID: [String: (order: Int, event: MeetingWorkspaceEvent)] = [:]
        let visible = session.visibleEvents
        byID.reserveCapacity(visible.count)
        for (order, event) in visible.enumerated() {
            byID[event.id] = (order, event)
        }
        let index = VisibleEventsIndex(key: key, byID: byID)
        visibleEventsCache = index
        return index
    }

    private static func groupedDays(
        _ cards: [MeetingLibraryCard],
        calendar: Calendar
    ) -> [(key: HistoryDay, value: [MeetingLibraryCard])] {
        Dictionary(grouping: cards) { card in
            HistoryDay(date: card.effectiveDate.map { calendar.startOfDay(for: $0.date) })
        }
        .mapValues { dayCards in
            dayCards.sorted { left, right in
                let lhs = left.effectiveDate?.date ?? .distantPast
                let rhs = right.effectiveDate?.date ?? .distantPast
                return lhs == rhs ? left.sessionID.uuidString < right.sessionID.uuidString : lhs > rhs
            }
        }
        .sorted { ($0.key.date ?? .distantPast) > ($1.key.date ?? .distantPast) }
    }

    private static func isMeaningfulCard(
        _ card: MeetingLibraryCard,
        catalog: CatalogSnapshot,
        outcomesByID: [UUID: MeetingOutcome],
        outcomeStatusKeys: Set<UUID>,
        snapshotSessionIDs: Set<UUID>,
        journal: MeetingWorkspaceJournal,
        sync: MacWorkspaceSyncCoordinator?
    ) -> Bool {
        catalog.groupedCards(for: card.sessionID).contains { source in
            let outcome = source.outcomeID.flatMap { outcomesByID[$0] }
            if outcome == nil, source.outcomeID != nil,
               source.outcomeState == .ready || source.outcomeState == .draft {
                return true
            }
            let relatedIDs = sync?.relatedSnapshotSessionIDs(for: source.sessionID, includeHistoryGroup: false) ?? [source.sessionID]
            let hasSnapshots = relatedIDs.contains { snapshotSessionIDs.contains($0) }
            let input = MeetingMeaningfulnessInput(
                hasNotes: source.hasNotes,
                notePreview: source.notePreview,
                outcomeSummary: outcome.map { MeetingOutcomePrompt.displayText($0.summary) },
                decisionsCount: outcome?.decisions.count ?? 0,
                tasksCount: outcome?.tasks.count ?? 0,
                openQuestionsCount: outcome?.openQuestions.count ?? 0,
                isGeneratingOutcome: source.outcomeState == .pending || outcomeStatusKeys.contains(source.sessionID),
                hasFailedOutcomeWithInput: source.outcomeState == .failed && source.hasOutcomeInput,
                hasSnapshots: hasSnapshots,
                hasExpertBlocks: source.expertBlocksCount > 0
            )
            return MeetingContentMeaningfulness.isMeaningful(input) {
                let session = sync?.historyConversation(for: source.sessionID, in: journal) ?? journal.session(id: source.sessionID)
                return lazyTranscriptTexts(for: session)
            }
        }
    }

    private static func lazyTranscriptTexts(for session: MeetingWorkspaceSession?) -> AnySequence<String> {
        guard let events = session?.events, !events.isEmpty else {
            return AnySequence(EmptyCollection())
        }
        return AnySequence { () -> AnyIterator<String> in
            var index = 0
            var linkedChat: Set<String>?
            return AnyIterator {
                while index < events.count {
                    let event = events[index]
                    index += 1
                    guard !event.isPrivate, let text = event.text else { continue }
                    if event.kind == .transcript {
                        return text
                    }
                    if event.kind == .chat {
                        if linkedChat == nil {
                            linkedChat = Set(events.compactMap(\.linkedChatID))
                        }
                        if linkedChat?.contains(event.id) == false {
                            return text
                        }
                    }
                }
                return nil
            }
        }
    }

    static func firstMatchingVisibleEventID(in session: MeetingWorkspaceSession?, query: String) -> String? {
        guard !query.isEmpty, let events = session?.events, !events.isEmpty else { return nil }
        var linkedChat: Set<String>?
        for event in events {
            if event.kind == .chat {
                if linkedChat == nil {
                    linkedChat = Set(events.compactMap(\.linkedChatID))
                }
                if linkedChat?.contains(event.id) == true { continue }
            }
            if event.matches(query) {
                return event.id
            }
        }
        return nil
    }
}

private struct HistorySyncNowButton: View {
    @ObservedObject var preferences: RoomSyncCoordinator
    @ObservedObject var workspaceSync: MacWorkspaceSyncCoordinator

    var body: some View {
        Button(L("Sync now")) { workspaceSync.requestManualSync() }
            .disabled(!preferences.enabled || !preferences.syncWorkspace || workspaceSync.isManualSyncing)
    }
}

struct MeetingHistoryView: View {
    @ObservedObject var attention: AttentionCoordinator
    @ObservedObject private var data: AssistantDataStore
    @ObservedObject private var library: MeetingLibraryController
    @ObservedObject private var journal: MeetingWorkspaceJournal
    @ObservedObject private var preferences: AttentionStore
    @ObservedObject private var navigation: MeetingHistoryNavigation
    @StateObject private var cache = HistoryViewCache()
    @State private var selectedNoteSource: UUID?
    @State private var syncTopologyRevision: UInt64 = 0
    @State private var archivedEvents: [SyncedTranscriptEvent] = []
    @State private var loadedArchiveID: UUID?
    @State private var snapshotSessionIDs: Set<UUID> = []
    @State private var selectedMeetingSnapshots: [MeetingSnapshotRecord] = []
    @State private var loadedSnapshotKey = ""
    @State private var currentSnapshotKey = ""
    private let workspace: NativeDesktopWorkspace?
    @AppStorage("native.meetingHistory.readingMode") private var readingMode = false
    @AppStorage("native.meetingHistory.showEmptyMeetings") private var showEmptyMeetings = false
    @AppStorage("native.meetingHistory.showCalendarWidget") private var showCalendarWidget = false
    @State private var showingGuidance = false
    @State private var showingContext = false
    @State private var showingTranscriptSources = false
    @State private var reviewedDraft: AttentionCoordinator.HistoryOutcomeDraft?
    @State private var pendingSend: (outcome: UUID, meeting: UUID)?
    @State private var collapsedDays: Set<HistoryDay> = []
    @State private var calendar = Calendar.current
    @State private var scrubberMonth = Date()
    @State private var selectedScrubberDate: Date?
    @State private var highlightedDay: HistoryDay?
    @State private var rename: Rename?
    @State private var exportRequest: ExportRequest?
    @State private var obsidianMessage: String?
    @State private var editingOutcomeTask: OutcomeTaskSheetTarget?
    @State private var showingAddExpertSummary = false
    @State private var expertBlocks: [SyncedMeetingExpertBlock] = []
    @State private var loadedExpertBlocksSessionID: UUID?
    @State private var cachedExpertEvents: [SyncedTranscriptEvent] = []
    @State private var cachedExpertEventsSessionID: UUID?
    @State private var cachedExpertEventsKey = ""
    @Environment(\.locale) private var locale

    private struct OutcomeTaskSheetTarget: Identifiable {
        var id: UUID { task.id }
        let outcome: MeetingOutcome
        let task: MeetingOutcomeTask
    }

    private struct Rename: Identifiable {
        let id: UUID
        var title: String
    }

    private struct ExportRequest: Identifiable {
        let id = UUID()
        var sessionID: UUID?
    }

    init(attention: AttentionCoordinator, workspace: NativeDesktopWorkspace? = nil) {
        self.workspace = workspace
        _navigation = ObservedObject(wrappedValue: attention.historyNavigation)
        _journal = ObservedObject(wrappedValue: attention.store.meetingLibrary.workspaceJournal)
        _preferences = ObservedObject(wrappedValue: attention.store)
        self.attention = attention
        _data = ObservedObject(wrappedValue: attention.store.assistant)
        _library = ObservedObject(wrappedValue: attention.store.meetingLibrary)
    }

    private var search: String { navigation.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var currentSyncTopologyRevision: UInt64 {
        max(syncTopologyRevision, workspace?.workspaceSync.historyTopologyRevision ?? 0)
    }

    private func currentBaseSnapshot() -> HistoryViewCache.BaseSnapshot {
        let liveIDs = Set(attention.meetings().flatMap { [$0.sessionID, $0.workspaceSessionID] + $0.segments.map(\.sessionID) })
        let catalogKey = HistoryViewCache.CatalogKey(
            cardsRevision: library.cardsRevision,
            sessionsRevision: journal.sessionsRevision,
            syncTopologyRevision: currentSyncTopologyRevision,
            liveSessionIDs: liveIDs
        )
        let baseKey = HistoryViewCache.BaseKey(
            catalogKey: catalogKey,
            outcomesRevision: data.outcomesRevision,
            outcomeStatusKeys: Set(attention.outcomeStatus.keys),
            snapshotSessionIDs: snapshotSessionIDs,
            showEmptyMeetings: showEmptyMeetings,
            calendar: calendar
        )
        return cache.baseSnapshot(
            key: baseKey,
            libraryCards: library.cards,
            journal: journal,
            outcomes: data.outcomes,
            sync: workspace?.workspaceSync
        )
    }

    private func conversation(_ id: UUID) -> MeetingWorkspaceSession? {
        workspace?.workspaceSync.historyConversation(for: id, in: journal) ?? journal.session(id: id)
    }

    private func resolvedSelectedCard(in base: HistoryViewCache.BaseSnapshot) -> MeetingLibraryCard? {
        guard let id = navigation.selectedSessionID else { return nil }
        let canonical = workspace?.workspaceSync.historySessionID(id) ?? id
        return base.historyCardsByID[canonical]
    }

    private func mainHistoryLayout(
        base: HistoryViewCache.BaseSnapshot,
        searchSnapshot: HistoryViewCache.SearchSnapshot,
        selectedCard: MeetingLibraryCard?
    ) -> some View {
        GeometryReader { geometry in
            let narrow = readingMode || geometry.size.width < 615
            HStack(spacing: 0) {
                if !narrow || navigation.indexVisible || selectedCard == nil {
                    index(base: base, searchSnapshot: searchSnapshot, selectedCard: selectedCard)
                        .frame(width: narrow ? nil : (showCalendarWidget ? 252 : 228))
                        .frame(maxWidth: narrow ? .infinity : nil)
                }
                if !narrow || (!navigation.indexVisible && selectedCard != nil) {
                    if !narrow { Divider() }
                    if let card = selectedCard {
                        selectedMeeting(card, compact: narrow, base: base).id(card.sessionID)
                    } else {
                        Text(L("Choose a meeting")).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .navigationTitle(L("Meeting history"))
        .tint(.orange)
        .onReceive(workspace?.workspaceSync.$historyTopologyRevision.dropFirst().eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { revision in
            syncTopologyRevision = revision
        }
        .onChange(of: base.visibleHistoryCardIDs) { ids in
            if navigation.selectedSessionID == nil, !ids.isEmpty {
                select(searchSnapshot.groups.first?.value.first, searchSnapshot: searchSnapshot)
            }
        }
        .onChange(of: selectedCard?.sessionID) { _ in
            showingTranscriptSources = false
            if let date = selectedCard?.effectiveDate?.date {
                selectedScrubberDate = calendar.startOfDay(for: date)
            }
        }
        .onAppear {
            if let requested = attention.requestedOutcomeSessionID {
                navigation.selectedSessionID = requested
                navigation.indexVisible = false
                attention.requestedOutcomeSessionID = nil
            } else if navigation.selectedSessionID == nil {
                select(searchSnapshot.groups.first?.value.first, searchSnapshot: searchSnapshot)
            }
        }
        .onChange(of: attention.requestedOutcomeSessionID) { id in
            if let id {
                navigation.selectedSessionID = id
                navigation.query = ""
                navigation.indexVisible = false
                attention.requestedOutcomeSessionID = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            calendar = Calendar.current
        }
        .task {
            snapshotSessionIDs = await MeetingSnapshotStore.shared.allSessionIDsWithSnapshots()
        }
        .onReceive(NotificationCenter.default.publisher(for: MeetingSnapshotStore.didChangeNotification)) { _ in
            Task { snapshotSessionIDs = await MeetingSnapshotStore.shared.allSessionIDsWithSnapshots() }
        }
        .onDisappear { data.flushOutcomeEdits() }
    }

    private func outcomeTaskDetailSheet(_ target: OutcomeTaskSheetTarget, selectedSessionID: UUID?) -> some View {
        let sessionID = target.outcome.meetingID
            ?? library.cards.first(where: { $0.outcomeID == target.outcome.id })?.sessionID
            ?? selectedSessionID
            ?? target.outcome.id
        let record = WorkspaceTaskRecord(
            id: target.task.id,
            sessionID: sessionID,
            outcomeID: target.outcome.id,
            meetingTitle: target.outcome.meetingTitle,
            meetingDate: target.outcome.endedAt,
            text: target.task.text,
            owner: target.task.owner,
            assigneeID: target.task.assigneeID,
            dueDay: target.task.dueDay,
            dueAt: target.task.dueAt,
            reminderAt: target.task.reminderAt,
            done: target.task.done,
            completedAt: target.task.completedAt,
            isOwnedByCurrentUser: data.taskProfile.owns(target.task),
            extended: target.task.extended
        )
        return TaskDetailAndContextSheet(
            task: record,
            syncController: attention.taskSync,
            onSave: { payload in
                await attention.setOutcomeTaskExtendedDetails(
                    outcomeID: target.outcome.id,
                    sessionID: sessionID,
                    meetingTitle: target.outcome.meetingTitle,
                    taskID: target.task.id,
                    payload: payload
                )
            },
            onDelete: nil,
            onOpenMeeting: nil
        )
    }

    var body: some View {
        let base = currentBaseSnapshot()
        let searchSnapshot = cache.searchSnapshot(
            query: search,
            base: base,
            journal: journal,
            sync: workspace?.workspaceSync
        )
        let selectedCard = resolvedSelectedCard(in: base)
        mainHistoryLayout(base: base, searchSnapshot: searchSnapshot, selectedCard: selectedCard)
            .sheet(item: $rename) { value in
                RenameMeetingSheet(library: library, sessionID: value.id, currentTitle: value.title)
            }
            .sheet(item: $exportRequest) { value in
                MeetingManualExportView(
                    attention: attention,
                    archiveStore: workspace?.workspaceSync.archiveStore,
                    snapshotSessionIDsProvider: { id in
                        workspace?.workspaceSync.relatedSnapshotSessionIDs(for: id, includeHistoryGroup: false) ?? [id]
                    },
                    singleSessionID: value.sessionID
                )
            }
            .sheet(item: $reviewedDraft) { draft in
                if let selectedCard, selectedCard.sessionID == draft.id {
                    HistoryOutcomeReview(card: selectedCard, draft: draft, attention: attention)
                }
            }
            .sheet(isPresented: $showingGuidance) {
                WorkspaceSavedGuidance(guidance: preferences.workspaceGuidance, journal: journal)
            }
            .sheet(item: $editingOutcomeTask) { target in
                outcomeTaskDetailSheet(target, selectedSessionID: selectedCard?.sessionID)
            }
            .alert(L("Save in Obsidian"), isPresented: Binding(get: { obsidianMessage != nil },
                set: { shown in if !shown { obsidianMessage = nil } })) {
                Button(L("OK"), role: .cancel) { obsidianMessage = nil }
            } message: {
                Text(obsidianMessage ?? "")
            }
    }

    private func index(
        base: HistoryViewCache.BaseSnapshot,
        searchSnapshot: HistoryViewCache.SearchSnapshot,
        selectedCard: MeetingLibraryCard?
    ) -> some View {
            let selectedID = selectedCard?.sessionID
            let activeDate = selectedScrubberDate ?? selectedCard?.effectiveDate.map { calendar.startOfDay(for: $0.date) }
            let dayMarkers = showCalendarWidget ? historyDayMarkers(for: searchSnapshot.groups) : [:]
            return ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        TextField(L("Search meetings"), text: $navigation.query)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            if !showCalendarWidget {
                                let anchor = activeDate ?? searchSnapshot.groups.first?.key.date ?? Date()
                                scrubberMonth = anchor
                                selectedScrubberDate = calendar.startOfDay(for: anchor)
                            }
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showCalendarWidget.toggle()
                            }
                        } label: {
                            Image(systemName: showCalendarWidget ? "calendar.circle.fill" : "calendar")
                                .foregroundStyle(showCalendarWidget ? Color.orange : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L("Jump to date"))
                        .accessibilityLabel(L("Jump to date"))
                        .accessibilityIdentifier("history.calendar.toggle")
                    }
                    .padding(10)

                    if showCalendarWidget {
                        CompactMonthScrubberView(
                            displayedMonth: $scrubberMonth,
                            selectedDate: activeDate,
                            markersByDay: dayMarkers,
                            calendar: calendar,
                            onSelectDay: { date in
                                jumpToHistoryDay(
                                    date,
                                    searchSnapshot: searchSnapshot,
                                    selectedCard: selectedCard,
                                    proxy: proxy
                                )
                            },
                            onToday: {
                                jumpToTodayOrLatest(
                                    searchSnapshot: searchSnapshot,
                                    selectedCard: selectedCard,
                                    proxy: proxy
                                )
                            }
                        )
                        .padding([.horizontal, .bottom], 8)
                        .accessibilityIdentifier("history.calendar.scrubber")
                    }

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(searchSnapshot.groups, id: \.key) { day, cards in
                                DisclosureGroup(isExpanded: Binding(get: { !search.isEmpty || !collapsedDays.contains(day) },
                                    set: { expanded in
                                        guard search.isEmpty else { return }
                                        if expanded { collapsedDays.remove(day) } else { collapsedDays.insert(day) }
                                    })) {
                                    ForEach(cards) { card in
                                        let outcome = card.outcomeID.flatMap { base.outcomesByID[$0] }
                                        Button { select(card, searchSnapshot: searchSnapshot) } label: {
                                            cardRow(card, isSelected: selectedID == card.sessionID, outcome: outcome)
                                        }
                                        .buttonStyle(.plain).accessibilityIdentifier("assistant.meeting-card")
                                    }
                                } label: {
                                    HStack {
                                        Text(day.date?.formatted(.dateTime.day().month(.wide).year().locale(locale)) ?? L("Date unknown"))
                                        Spacer()
                                        Text(cards.count.formatted()).foregroundStyle(.secondary)
                                    }.font(.subheadline.weight(.semibold))
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(highlightedDay == day ? Color.orange.opacity(0.14) : Color.clear)
                                )
                                .id(day)
                            }
                        }.padding(8)
                    }
                    if searchSnapshot.groups.isEmpty {
                        if search.isEmpty && !showEmptyMeetings && !base.historyCards.isEmpty {
                            VStack(spacing: 8) {
                                Text(L("Empty meetings are hidden."))
                                    .font(.callout).foregroundStyle(.secondary)
                                Button(L("Show empty meetings")) { showEmptyMeetings = true }
                            }.padding()
                        } else {
                            Text(search.isEmpty ? L("Meeting notes and outcomes appear here.") : L("No matching meetings"))
                                .font(.callout).foregroundStyle(.secondary).padding()
                        }
                    }
                    Divider()
                    Menu(L("History options")) {
                        Toggle(L("Show empty meetings"), isOn: $showEmptyMeetings)
                        Toggle(L("Reading mode"), isOn: $readingMode)
                        Button(L("Saved guidance")) { showingGuidance = true }
                        Button(L("Export Markdown…")) { exportRequest = ExportRequest() }.disabled(base.libraryCardIDs.isEmpty)
                    }.padding(10)
                }.background(Color(nsColor: .controlBackgroundColor))
            }
    }

    private func historyDayMarkers(for groups: [(key: HistoryDay, value: [MeetingLibraryCard])]) -> [Date: CompactCalendarDayMarker] {
        var markers: [Date: CompactCalendarDayMarker] = [:]
        for (day, cards) in groups {
            guard let date = day.date else { continue }
            markers[calendar.startOfDay(for: date)] = CompactCalendarDayMarker(primaryCount: cards.count)
        }
        return markers
    }

    private func jumpToTodayOrLatest(
        searchSnapshot: HistoryViewCache.SearchSnapshot,
        selectedCard: MeetingLibraryCard?,
        proxy: ScrollViewProxy
    ) {
        let today = calendar.startOfDay(for: Date())
        if searchSnapshot.groups.contains(where: { $0.key.date.map { calendar.isDate($0, inSameDayAs: today) } ?? false }) {
            jumpToHistoryDay(today, searchSnapshot: searchSnapshot, selectedCard: selectedCard, proxy: proxy)
        } else if let latest = searchSnapshot.groups.first?.key.date {
            jumpToHistoryDay(latest, searchSnapshot: searchSnapshot, selectedCard: selectedCard, proxy: proxy)
        }
    }

    private func jumpToHistoryDay(
        _ date: Date,
        searchSnapshot: HistoryViewCache.SearchSnapshot,
        selectedCard: MeetingLibraryCard?,
        proxy: ScrollViewProxy
    ) {
        let targetStart = calendar.startOfDay(for: date)
        guard let group = searchSnapshot.groups.first(where: {
            $0.key.date.map { calendar.isDate($0, inSameDayAs: targetStart) } ?? false
        }) else {
            return
        }
        selectedScrubberDate = targetStart
        scrubberMonth = targetStart
        collapsedDays.remove(group.key)
        if let firstCard = group.value.first,
           !group.value.contains(where: { $0.sessionID == selectedCard?.sessionID }) {
            select(firstCard, searchSnapshot: searchSnapshot)
        }
        highlightedDay = group.key
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(group.key, anchor: .top)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if highlightedDay == group.key {
                highlightedDay = nil
            }
        }
    }

    private func select(_ card: MeetingLibraryCard?, searchSnapshot: HistoryViewCache.SearchSnapshot? = nil) {
        let eventID: String? = if let card, !search.isEmpty {
            if let searchSnapshot {
                cache.matchedEventID(
                    for: card.sessionID,
                    query: search,
                    in: searchSnapshot,
                    journal: journal,
                    sync: workspace?.workspaceSync
                )
            } else {
                HistoryViewCache.firstMatchingVisibleEventID(in: conversation(card.sessionID), query: search)
            }
        } else {
            nil
        }
        navigation.select(
            sessionID: card?.sessionID,
            eventID: eventID,
            tab: eventID != nil ? .transcript : .summary
        )
    }

    private func selectedMeeting(
        _ card: MeetingLibraryCard,
        compact: Bool,
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        let sources = base.groupedCards(for: card.sessionID)
        return VStack(spacing: 0) {
            if compact || navigation.source != nil {
                HStack {
                    Button {
                        if let source = navigation.source {
                            navigation.source = nil
                            workspace?.show(section: source)
                        } else { navigation.indexVisible = true }
                    } label: {
                        Label(L("Back"), systemImage: "chevron.left")
                            .flipsForRightToLeftLayoutDirection(true)
                    }.buttonStyle(.borderless)
                    Spacer()
                }.padding([.top, .horizontal], 12)
            }
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.title).font(.title2.bold()).lineLimit(2)
                    if let date = card.effectiveDate {
                        Text(date.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        if date.fromEnd {
                            Text(L("By end time")).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("assistant.date-end-fallback")
                        }
                    } else {
                        Text(L("Date unknown")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if base.libraryCardIDs.contains(card.sessionID) {
                    Button { rename = Rename(id: card.sessionID, title: card.title) } label: {
                        Image(systemName: "pencil")
                    }.buttonStyle(.borderless).help(L("Rename meeting")).accessibilityLabel(L("Rename meeting"))
                    exportButtons(sessionID: card.sessionID)
                }
                if workspace != nil {
                    Button {
                        let outcome = card.outcomeID.flatMap { base.outcomesByID[$0] }
                        Task { @MainActor in
                            let record = try? await library.store.session(card.sessionID)
                            let wsSession = conversation(card.sessionID)
                            let seriesID = record?.calendarSeriesID ?? outcome?.seriesID ?? wsSession?.calendarSeriesID
                            let url = record?.invitation ?? outcome?.invitation ?? URL(string: "about:blank")!
                            attention.editInstructions(
                                invitation: url,
                                seriesID: seriesID,
                                title: card.title
                            )
                        }
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help(L("Meeting settings…"))
                    .accessibilityLabel(L("Meeting settings…"))

                    Button(L("Participation and calendar"), systemImage: "calendar.badge.clock") { showingContext = true }
                        .labelStyle(.iconOnly).help(L("Participation and calendar"))
                }
            }.padding(16)
            NativeSegmentedControl(
                label: L("Meeting history"),
                selection: Binding(get: {
                    navigation.tab == .transcript ? MeetingHistoryTab.transcript : .summary
                }, set: { navigation.tab = $0 }),
                options: [
                    .init(value: .summary, title: L("Summary")),
                    .init(value: .transcript, title: L("Transcript")),
                ]
            ).padding([.horizontal, .bottom], 10)
            Divider()
            switch navigation.tab {
            case .summary, .tasks, .notes: overview(card, sources: sources, base: base)
            case .transcript:
                if let session = conversation(card.sessionID), !session.events.isEmpty {
                    WorkspaceSessionReview(session: session, journal: journal, guidance: preferences.workspaceGuidance,
                                           highlightedEventID: navigation.eventID, showsDelete: sources.count <= 1,
                                           onBookmark: { event in
                                               let source = sources.first {
                                                   journal.session(id: $0.sessionID)?.events.contains { $0.id == event } == true
                                               }?.sessionID ?? journal.sessions.first {
                                                   (workspace?.workspaceSync.historySessionID($0.id) ?? $0.id) == card.sessionID &&
                                                       $0.events.contains { $0.id == event }
                                               }?.id ?? session.id
                                               journal.toggleBookmark(sessionID: source, eventID: event)
                                           })
                } else if loadedArchiveID == card.sessionID, !archivedEvents.isEmpty {
                    ArchivedHistoryTranscript(
                        events: archivedEvents,
                        title: card.title,
                        startedAt: card.effectiveDate?.date ?? card.startedAt,
                        endedAt: card.endedAt
                    )
                } else {
                    VStack(spacing: 10) {
                        Text(L("No saved transcript or assistant reply text is available for this meeting."))
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        if let workspace {
                            HistorySyncNowButton(
                                preferences: workspace.library.sync,
                                workspaceSync: workspace.workspaceSync
                            )
                            Button(L("Settings")) { workspace.settingsTab = 0; workspace.show(section: .settings) }
                        }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: card.sessionID) {
            guard let workspace else { return }
            let events = await workspace.workspaceSync.archiveStore.loadTranscript(sessionID: card.sessionID)
            guard !Task.isCancelled else { return }
            archivedEvents = events ?? []
            loadedArchiveID = card.sessionID
        }
        .sheet(isPresented: $showingContext) {
            if let workspace { MeetingHistoryContext(card: card, workspace: workspace) }
        }
    }

    private func overview(
        _ card: MeetingLibraryCard,
        sources: [MeetingLibraryCard],
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        let baseIDs = Set([card.sessionID] + sources.map(\.sessionID))
        let snapshotIDs = Array(Set(baseIDs.flatMap {
            workspace?.workspaceSync.relatedSnapshotSessionIDs(for: $0, includeHistoryGroup: true) ?? [$0]
        })).sorted { $0.uuidString < $1.uuidString }
        let snapshotKey = snapshotIDs.map(\.uuidString).joined(separator: ",")
        let visibleSnapshots = loadedSnapshotKey == snapshotKey ? selectedMeetingSnapshots : []
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !visibleSnapshots.isEmpty {
                        MacMeetingSnapshotsStripView(
                            snapshots: visibleSnapshots,
                            onSaveCaption: { snap, caption in
                                Task {
                                    _ = try? await MeetingSnapshotStore.shared.updateCaption(caption, snapshotID: snap.id, sessionID: snap.sessionID)
                                    let refreshed = await MeetingSnapshotStore.shared.snapshots(for: snapshotIDs)
                                    selectedMeetingSnapshots = refreshed
                                    loadedSnapshotKey = snapshotKey
                                    for dirtyID in Set([card.sessionID, snap.sessionID]) {
                                        try? await library.store.markSnapshotExportDirty(sessionID: dirtyID)
                                    }
                                }
                            },
                            onDelete: { snap in
                                Task {
                                    try? await MeetingSnapshotStore.shared.delete(snapshotID: snap.id, sessionID: snap.sessionID)
                                    let refreshed = await MeetingSnapshotStore.shared.snapshots(for: snapshotIDs)
                                    selectedMeetingSnapshots = refreshed
                                    loadedSnapshotKey = snapshotKey
                                    for dirtyID in Set([card.sessionID, snap.sessionID]) {
                                        try? await library.store.markSnapshotExportDirty(sessionID: dirtyID)
                                    }
                                }
                            }
                        )
                        .padding([.top, .horizontal], 20)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        if sources.count > 1 {
                            Picker(L("Notes"), selection: Binding(get: {
                                sources.first(where: { $0.sessionID == selectedNoteSource })?.sessionID ?? card.sessionID
                            }, set: { selectedNoteSource = $0 })) {
                                ForEach(sources) { source in
                                    Text(source.title + " · " + workspaceDate(source.startedAt)).tag(source.sessionID)
                                }
                            }
                        }
                        let source = sources.first { $0.sessionID == selectedNoteSource } ?? card
                        meetingNotes(source).id(source.sessionID)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }.padding([.top, .horizontal], 20).id("notes")
                    outcomeContent(card, base: base)
                    overviewTasks(sources: sources, base: base).padding(.horizontal, 20).id("tasks")
                    if let outcome = card.outcomeID.flatMap({ base.outcomesByID[$0] }) {
                        seriesHistory(outcome).padding(.horizontal, 20)
                    }
                    AssistantOutcomeHistoryView(store: library.store, sessionID: card.sessionID, updatedAt: card.updatedAt)
                    ParticipationOutcomeActivity(sessionID: card.sessionID, root: attention.store.root)
                }.padding(.bottom, 20)
            }
            .task(id: snapshotKey) {
                currentSnapshotKey = snapshotKey
                let loaded = await MeetingSnapshotStore.shared.snapshots(for: snapshotIDs)
                guard !Task.isCancelled, currentSnapshotKey == snapshotKey else { return }
                selectedMeetingSnapshots = loaded
                loadedSnapshotKey = snapshotKey
            }
            .onReceive(NotificationCenter.default.publisher(for: MeetingSnapshotStore.didChangeNotification)) { notification in
                if let changedID = notification.userInfo?["sessionID"] as? UUID,
                   !snapshotIDs.contains(changedID) {
                    return
                }
                let targetKey = snapshotKey
                let targetIDs = snapshotIDs
                Task {
                    let loaded = await MeetingSnapshotStore.shared.snapshots(for: targetIDs)
                    guard currentSnapshotKey == targetKey else { return }
                    selectedMeetingSnapshots = loaded
                    loadedSnapshotKey = targetKey
                }
            }
            .task(id: navigation.taskID) {
                if let id = navigation.taskID { scroll.scrollTo(id, anchor: .center) }
            }
            .task(id: card.sessionID) {
                await reloadExpertBlocks(for: card.sessionID)
            }
            .task(id: expertEventsTaskKey(for: card)) {
                await loadExpertEventsIfNeeded(for: card, base: base)
            }
            .sheet(isPresented: $showingAddExpertSummary) {
                let events = cachedExpertEventsSessionID == card.sessionID ? cachedExpertEvents : []
                ExpertSummaryGeneratorSheet(
                    attention: attention,
                    card: card,
                    sessionEvents: events
                ) {
                    Task { await reloadExpertBlocks(for: card.sessionID) }
                }
            }
            .task(id: navigation.tab) {
                if navigation.tab == .tasks, navigation.taskID == nil { scroll.scrollTo("tasks", anchor: .top) }
                if navigation.tab == .notes { scroll.scrollTo("notes", anchor: .top) }
            }
        }
    }

    @ViewBuilder private func overviewTasks(
        sources: [MeetingLibraryCard],
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        let outcomes = sources.compactMap { $0.outcomeID.flatMap { base.outcomesByID[$0] } }
        if outcomes.isEmpty {
            GroupBox(L("Tasks")) {
                Text(L("No tasks yet.")).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ForEach(outcomes) { outcome in
                if outcomes.count > 1 { Text(outcome.meetingTitle).font(.headline) }
                meetingTasks(outcome, base: base)
            }
        }
    }

    private func meetingNotes(_ card: MeetingLibraryCard) -> some View {
        MeetingNotesView(sessionID: card.sessionID, notes: attention.store.notes, title: L("My notes"),
            ended: false, openWindow: {
                let main = NSApp.keyWindow
                attention.store.notes.windows.open(sessionID: card.sessionID, title: card.title,
                    date: card.effectiveDate?.date, showInMain: { [weak main] in
                        if let workspace { workspace.openMeetingHistory(card.sessionID, tab: .notes, activate: true) }
                        else { attention.requestedOutcomeSessionID = card.sessionID }
                        if main?.isMiniaturized == true { main?.deminiaturize(nil) }
                        main?.makeKeyAndOrderFront(nil)
                    })
            }, compactWhenEmpty: true)
    }

    @ViewBuilder private func outcomeContent(
        _ card: MeetingLibraryCard,
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        let activeExpertBlocks = loadedExpertBlocksSessionID == card.sessionID ? expertBlocks.filter { !$0.isDeleted.value } : []
        let primaryBlock: SyncedMeetingExpertBlock? = {
            guard let dom = card.dominantRole else { return activeExpertBlocks.first }
            if let bid = dom.expertBlockID, let exact = activeExpertBlocks.first(where: { $0.id == bid }) {
                return exact
            }
            return activeExpertBlocks.first(where: { $0.skillID == dom.skillID && $0.presetID == dom.presetID })
                ?? activeExpertBlocks.first
        }()
        let secondaryBlocks = activeExpertBlocks.filter { $0.id != primaryBlock?.id }
        let suppressCoreOutcome = card.dominantRole?.coreOutcomePolicy == .expertOnly && !activeExpertBlocks.isEmpty

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let dom = card.dominantRole, dom.skillID != AssistantSkill.personalAssistantID {
                    Label(dom.skillID, systemImage: "star.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                Spacer()
                Button {
                    showingAddExpertSummary = true
                } label: {
                    Label(L("Add Expert Summary"), systemImage: "plus.bubble")
                }
                .controlSize(.small)
                .accessibilityIdentifier("assistant.add-expert-summary")
            }
            .padding([.top, .horizontal], 20)

            let events = (primaryBlock != nil || !secondaryBlocks.isEmpty) && cachedExpertEventsSessionID == card.sessionID
                ? cachedExpertEvents
                : []

            if let primaryBlock {
                ExpertBlockCardView(
                    attention: attention,
                    block: primaryBlock,
                    isPrimary: true,
                    sessionEvents: events
                ) {
                    Task { await reloadExpertBlocks(for: card.sessionID) }
                }
                .padding(.horizontal, 20)
            }

            historyOutcomeActions(card, base: base)
            if let id = card.outcomeID, let error = data.outcomeWriteErrors[id] {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Outcome changes could not be saved. %@", error)).font(.callout).foregroundStyle(.red)
                    HStack {
                        Button(L("Retry")) { attention.store.retryOutcomeEdits(id) }
                        Button(L("Discard unsaved changes"), role: .destructive) {
                            attention.store.discardOutcomeEdits(id)
                        }
                    }
                }.padding(16)
            }
            if !suppressCoreOutcome {
                if card.outcomeState == .failed || card.outcomeState == .pending {
                    generationDetail(card, base: base)
                } else if let outcome = card.outcomeID.flatMap({ base.outcomesByID[$0] }) {
                    detail(outcome, card: card, base: base)
                } else if card.state == .active || card.state == .reconnecting {
                    Text(L("Meeting in progress"))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(20)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("Outcome unavailable")).foregroundStyle(.secondary)
                        if let error = attention.outcomeError[card.sessionID] {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                        Button {
                            triggerRegenerate(card, base: base)
                        } label: {
                            Label(L("Generate summary"), systemImage: "sparkles")
                        }
                        .disabled(attention.outcomeStatus[card.sessionID] != nil)
                        .accessibilityIdentifier("assistant.generate-outcome")
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
            }

            if !secondaryBlocks.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(secondaryBlocks) { block in
                        ExpertBlockCardView(
                            attention: attention,
                            block: block,
                            isPrimary: false,
                            sessionEvents: events
                        ) {
                            Task { await reloadExpertBlocks(for: card.sessionID) }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func reloadExpertBlocks(for sessionID: UUID) async {
        let blocks = (try? await library.store.expertBlocks(for: sessionID)) ?? []
        expertBlocks = blocks
        loadedExpertBlocksSessionID = sessionID
    }

    private func expertEventsTaskKey(for card: MeetingLibraryCard) -> String {
        let activeCount = loadedExpertBlocksSessionID == card.sessionID
            ? expertBlocks.reduce(into: 0) { count, block in
                if !block.isDeleted.value { count += 1 }
            }
            : 0
        guard activeCount > 0 || showingAddExpertSummary else { return "" }
        let archiveCount = loadedArchiveID == card.sessionID ? archivedEvents.count : -1
        return "\(card.sessionID.uuidString)-\(journal.sessionsRevision)-\(currentSyncTopologyRevision)-\(archiveCount)-\(showingAddExpertSummary)"
    }

    private func loadExpertEventsIfNeeded(for card: MeetingLibraryCard, base: HistoryViewCache.BaseSnapshot) async {
        let key = expertEventsTaskKey(for: card)
        guard !key.isEmpty else {
            if cachedExpertEventsSessionID != card.sessionID {
                cachedExpertEvents = []
                cachedExpertEventsSessionID = nil
                cachedExpertEventsKey = ""
            }
            return
        }
        guard cachedExpertEventsKey != key || cachedExpertEventsSessionID != card.sessionID else { return }

        let targetSessionID = card.sessionID
        let rawSourceIDs = base.groupedCards(for: targetSessionID).map(\.sessionID)
        let sourceIDs = Array(Set(([targetSessionID] + rawSourceIDs).flatMap {
            workspace?.workspaceSync.relatedSnapshotSessionIDs(for: $0, includeHistoryGroup: true) ?? [$0]
        }))
        let rawJournalEvents = conversation(targetSessionID)?.events ?? []
        let syncedEvents = await workspace?.workspaceSync.syncedTranscriptEventsAsync(for: sourceIDs) ?? []
        let archiveEvents = loadedArchiveID == targetSessionID ? archivedEvents : []

        let combined = await Task.detached(priority: .userInitiated) {
            var byID: [String: SyncedTranscriptEvent] = [:]
            for event in MeetingWorkspaceJournal.syncedTranscriptEvents(from: rawJournalEvents) {
                byID[event.id] = event
            }
            for event in syncedEvents {
                byID[event.id] = event
            }
            for event in archiveEvents {
                byID[event.id] = event
            }
            return byID.values.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        }.value

        guard !Task.isCancelled else { return }
        cachedExpertEvents = combined
        cachedExpertEventsSessionID = targetSessionID
        cachedExpertEventsKey = key
    }

    @ViewBuilder private func historyOutcomeActions(
        _ card: MeetingLibraryCard,
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        if let draft = attention.historyOutcomeDrafts[card.sessionID] {
            Button(L("Review summary draft")) { reviewedDraft = draft }.padding(16)
        } else if let status = attention.outcomeStatus[card.sessionID] {
            ProgressView(status).controlSize(.small).padding(16)
        } else if let session = conversation(card.sessionID) {
            let writer = preferences.effectiveWriter
            let end = session.endedAt ?? card.endedAt ?? card.startedAt
            let windowKey = HistoryViewCache.OutcomeWindowKey(
                sessionID: card.sessionID,
                title: card.title,
                endedAt: end,
                sessionsRevision: journal.sessionsRevision,
                cardsRevision: library.cardsRevision,
                syncTopologyRevision: currentSyncTopologyRevision,
                onDevice: writer.kind == .apple,
                contextTokens: preferences.outcomeContextTokens
            )
            let cached = cache.outcomeWindow(key: windowKey, card: card, session: session)
            let previous = card.outcomeID.flatMap { base.outcomesByID[$0] }
            if !cached.window.lines.isEmpty, previous?.transcriptFingerprint != cached.fingerprint {
                VStack(alignment: .leading, spacing: 6) {
                    if previous?.transcriptFingerprint != nil {
                        Label(L("The available transcript has changed."), systemImage: "text.badge.plus")
                            .foregroundStyle(.secondary)
                    }
                    Button(previous == nil ? L("Generate summary") : L("Refresh summary")) {
                        attention.prepareHistoryOutcome(sessionID: card.sessionID, title: card.title, endedAt: end, window: cached.window)
                    }
                    if (card.state == .active || card.state == .reconnecting),
                       let error = attention.outcomeError[card.sessionID] {
                        Text(error).foregroundStyle(.orange)
                    }
                }.padding(16)
            }
        }
    }

    @ViewBuilder private func cardRow(
        _ card: MeetingLibraryCard,
        isSelected: Bool,
        outcome: MeetingOutcome?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(card.title).fontWeight(.semibold).lineLimit(1)
                if let dom = card.dominantRole, dom.skillID != AssistantSkill.personalAssistantID {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(Color.accentColor)
                        .help(dom.skillID)
                }
                if card.hasNotes {
                    Image(systemName: "note.text").font(.caption).foregroundStyle(.secondary)
                        .help(L("Has notes"))
                }
                Spacer()
            }
            HStack(spacing: 6) {
                if let date = card.effectiveDate {
                    Text(date.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        .help(date.fromEnd ? L("By end time") : L("Start time"))
                    if date.fromEnd {
                        Text(L("By end time")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                switch card.outcomeState {
                case .pending:
                    Text("·").foregroundStyle(.secondary)
                    Text(L("Preparing outcome…")).font(.caption).foregroundStyle(.secondary)
                case .failed:
                    Text("·").foregroundStyle(.secondary)
                    Text(L("Outcome failed")).font(.caption).foregroundStyle(.red)
                case .ready:
                    Text(L("Outcome ready")).font(.caption).foregroundStyle(.secondary)
                case .draft, .notStarted:
                    Text(card.state == .active || card.state == .reconnecting ? L("Meeting in progress") : L("Outcome unavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let outcome {
                    Text("·").foregroundStyle(.secondary)
                    Text(MeetingOutcomePrompt.displayText(outcome.summary)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let verdict = card.expertVerdictPreview, !verdict.isEmpty {
                    Text("·").foregroundStyle(.secondary)
                    Text(verdict).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let status = attention.outcomeStatus[card.sessionID] {
                    Text("·").foregroundStyle(.secondary)
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.orange.opacity(0.13) : .clear,
                in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }

    private func generationDetail(_ card: MeetingLibraryCard, base: HistoryViewCache.BaseSnapshot? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = attention.outcomeError[card.sessionID] {
                Text(error).foregroundStyle(.red)
            } else if card.outcomeState == .failed {
                let failure = card.outcomeErrorCode.flatMap(MeetingOutcomeFailure.init(rawValue:))
                Text(failure?.localizedDescription ?? L("The outcome could not be generated."))
                    .foregroundStyle(.red)
            } else {
                Text(L("Preparing outcome…")).foregroundStyle(.secondary)
            }
            if card.outcomeState == .failed {
                if card.hasOutcomeInput, let id = card.outcomeID {
                    HStack {
                        Button(L("Retry outcome")) { attention.retryOutcome(for: card.sessionID, outcomeID: id, refreshPrompt: true) }
                            .accessibilityIdentifier("assistant.retry-outcome")
                            .disabled(attention.outcomeStatus[card.sessionID] != nil)
                        Button {
                            triggerRegenerate(card, base: base)
                        } label: {
                            Label(L("Regenerate"), systemImage: "sparkles")
                        }
                        .disabled(attention.outcomeStatus[card.sessionID] != nil)
                        .accessibilityIdentifier("assistant.regenerate-outcome")
                    }
                } else {
                    Text(L("The original meeting input is unavailable for retry.")).foregroundStyle(.secondary)
                    Button {
                        triggerRegenerate(card, base: base)
                    } label: {
                        Label(L("Regenerate"), systemImage: "sparkles")
                    }
                    .disabled(attention.outcomeStatus[card.sessionID] != nil)
                    .accessibilityIdentifier("assistant.regenerate-outcome")
                }
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func triggerRegenerate(_ card: MeetingLibraryCard, base: HistoryViewCache.BaseSnapshot? = nil) {
        let resolvedBase = base ?? currentBaseSnapshot()
        let rawSourceIDs = resolvedBase.groupedCards(for: card.sessionID).map(\.sessionID)
        let sourceIDs = Array(Set(([card.sessionID] + rawSourceIDs).flatMap {
            workspace?.workspaceSync.relatedSnapshotSessionIDs(for: $0, includeHistoryGroup: true) ?? [$0]
        }))
        let events = conversation(card.sessionID)?.events ?? []
        let synced = workspace?.workspaceSync.syncedTranscriptEvents(for: sourceIDs) ?? []
        let archive = loadedArchiveID == card.sessionID ? archivedEvents : []
        attention.regenerateOutcome(
            card: card,
            noteSessionIDs: sourceIDs,
            journalEvents: events,
            syncedEvents: synced,
            archivedEvents: archive,
            archiveStore: workspace?.workspaceSync.archiveStore
        )
    }

    private func exportButtons(sessionID: UUID) -> some View {
        HStack {
            Button(L("Export Markdown…")) { exportRequest = ExportRequest(sessionID: sessionID) }
            Button(L("Save in Obsidian")) {
                Task { @MainActor in
                    guard await attention.store.notes.flush(sessionID: sessionID) else {
                        obsidianMessage = L("The local note could not be saved. Export Markdown to recover the draft.")
                        return
                    }
                    await attention.store.waitForOutcomeWrites()
                    do {
                        try await library.saveInObsidian(sessionID)
                        obsidianMessage = L("The saved meeting was queued for Obsidian.")
                    } catch { obsidianMessage = error.localizedDescription }
                }
            }
        }
    }

    @ViewBuilder private func detail(
        _ outcome: MeetingOutcome,
        card: MeetingLibraryCard,
        base: HistoryViewCache.BaseSnapshot
    ) -> some View {
        let binding = Binding(get: { data.outcome(id: outcome.id) ?? outcome },
            set: { data.updateOutcome($0) })
        let summary = Binding(get: { MeetingOutcomePrompt.displayText(binding.wrappedValue.summary) }, set: { text in
            var edited = binding.wrappedValue
            edited.summary = text
            binding.wrappedValue = edited
        })
        let eventsIndex = visibleEventsIndex(for: outcome)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                Button(L("Copy as text")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(outcome.shareText, forType: .string)
                }
                Button(L("Send to meeting chat")) {
                    if let target = attention.outcomeChatTarget(outcome) {
                        pendingSend = (outcome.id, target.sessionID)
                    }
                }
                .disabled(attention.outcomeChatTarget(outcome) == nil)
                Button {
                    triggerRegenerate(card, base: base)
                } label: {
                    Label(L("Regenerate"), systemImage: "sparkles")
                }
                .disabled(attention.outcomeStatus[card.sessionID] != nil)
                .accessibilityIdentifier("assistant.regenerate-outcome")
            }
            if pendingSend?.outcome == outcome.id, let meetingID = pendingSend?.meeting,
               let target = attention.meetings().first(where: { $0.sessionID == meetingID && !$0.isClosed }) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Send this outcome to the chat of “%@”?", target.title)).font(.headline)
                    if target.sessionID != outcome.meetingID {
                        Text(L("This is the meeting open now. The outcome is from an earlier occurrence."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Text(MeetingOutcomePrompt.displayText(outcome.summary)).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                    HStack {
                        Button(L("Confirm")) {
                            pendingSend = nil
                            _ = attention.sendOutcome(outcome, to: meetingID)
                        }.buttonStyle(.borderedProminent).accessibilityIdentifier("assistant.outcome.confirm")
                        Button(L("Cancel"), role: .cancel) { pendingSend = nil }
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
            if let error = attention.outcomeError[outcome.id] ?? outcome.meetingID.flatMap({ attention.outcomeError[$0] }) {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            GroupBox(L("Summary")) {
                TextField(L("Summary"), text: summary, axis: .vertical).lineLimit(3...8)
                    .textFieldStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("history.summary")
            }
            if hasDecisionSources(outcome, index: eventsIndex) {
                Toggle(L("Show transcript references"), isOn: $showingTranscriptSources)
                    .toggleStyle(.checkbox).font(.caption)
                    .accessibilityIdentifier("history.show-sources")
            }
            editableLines(L("Decisions"), values: binding.decisions,
                          evidence: outcome.decisionEvidence ?? [:], eventsIndex: eventsIndex)
            editableLines(L("Open questions"), values: binding.openQuestions)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func seriesHistory(_ outcome: MeetingOutcome) -> some View {
        if outcome.seriesID != nil || outcome.invitation != nil {
            GroupBox(L("Series history")) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(data.seriesOutcomes(invitation: outcome.invitation, series: outcome.seriesID)) { item in
                        Button { select(library.cards.first { $0.outcomeID == item.id }) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.knownEndedAt?.formatted(date: .abbreviated, time: .shortened) ?? L("Date unknown")).font(.caption.weight(.semibold))
                                Text(MeetingOutcomePrompt.displayText(item.summary)).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func meetingTasks(_ outcome: MeetingOutcome, base: HistoryViewCache.BaseSnapshot) -> some View {
        let binding = Binding(get: { data.outcome(id: outcome.id) ?? outcome },
                              set: { data.updateOutcome($0) })
        return VStack(alignment: .leading, spacing: 12) {
            GroupBox(L("Tasks")) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(outcome.tasks.filter(data.isTaskOperational)) { task in
                        let taskBinding = Binding<MeetingOutcomeTask>(
                            get: { binding.wrappedValue.tasks.first { $0.id == task.id } ?? task },
                            set: { updated in
                                var copy = binding.wrappedValue
                                guard let idx = copy.tasks.firstIndex(where: { $0.id == task.id }) else { return }
                                copy.tasks[idx] = updated
                                binding.wrappedValue = copy
                            }
                        )
                        HStack(alignment: .top, spacing: 8) {
                            Toggle(L("Task completed"), isOn: Binding(get: { taskBinding.wrappedValue.done }, set: { done in
                                var current = taskBinding.wrappedValue
                                current.setDone(done)
                                taskBinding.wrappedValue = current
                            })).labelsHidden()
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(L("Task"), text: Binding(get: {
                                    MeetingOutcomePrompt.displayText(taskBinding.wrappedValue.text)
                                }, set: { text in
                                    var current = taskBinding.wrappedValue
                                    current.text = text
                                    taskBinding.wrappedValue = current
                                }), axis: .vertical).textFieldStyle(.plain)
                                HStack {
                                    TextField(L("Owner"), text: Binding(get: {
                                        MeetingOutcomePrompt.displayText(taskBinding.wrappedValue.owner)
                                    }, set: { owner in
                                        var current = taskBinding.wrappedValue
                                        guard current.owner != owner else { return }
                                        current.owner = owner
                                        current.assigneeID = nil
                                        current.reminderAt = nil
                                        taskBinding.wrappedValue = current
                                    })).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                                    if let due = task.dateForDisplay(calendar: calendar) {
                                        Text(L("Due %@", due.formatted(date: .abbreviated, time: task.dueDay == nil ? .shortened : .omitted)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Button(task.reminderAt == nil ? L("Remind me") : L("Reminder set")) { attention.remind(task, in: outcome) }
                                .disabled(task.reminderAt != nil || task.done || !data.taskProfile.owns(task))
                            Button {
                                editingOutcomeTask = OutcomeTaskSheetTarget(outcome: outcome, task: task)
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderless)
                            .help(L("Task details, reminder rules & discussion meeting"))
                            .accessibilityLabel(L("Task details, reminder rules & discussion meeting"))
                            Button { var copy = binding.wrappedValue; copy.tasks.removeAll { $0.id == task.id }; data.updateOutcome(copy) } label: {
                                Image(systemName: "trash")
                            }.buttonStyle(.borderless).help(L("Delete task")).accessibilityLabel(L("Delete task"))
                        }
                        .padding(6)
                        .background(navigation.taskID == task.id ? Color.orange.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .id(task.id)
                    }
                    Button(L("Add task")) { var copy = binding.wrappedValue; copy.tasks.append(.init(text: L("New task"))); data.updateOutcome(copy) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !outcome.taskReviewCandidates.isEmpty {
                GroupBox(L("Review suggested tasks")) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(outcome.taskReviewCandidates) { candidate in
                            HStack {
                                Text(MeetingOutcomePrompt.displayText(candidate.text))
                                Spacer()
                                if !outcome.tasks.isEmpty {
                                    Menu(L("Match existing task")) {
                                        ForEach(outcome.tasks) { existing in
                                            Button(MeetingOutcomePrompt.displayText(existing.text)) {
                                                attention.reviewTaskCandidate(candidate, in: outcome, accept: false, matchedTaskID: existing.id)
                                            }
                                        }
                                    }
                                }
                                Button(L("Add")) { attention.reviewTaskCandidate(candidate, in: outcome, accept: true) }
                                Button(L("Dismiss")) { attention.reviewTaskCandidate(candidate, in: outcome, accept: false) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func visibleEventsIndex(for outcome: MeetingOutcome) -> HistoryViewCache.VisibleEventsIndex? {
        guard let evidence = outcome.decisionEvidence, !evidence.isEmpty,
              !outcome.decisions.isEmpty, let sessionID = outcome.meetingID else {
            return nil
        }
        let key = HistoryViewCache.VisibleEventsKey(
            sessionID: sessionID,
            sessionsRevision: journal.sessionsRevision,
            cardsRevision: library.cardsRevision,
            syncTopologyRevision: currentSyncTopologyRevision
        )
        return cache.visibleEventsIndex(key: key, journal: journal, sync: workspace?.workspaceSync)
    }

    private func hasDecisionSources(_ outcome: MeetingOutcome, index: HistoryViewCache.VisibleEventsIndex?) -> Bool {
        guard let index, let evidence = outcome.decisionEvidence else { return false }
        return outcome.decisions.contains { decision in
            (evidence[decision] ?? []).contains { index.byID[$0] != nil }
        }
    }

    @ViewBuilder private func decisionSources(
        _ ids: [String],
        index: HistoryViewCache.VisibleEventsIndex?
    ) -> some View {
        if let index, !ids.isEmpty {
            let events = Set(ids).compactMap { index.byID[$0] }.sorted { $0.order < $1.order }.map(\.event)
            ForEach(events) { event in
                decisionSource(event)
            }
        }
    }

    private func decisionSource(_ event: MeetingWorkspaceEvent) -> some View {
        let timestamp: String = workspaceDate(event.occurredAt)
        let title: String = timestamp + " · " + event.displayAuthor
        return Button {
            navigation.eventID = event.id
            navigation.tab = .transcript
        } label: {
            Label(title, systemImage: "text.quote")
        }.buttonStyle(.borderless).foregroundStyle(.orange).font(.caption)
            .help(event.displayText)
            .accessibilityIdentifier("history.decision-source")
    }

    private func editableLines(
        _ title: String,
        values: Binding<[String]>,
        evidence: [String: [String]] = [:],
        eventsIndex: HistoryViewCache.VisibleEventsIndex? = nil
    ) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(values.wrappedValue.enumerated()), id: \.offset) { index, current in
                    let lineBinding = Binding<String>(
                        get: { MeetingOutcomePrompt.displayText(values.wrappedValue.indices.contains(index) ? values.wrappedValue[index] : current) },
                        set: { newValue in
                            guard values.wrappedValue.indices.contains(index) else { return }
                            values.wrappedValue[index] = newValue
                        }
                    )
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField(title, text: lineBinding, axis: .vertical).textFieldStyle(.plain)
                            if showingTranscriptSources {
                                decisionSources(evidence[current] ?? [], index: eventsIndex)
                            }
                        }
                        Button {
                            guard values.wrappedValue.indices.contains(index) else { return }
                            values.wrappedValue.remove(at: index)
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help(L("Delete line"))
                    }
                }
                Button(L("Add line")) { values.wrappedValue.append("") }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AssistantOutcomeHistoryView: View {
    let store: MeetingLibraryStore
    let sessionID: UUID
    let updatedAt: Date
    @State private var history: [MeetingOutcomeVersion] = []

    var body: some View {
        VStack(alignment: .leading) {
            if !history.isEmpty {
                DisclosureGroup(L("Previous outcome versions")) {
                    ForEach(history) { version in
                        VStack(alignment: .leading, spacing: 5) {
                            if let date = version.savedAt {
                                Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                            }
                            Text(version.outcome.shareText).textSelection(.enabled)
                        }.padding(.vertical, 5)
                    }
                }.padding(20)
            }
        }
        .task(id: updatedAt) {
            let versions = try? await store.outcomeVersions(sessionID: sessionID)
            if !Task.isCancelled { history = (versions ?? []).filter { !$0.isCurrent } }
        }
    }
}

private struct RenameMeetingSheet: View {
    let library: MeetingLibraryController
    let sessionID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var error: String?
    @State private var saving = false

    init(library: MeetingLibraryController, sessionID: UUID, currentTitle: String) {
        self.library = library
        self.sessionID = sessionID
        _title = State(initialValue: currentTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Rename meeting")).font(.headline)
            TextField(L("Meeting title"), text: $title).textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save"), action: save).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360).disabled(saving).interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving else { return }
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { error = L("Enter a meeting title."); return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await library.renameSession(sessionID, title: value)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// "Last time" on the home screen. Observes assistant data on its own.
struct AssistantLastOutcome: View {
    @ObservedObject var assistant: AssistantDataStore
    var invitation: URL?
    var series: String?
    var before: Date

    var body: some View {
        if let outcome = assistant.latestOutcome(invitation: invitation, series: series, before: before) {
            LastTimeView(outcome: outcome, visibleTasks: outcome.tasks.filter(assistant.isTaskOperational))
        }
    }
}

struct LastTimeView: View {
    let outcome: MeetingOutcome
    let visibleTasks: [MeetingOutcomeTask]
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("Last time: %@", MeetingOutcomePrompt.displayText(outcome.summary))).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            let pending = visibleTasks.filter { !$0.done }
            if !pending.isEmpty {
                Text(L("Open tasks: %ld of %ld", pending.count, visibleTasks.count)).font(.caption2).foregroundStyle(.orange)
            }
        }.accessibilityElement(children: .combine)
    }
}
