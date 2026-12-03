import Combine
import ConferenceCore
import EventKit
import Foundation

enum CalendarAutomaticJoinMode: String, CaseIterable {
    case off, whenOpening, scheduled
    var title: String {
        switch self {
        case .off: return L("Off")
        case .whenOpening: return L("When I open the app")
        case .scheduled: return L("At scheduled time on this Mac")
        }
    }
}

@MainActor
final class CalendarMeetingStore: ObservableObject {
    nonisolated static var isMacPlatform: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
    @Published private(set) var enabled: Bool {
        didSet { timelineRevision &+= 1 }
    }
    @Published private(set) var automaticJoin: Bool
    @Published private(set) var automaticJoinMode: CalendarAutomaticJoinMode
    @Published private(set) var keepInMenuBar: Bool
    @Published private(set) var automaticJoinPausedUntil: Date?
    @Published private(set) var selected: Set<String> {
        didSet { timelineRevision &+= 1 }
    }
    @Published private(set) var calendars: [MeetingCalendar] = []
    @Published private(set) var meetings: [CalendarMeeting] = [] {
        didSet {
            rebuildUpcomingCache()
            timelineRevision &+= 1
        }
    }
    @Published private(set) var extraRangeMeetings: [CalendarMeeting] = [] {
        didSet { timelineRevision &+= 1 }
    }
    @Published private(set) var syncedRemoteMeetings: [CalendarMeeting] = []
    @Published private(set) var access: CalendarAccess = .notDetermined {
        didSet { timelineRevision &+= 1 }
    }
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var now = Date() {
        didSet { rebuildUpcomingCache() }
    }
    private(set) var timelineRevision: UInt64 = 0
    private var cachedAllTimelineMeetings: (revision: UInt64, items: [CalendarMeeting])?
    private var cachedUpcoming: [CalendarMeeting] = []
    private var cachedUpcomingByIdentity: [MeetingRoomIdentity: CalendarMeeting] = [:]
    @Published private(set) var countdown: Int?
    @Published private(set) var joiningMeeting: CalendarMeeting?
    @Published var choosingMeeting: CalendarMeeting? {
        didSet { if choosingMeeting != nil { cancelAutomaticJoin(suppress: true) } }
    }
    var currentTime: Date { clock() }
    var knownOrigins: () -> Set<String> = { [] }
    var aliases: () -> [String: URL] = { [:] }
    var invitationNormalizer: (URL) -> URL? = { (try? JoinTarget.parse($0.absoluteString))?.invitationURL }
    var knownEngine: (URL) -> MeetingEngineKind? = { _ in nil }
    var canAutomaticallyJoin: (CalendarMeeting) -> Bool = { _ in false }
    var automaticJoinOverride: ((CalendarMeeting) -> Bool?)?
    var onAutomaticJoin: (CalendarMeeting) -> Void = { _ in }
    var onScheduledJoin: (CalendarMeeting) -> Void = { _ in }
    var onScheduledActivity: (Date?) -> Void = { _ in }
    var onScheduledInvalidation: () -> Void = {}
    var schedulingIsAvailable: () -> Bool = { true }
    var hasVisibleWindow: () -> Bool = { false }
    var onLocalScheduleSnapshot: (([CalendarMeeting], [String: URL], [String: Date], Set<String>) -> Void)?
    var onLocalOccurrenceStateChanged: ((String) -> Void)?
    @Published var showingMacSettings = false {
        didSet { if showingMacSettings { cancelAutomaticJoin(suppress: true) } }
    }
    var supportsScheduledJoining: Bool { isMac }
    let reminders: CalendarReminderCoordinator
    private let preferences: UserDefaults
    private let storage: any RoomHistoryStorage
    private let reader: any CalendarReading
    private let detector: MeetingEngineDetector
    private var task: Task<Void, Never>?
    private var boundaryTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var revision = UUID()
    private var completedRevision: UUID?
    private var foreground = false
    private var automaticEntry = false
    private let isMac: Bool
    private var schedulingAvailable = false
    private var armedAfter = Date()
    private var admissionRevision = UUID()
    private var scheduledTransportPreparing = false
    private var scheduledUIBlocked = false
    private var resolvedEndpoints: [URL: URL] = [:]
    private var localMeetings: [CalendarMeeting] = []
    private var loadedMonthKeys: Set<String> = []
    private var extraRangeMonths: [String: Date] = [:]
    private var extraRangeMonthOrder: [String] = []
    private var remoteOccurrences: [SyncedCalendarOccurrence] = []
    private var remoteDeletedOccurrences: [SyncedCalendarOccurrence] = []
    private var lastLocalDeviceID: String = ""
    private var previousLocalInvitations: [String: URL] = [:]
    private var locallyChangedInviteKeys: Set<String> = []
    private var seenRemoteInviteVersions: [String: SyncVersion] = [:]
    private let clock: () -> Date
    private let countdownInterval: Duration
    private var observer: NSObjectProtocol?
    private struct LocalState: Codable {
        var bindings: [String: URL] = [:]
        var suppressed: [String: Date] = [:]
        var visits: [String: Visit] = [:]
    }
    private struct Visit: Codable { let title: String; let start: Date; let end: Date }
    private var state: LocalState

    init(reader: any CalendarReading = AppleCalendarReader(), detector: MeetingEngineDetector,
         preferences: UserDefaults = .standard,
         storage: any RoomHistoryStorage = KeychainRoomHistoryStorage(service: "dev.vsmirn0v.conferenceguest.calendar"),
         reminders: CalendarReminderCoordinator? = nil,
         isMac: Bool = CalendarMeetingStore.isMacPlatform,
         clock: @escaping () -> Date = Date.init, countdownInterval: Duration = .seconds(1)) {
        self.reader = reader; self.detector = detector; self.preferences = preferences; self.storage = storage
        self.isMac = isMac; self.clock = clock; self.countdownInterval = countdownInterval
        self.now = clock()
        self.reminders = reminders ?? (preferences === UserDefaults.standard ? CalendarReminderBroker.shared.sharedCoordinator : CalendarReminderCoordinator(preferences: preferences))
        enabled = preferences.bool(forKey: "calendarMeetings.enabled")
        let savedMode = preferences.string(forKey: "calendarMeetings.automaticJoinMode").flatMap(CalendarAutomaticJoinMode.init(rawValue:))
        let mode = savedMode ?? (preferences.bool(forKey: "calendarMeetings.automaticJoin") ? .whenOpening : .off)
        let availableMode = mode == .scheduled && !isMac ? CalendarAutomaticJoinMode.off : mode
        automaticJoinMode = availableMode
        automaticJoin = availableMode != .off
        keepInMenuBar = isMac && (preferences.bool(forKey: "calendarMeetings.keepInMenuBar") || availableMode == .scheduled)
        automaticJoinPausedUntil = preferences.object(forKey: "calendarMeetings.pausedUntil") as? Date
        armedAfter = clock()
        selected = Set(preferences.stringArray(forKey: "calendarMeetings.selected") ?? [])
        state = storage.read().flatMap { try? JSONDecoder().decode(LocalState.self, from: $0) } ?? .init()
        self.reminders.onNeedsSnapshot = { [weak self] in self?.refresh() }
        self.reminders.onEditing = { [weak self] in self?.cancelAutomaticJoin(suppress: true) }
        self.reminders.beforeOpen = { [weak self] in await self?.refreshForReminder() ?? false }
        self.reminders.onSkip = { [weak self] eventID in
            guard let self, let meeting = self.meetings.first(where: { $0.id == eventID }) else { return }
            self.suppressAutomaticJoin(for: meeting)
        }
        self.reminders.onOccurrenceStateChanged = { [weak self] eventID in
            guard let self, let meeting = self.meetings.first(where: { $0.id == eventID }) else { return }
            self.onLocalOccurrenceStateChanged?(meeting.occurrenceSyncKey)
        }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.calendarDidChange() }
        }
    }
    deinit {
        task?.cancel(); boundaryTask?.cancel(); countdownTask?.cancel(); notificationTask?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func setEnabled(_ value: Bool) {
        invalidateScheduledAdmission()
        enabled = value; preferences.set(value, forKey: "calendarMeetings.enabled")
        if !value {
            revision = UUID(); task?.cancel(); task = nil; loading = false
            boundaryTask?.cancel(); cancelAutomaticJoin(); localMeetings = []; calendars = []
            extraRangeMeetings = []; loadedMonthKeys.removeAll()
            extraRangeMonths.removeAll(); extraRangeMonthOrder.removeAll()
            rebuildMeetings()
            state.visits = [:]; persist()
            updateReminders()
            onLocalScheduleSnapshot?([], state.bindings, state.suppressed, [])
        } else { armedAfter = clock(); refresh(requestPermission: true) }
    }
    func setAutomaticJoin(_ value: Bool) {
        setAutomaticJoinMode(value ? .whenOpening : .off)
    }
    func setAutomaticJoinMode(_ value: CalendarAutomaticJoinMode) {
        guard value != .scheduled || isMac else { return }
        automaticJoinMode = value; automaticJoin = value != .off
        preferences.set(value.rawValue, forKey: "calendarMeetings.automaticJoinMode")
        preferences.set(value == .whenOpening, forKey: "calendarMeetings.automaticJoin")
        if value == .scheduled { setKeepInMenuBar(true) }
        invalidateScheduledAdmission(); cancelAutomaticJoin(); automaticEntry = false; armedAfter = clock()
        scheduleBoundary()
    }
    func setKeepInMenuBar(_ value: Bool) {
        keepInMenuBar = value || automaticJoinMode == .scheduled
        preferences.set(keepInMenuBar, forKey: "calendarMeetings.keepInMenuBar")
    }
    func pauseScheduledJoiningToday() {
        invalidateScheduledAdmission()
        automaticJoinPausedUntil = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: clock()))
        preferences.set(automaticJoinPausedUntil, forKey: "calendarMeetings.pausedUntil")
        cancelAutomaticJoin(); scheduleBoundary()
    }
    func resumeScheduledJoining() {
        automaticJoinPausedUntil = nil; preferences.removeObject(forKey: "calendarMeetings.pausedUntil")
        armedAfter = clock(); scheduleBoundary()
    }
    /// Focus and window visibility never determine whether this Mac may run a schedule.
    func setSchedulingAvailable(_ available: Bool, resetEligibility: Bool = false) {
        guard isMac else { return }
        if schedulingAvailable != available || resetEligibility {
            invalidateScheduledAdmission(); schedulingAvailable = available; armedAfter = clock(); cancelAutomaticJoin()
            if available { refresh() } else { boundaryTask?.cancel(); onScheduledActivity(nil) }
        }
    }
    var scheduledJoiningEnabled: Bool {
        isMac && enabled && (automaticJoinMode == .scheduled || hasPerMeetingAutoJoinCandidate) &&
            (automaticJoinPausedUntil.map { $0 <= clock() } ?? true)
    }

    private func allowsAutomaticJoin(_ meeting: CalendarMeeting, scheduled: Bool) -> Bool {
        if let override = automaticJoinOverride?(meeting) {
            return override
        }
        return scheduled ? automaticJoinMode == .scheduled : automaticJoinMode == .whenOpening
    }

    private var hasPerMeetingAutoJoinCandidate: Bool {
        guard let override = automaticJoinOverride else { return false }
        let current = clock()
        return meetings.contains {
            !$0.allDay && !$0.tentative && $0.hasResolvedInvitation && $0.end > current &&
                override($0) == true
        }
    }

    func refreshAutoJoinSchedule() {
        if let active = joiningMeeting {
            let scheduled = scheduledJoiningEnabled && schedulingAvailable &&
                automaticCandidate(at: clock(), scheduled: true)?.id == active.id
            let opening = automaticJoinAllowed(scheduled: false) && allowsAutomaticJoin(active, scheduled: false)
            if !scheduled && !opening {
                cancelAutomaticJoin()
            }
        }
        scheduleBoundary()
        if scheduledJoiningEnabled && schedulingAvailable {
            considerAutomaticJoin()
        }
    }
    func setScheduledUIBlocked(_ blocked: Bool) {
        guard isMac, scheduledUIBlocked != blocked else { return }
        scheduledUIBlocked = blocked
        if blocked { invalidateScheduledAdmission(); cancelAutomaticJoin(suppress: true) }
    }
    /// Manual Join remains useful after an event starts or automatic attendance is skipped.
    var suggestedMenuMeeting: CalendarMeeting? {
        let current = clock()
        return meetings.filter { $0.hasResolvedInvitation && !$0.allDay && !$0.tentative && $0.end > current }
            .min { ($0.start, $0.id) < ($1.start, $1.id) }
    }
    func automaticJoinSuppressed(_ meeting: CalendarMeeting) -> Bool {
        state.suppressed[meeting.id] != nil || reminders.skipped(meeting)
    }
    func pauseAutomaticJoin() {
        automaticEntry = false; cancelAutomaticJoin()
    }
    func select(_ id: String, included: Bool) {
        invalidateScheduledAdmission()
        if included { selected.insert(id) } else { selected.remove(id) }
        localMeetings.removeAll { !selected.contains($0.calendarID) }
        rebuildMeetings()
        preferences.set(selected.sorted(), forKey: "calendarMeetings.selected")
        state.visits = [:]; persist(); cancelAutomaticJoin(); armedAfter = clock(); refresh()
        updateReminders()
    }
    private func handleReminderOccurrenceStateChanged(_ eventID: String) {
        if let meeting = meetings.first(where: { $0.id == eventID }) {
            onLocalOccurrenceStateChanged?(meeting.occurrenceSyncKey)
        }
    }
    func foregrounded(allowAutomaticJoin: Bool) {
        foreground = true; automaticEntry = allowAutomaticJoin
        reminders.foregrounded()
        if (automaticJoinMode == .scheduled || hasPerMeetingAutoJoinCandidate), joiningMeeting != nil { return }
        refresh(refreshSources: true)
    }
    func backgrounded() {
        foreground = false; automaticEntry = false
        if (automaticJoinMode == .scheduled || hasPerMeetingAutoJoinCandidate) && schedulingAvailable {
            if joiningMeeting == nil { scheduleBoundary() }
            return
        }
        if hasVisibleWindow() {
            cancelAutomaticJoin()
            return
        }
        task?.cancel(); revision = UUID(); loading = false
        boundaryTask?.cancel(); notificationTask?.cancel(); cancelAutomaticJoin()
    }
    func calendarDidChange() {
        guard enabled, foreground || hasVisibleWindow() || reminders.enabled || scheduledJoiningEnabled && schedulingAvailable else { return }
        invalidateScheduledAdmission()
        cancelAutomaticJoin()
        notificationTask?.cancel()
        notificationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.notificationTask = nil; self?.refresh()
        }
    }
    func refresh(requestPermission: Bool = false, refreshSources: Bool = false) {
        guard enabled else { return }
        task?.cancel(); cancelAutomaticJoin(preservingActivity: scheduledTransportPreparing || preparingScheduledMeeting != nil)
        if let meeting = preparingScheduledMeeting { onScheduledActivity(meeting.start.addingTimeInterval(15)) }
        let token = UUID(); revision = token; loading = true; error = nil
        task = Task { [weak self] in
            guard let self else { return }
            do {
                var authorization = await reader.access()
                if requestPermission, authorization == .notDetermined {
                    _ = try await reader.requestAccess(); authorization = await reader.access()
                }
                guard !Task.isCancelled, revision == token else { return }
                access = authorization
                guard authorization == .allowed else {
                    localMeetings = []; calendars = []; loading = false
                    extraRangeMeetings = []; loadedMonthKeys.removeAll()
                    rebuildMeetings(); state.visits = [:]; persist(); updateReminders()
                    onLocalScheduleSnapshot?([], state.bindings, state.suppressed, [])
                    return
                }
                if refreshSources {
                    await reader.refreshSources()
                    guard !Task.isCancelled, revision == token else { return }
                }
                let snapshot = await reader.read(selected: selected, now: clock(), knownOrigins: knownOrigins(), aliases: aliases())
                guard !Task.isCancelled, revision == token else { return }
                calendars = snapshot.calendars
                // Removed calendars and new accounts never silently widen selection.
                let available = Set(calendars.map(\.id))
                selected.formIntersection(available)
                if localMeetings.contains(where: { !selected.contains($0.calendarID) }) {
                    localMeetings.removeAll { !selected.contains($0.calendarID) }
                }
                preferences.set(selected.sorted(), forKey: "calendarMeetings.selected")
                let incoming = snapshot.meetings.filter { selected.contains($0.calendarID) }
                let resolved = await resolveInvitations(incoming)
                guard !Task.isCancelled, revision == token else { return }
                // Deduplicate identical copies without collapsing different events in one room.
                now = clock()
                var seen: Set<CalendarCopy> = []
                let deduplicated = resolved.filter { seen.insert(CalendarCopy($0)).inserted }
                for meeting in deduplicated {
                    guard meeting.hasResolvedInvitation, let inv = meeting.invitation else { continue }
                    let key = meeting.occurrenceSyncKey
                    if let prev = previousLocalInvitations[key], prev != inv {
                        locallyChangedInviteKeys.insert(key)
                    }
                    previousLocalInvitations[key] = inv
                }
                localMeetings = deduplicated
                extraRangeMeetings = []
                loadedMonthKeys.removeAll()
                rebuildMeetings()
                loading = false; task = nil
                let retained = state.suppressed.filter { $0.value > now }
                if retained != state.suppressed { state.suppressed = retained; persist() }
                completedRevision = token
                updateReminders(); scheduleBoundary(); considerAutomaticJoin()
                onLocalScheduleSnapshot?(localMeetings, state.bindings, state.suppressed, selected)
                let rememberedMonths = Array(extraRangeMonths.values)
                for monthDate in rememberedMonths {
                    loadMonthIfNeeded(containing: monthDate)
                }
            } catch {
                guard !Task.isCancelled, revision == token else { return }
                self.error = L("Calendar access could not be completed. Try again."); loading = false
            }
        }
    }
    private var hasAppliedRemoteSchedule = false

    private struct FingerprintSlotKey: Hashable {
        let allDay: Bool
        let startMinute: Int64
        let endMinute: Int64

        init(_ fp: CalendarOccurrenceSemanticFingerprint) {
            self.allDay = fp.allDay
            self.startMinute = fp.startMinute
            self.endMinute = fp.endMinute
        }
    }

    func applyRemoteSchedule(
        _ occurrences: [SyncedCalendarOccurrence],
        deletedOccurrences: [SyncedCalendarOccurrence] = [],
        localDeviceID: String
    ) {
        if hasAppliedRemoteSchedule,
           lastLocalDeviceID == localDeviceID,
           remoteOccurrences == occurrences,
           remoteDeletedOccurrences == deletedOccurrences {
            return
        }
        hasAppliedRemoteSchedule = true
        lastLocalDeviceID = localDeviceID
        var localBySlot: [FingerprintSlotKey: [(localKey: String, fp: CalendarOccurrenceSemanticFingerprint)]] = [:]
        if !localMeetings.isEmpty {
            localBySlot.reserveCapacity(localMeetings.count)
            for local in localMeetings {
                let fp = local.semanticFingerprint
                localBySlot[FingerprintSlotKey(fp), default: []].append((local.occurrenceSyncKey, fp))
            }
        }
        for occ in occurrences where !occ.isDeleted.value {
            let remoteKey = occ.occurrenceKey
            let remoteInvite = occ.boundInvitation?.value ?? occ.invitation
            let prevVer = seenRemoteInviteVersions[remoteKey]
            let hasNewerOtherDeviceVer: Bool
            if let ver = occ.invitationVersion {
                hasNewerOtherDeviceVer = ver.device != localDeviceID && (prevVer == nil || ver > prevVer!)
                if prevVer == nil || ver > prevVer! {
                    seenRemoteInviteVersions[remoteKey] = ver
                }
            } else {
                hasNewerOtherDeviceVer = false
            }
            if let localInv = previousLocalInvitations[remoteKey], localInv == remoteInvite {
                locallyChangedInviteKeys.remove(remoteKey)
            }
            if hasNewerOtherDeviceVer {
                locallyChangedInviteKeys.remove(remoteKey)
            }
            if !localBySlot.isEmpty {
                let occFP = occ.semanticFingerprint
                let slot = FingerprintSlotKey(occFP)
                if let bucket = localBySlot[slot] {
                    let hasSameLocalDevice = !localDeviceID.isEmpty && occ.sourceDevices[localDeviceID] != nil
                    for entry in bucket where entry.localKey != remoteKey &&
                        (occFP.matches(entry.fp) ||
                         (hasSameLocalDevice && occFP.matchesScheduleSlot(entry.fp))) {
                        if previousLocalInvitations[entry.localKey] == remoteInvite || hasNewerOtherDeviceVer {
                            locallyChangedInviteKeys.remove(entry.localKey)
                        }
                    }
                }
            }
        }
        remoteOccurrences = occurrences
        remoteDeletedOccurrences = deletedOccurrences
        rebuildMeetings()
        reminders.applyRemoteOccurrenceStates(occurrences, to: meetings, localDeviceID: localDeviceID)
        updateReminders()
        scheduleBoundary()
        considerAutomaticJoin()
    }
    private func linksMatch(_ links: [URL], invitation: URL, engine: MeetingEngineKind?) -> Bool {
        let targetIdentity = MeetingRoomIdentity(invitation, engine: engine)
        let normalizedFallback = invitationNormalizer(invitation) ?? invitation
        return links.contains { link in
            let normalizedLink = invitationNormalizer(link) ?? link
            if normalizedLink == normalizedFallback || link == invitation {
                return true
            }
            if let targetIdentity,
               let linkIdentity = MeetingRoomIdentity(normalizedLink, engine: engine),
               linkIdentity == targetIdentity {
                return true
            }
            return false
        }
    }
    private func rebuildMeetings() {
        var deletedBySlot: [FingerprintSlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
        for dead in remoteDeletedOccurrences where dead.isDeleted.value &&
            (dead.isDeleted.version.device != lastLocalDeviceID || lastLocalDeviceID.isEmpty) {
            let fp = dead.semanticFingerprint
            deletedBySlot[FingerprintSlotKey(fp), default: []].append(fp)
        }
        var visibleLocalWithFP: [(item: CalendarMeeting, fp: CalendarOccurrenceSemanticFingerprint)] = []
        visibleLocalWithFP.reserveCapacity(localMeetings.count)
        for item in localMeetings {
            let fp = item.semanticFingerprint
            let slot = FingerprintSlotKey(fp)
            if deletedBySlot[slot]?.contains(where: { $0.matches(fp) }) == true {
                continue
            }
            visibleLocalWithFP.append((item, fp))
        }
        let localKeys = Set(visibleLocalWithFP.map(\.item.occurrenceSyncKey))
        var localFingerprintsBySlot: [FingerprintSlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
        localFingerprintsBySlot.reserveCapacity(visibleLocalWithFP.count)
        for entry in visibleLocalWithFP {
            localFingerprintsBySlot[FingerprintSlotKey(entry.fp), default: []].append(entry.fp)
        }
        var activeRemoteBySlot: [FingerprintSlotKey: [(occ: SyncedCalendarOccurrence, fp: CalendarOccurrenceSemanticFingerprint)]] = [:]
        for occ in remoteOccurrences where !occ.isDeleted.value {
            let fp = occ.semanticFingerprint
            activeRemoteBySlot[FingerprintSlotKey(fp), default: []].append((occ, fp))
        }
        let remoteByKey = Dictionary(
            remoteOccurrences.map { ($0.occurrenceKey, $0) },
            uniquingKeysWith: { lhs, rhs in lhs.merging(rhs) }
        )
        var matchedRemoteKeys: Set<String> = []
        let enrichedLocal = visibleLocalWithFP.map { entry -> CalendarMeeting in
            let item = entry.item
            let itemFP = entry.fp
            var updated = item
            let directRemote = remoteByKey[item.occurrenceSyncKey].flatMap { $0.isDeleted.value ? nil : $0 }
            let matchedRemote: SyncedCalendarOccurrence?
            if let directRemote {
                matchedRemote = directRemote
            } else {
                let slotCandidates = activeRemoteBySlot[FingerprintSlotKey(itemFP)] ?? []
                if let fpMatch = slotCandidates.first(where: { $0.fp.matches(itemFP) })?.occ {
                    matchedRemote = fpMatch
                } else if !lastLocalDeviceID.isEmpty {
                    let slotMatches = slotCandidates.filter {
                        !matchedRemoteKeys.contains($0.occ.occurrenceKey) &&
                            $0.occ.sourceDevices[lastLocalDeviceID] != nil &&
                            $0.fp.matchesScheduleSlot(itemFP)
                    }
                    matchedRemote = slotMatches.count == 1 ? slotMatches.first?.occ : nil
                } else {
                    matchedRemote = nil
                }
            }
            if let matchedRemote {
                matchedRemoteKeys.insert(matchedRemote.occurrenceKey)
            }
            let hasLocalBinding = state.bindings[item.id] != nil || state.bindings[item.seriesID] != nil
            let remoteBound = matchedRemote?.boundInvitation?.value
            let remoteFallback = (matchedRemote?.engine != nil && matchedRemote?.requiresChoice == false)
                ? matchedRemote?.invitation
                : nil
            let remoteEndpoint = matchedRemote?.endpoint.flatMap(URL.init(string:))

            if updated.invitation == nil {
                if let bound = remoteBound {
                    updated.invitation = bound
                    updated.engine = updated.engine ?? matchedRemote?.engine
                    updated.endpoint = updated.endpoint ?? remoteEndpoint
                    updated.requiresChoice = false
                } else if let fallback = remoteFallback,
                          item.links.isEmpty || linksMatch(item.links, invitation: fallback, engine: matchedRemote?.engine) {
                    updated.invitation = fallback
                    updated.engine = updated.engine ?? matchedRemote?.engine
                    updated.endpoint = updated.endpoint ?? remoteEndpoint
                    updated.requiresChoice = false
                }
            } else if !hasLocalBinding {
                if let remoteBound, remoteBound != updated.invitation {
                    updated.invitation = remoteBound
                    updated.engine = matchedRemote?.engine ?? updated.engine
                    updated.endpoint = remoteEndpoint
                    updated.requiresChoice = false
                } else if let matchedRemote,
                          let remoteInvite = remoteFallback,
                          let remoteEngine = matchedRemote.engine,
                          let remoteVersion = matchedRemote.invitationVersion,
                          remoteVersion.device != lastLocalDeviceID,
                          remoteInvite != updated.invitation,
                          !locallyChangedInviteKeys.contains(item.occurrenceSyncKey) {
                    updated.invitation = remoteInvite
                    updated.engine = remoteEngine
                    updated.endpoint = remoteEndpoint
                    updated.requiresChoice = false
                } else if updated.endpoint == nil, let remoteEndpoint, remoteFallback == updated.invitation {
                    updated.endpoint = remoteEndpoint
                }
            }
            return updated
        }
        var seenRemoteFingerprintsBySlot: [FingerprintSlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
        let remoteOnly: [CalendarMeeting] = remoteOccurrences.compactMap { occ in
            guard !localKeys.contains(occ.occurrenceKey),
                  !matchedRemoteKeys.contains(occ.occurrenceKey),
                  !occ.isDeleted.value,
                  occ.sourceDevices.keys.contains(where: { $0 != lastLocalDeviceID }) || lastLocalDeviceID.isEmpty else {
                return nil
            }
            let fp = occ.semanticFingerprint
            let slot = FingerprintSlotKey(fp)
            guard localFingerprintsBySlot[slot]?.contains(where: { $0.matches(fp) }) != true,
                  seenRemoteFingerprintsBySlot[slot]?.contains(where: { $0.matches(fp) }) != true else {
                return nil
            }
            seenRemoteFingerprintsBySlot[slot, default: []].append(fp)
            let resolvedURL = occ.boundInvitation?.value ?? occ.invitation
            let links = occ.links.isEmpty ? (resolvedURL.map { [$0] } ?? []) : occ.links
            var meeting = CalendarMeeting(
                id: "remote|" + occ.occurrenceKey,
                seriesID: occ.seriesKey,
                calendarID: "remote",
                calendarTitle: occ.calendarTitle,
                title: occ.title,
                start: occ.start,
                end: occ.end,
                allDay: occ.allDay,
                tentative: occ.tentative,
                links: links,
                endpoint: occ.endpoint.flatMap(URL.init(string:)),
                externalSeriesID: occ.seriesKey,
                isRemoteSynced: true,
                originalOccurrenceStart: occ.originalOccurrenceStart
            )
            meeting.invitation = resolvedURL
            meeting.engine = occ.engine
            meeting.requiresChoice = occ.requiresChoice && resolvedURL == nil
            return meeting
        }
        syncedRemoteMeetings = remoteOnly
        meetings = (enrichedLocal + remoteOnly).sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
    }
    private func updateReminders() {
        let hasLocal = enabled && access == .allowed && !selected.isEmpty
        reminders.update(meetings: meetings, available: hasLocal || !syncedRemoteMeetings.isEmpty)
    }
    private func refreshForReminder() async -> Bool {
        if !enabled && !syncedRemoteMeetings.isEmpty { return true }
        automaticEntry = false; cancelAutomaticJoin(); refresh()
        for _ in 0..<2 {
            let token = revision
            await task?.value
            if revision != token { continue }
            if !syncedRemoteMeetings.isEmpty && access != .allowed { return true }
            return completedRevision == token && enabled && access == .allowed && !loading && error == nil
        }
        return false
    }
    private struct CalendarCopy: Hashable {
        let title: String; let start: Date; let end: Date; let links: [URL]
        init(_ meeting: CalendarMeeting) {
            title = meeting.title; start = meeting.start; end = meeting.end
            links = (meeting.invitation.map { [$0] } ?? meeting.links).sorted { $0.absoluteString < $1.absoluteString }
        }
    }
    private func probeKey(_ url: URL) -> URL {
        if (try? TrueConfTarget.parse(url.absoluteString)) != nil { return url }
        if (try? JamTarget.parseCompatibleInvitation(url.absoluteString)) != nil { return url }
        if let jitsi = try? JitsiTarget.parse(url.absoluteString), !jitsi.basePath.isEmpty {
            return jitsi.configBaseURL
        }
        return (try? JoinTarget.parse(url.absoluteString))?.originURL ?? url
    }
    private func probe(_ invitations: [URL]) async -> [URL: MeetingEngineDetection] {
        var unique: [URL: URL] = [:]
        var orderedKeys: [URL] = []
        for url in invitations {
            let key = probeKey(url)
            if unique[key] == nil {
                unique[key] = url
                orderedKeys.append(key)
            }
        }
        let requests = orderedKeys.prefix(64).compactMap { key in unique[key].map { (key, $0) } }
        let detector = self.detector
        return await withTaskGroup(of: (URL, MeetingEngineDetection).self) { group in
            var iterator = requests.makeIterator()
            func add(_ entry: (URL, URL)) {
                group.addTask { (entry.0, (try? await detector.detect(entry.1)) ?? .unknown) }
            }
            for _ in 0..<8 { if let entry = iterator.next() { add(entry) } }
            var result: [URL: MeetingEngineDetection] = [:]
            while let entry = await group.next() {
                result[entry.0] = entry.1
                if !Task.isCancelled, let next = iterator.next() { add(next) }
            }
            return result
        }
    }

    private func rebuildUpcomingCache() {
        let filtered = meetings.filter { $0.end > now && $0.hasResolvedInvitation }
        cachedUpcoming = filtered
        var byIdentity: [MeetingRoomIdentity: CalendarMeeting] = Dictionary(minimumCapacity: filtered.count)
        for candidate in filtered {
            if let identity = candidate.roomIdentity, byIdentity[identity] == nil {
                byIdentity[identity] = candidate
            }
        }
        cachedUpcomingByIdentity = byIdentity
    }

    var upcoming: [CalendarMeeting] { cachedUpcoming }
    var next: CalendarMeeting? {
        let timely = upcoming.filter { $0.isTimely(now) }
        return timely.count == 1 ? timely[0] : nil
    }
    var allTimelineMeetings: [CalendarMeeting] {
        if let cached = cachedAllTimelineMeetings, cached.revision == timelineRevision {
            return cached.items
        }
        var byID: [String: CalendarMeeting] = [:]
        for item in extraRangeMeetings where enabled && access == .allowed && selected.contains(item.calendarID) {
            byID[item.id] = item
        }
        for item in meetings {
            byID[item.id] = item
        }
        let result = byID.values.sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
        cachedAllTimelineMeetings = (timelineRevision, result)
        return result
    }
    private func rememberExtraRangeMonth(key: String, start: Date) {
        extraRangeMonths[key] = start
        extraRangeMonthOrder.removeAll { $0 == key }
        extraRangeMonthOrder.append(key)
        while extraRangeMonthOrder.count > 6 {
            let evicted = extraRangeMonthOrder.removeFirst()
            extraRangeMonths.removeValue(forKey: evicted)
        }
    }
    func loadMonthIfNeeded(containing date: Date, calendar: Calendar = .current) {
        guard enabled, access == .allowed, !selected.isEmpty else { return }
        guard let monthInterval = calendar.dateInterval(of: .month, for: date) else { return }
        let currentNow = clock()
        if let defaultStart = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: currentNow)),
           let defaultEnd = calendar.date(byAdding: .day, value: 29, to: calendar.startOfDay(for: currentNow)),
           monthInterval.start >= defaultStart && monthInterval.end <= defaultEnd {
            return
        }
        let comps = calendar.dateComponents([.year, .month], from: monthInterval.start)
        let key = "\(comps.year ?? 0)-\(comps.month ?? 0)"
        rememberExtraRangeMonth(key: key, start: monthInterval.start)
        guard loadedMonthKeys.insert(key).inserted else { return }
        let token = revision
        let selectedIDs = selected
        let origins = knownOrigins()
        let currentAliases = aliases()
        Task { [weak self] in
            guard let self else { return }
            let raw = await reader.readRange(selected: selectedIDs, interval: monthInterval, knownOrigins: origins, aliases: currentAliases)
            guard !Task.isCancelled, revision == token, enabled, access == .allowed else {
                if revision == token { loadedMonthKeys.remove(key) }
                return
            }
            let resolved = await resolveInvitations(raw)
            guard !Task.isCancelled, revision == token, enabled, access == .allowed else {
                if revision == token { loadedMonthKeys.remove(key) }
                return
            }
            var seen: Set<CalendarCopy> = Set(localMeetings.map(CalendarCopy.init))
            var byID = Dictionary(extraRangeMeetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for item in resolved where seen.insert(CalendarCopy(item)).inserted {
                byID[item.id] = item
            }
            extraRangeMeetings = byID.values.sorted { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
        }
    }
    func handleCreatedCalendarEvent(calendarID: String, eventStart: Date? = nil, calendar: Calendar = .current) {
        invalidateScheduledAdmission()
        if !enabled {
            enabled = true
            preferences.set(true, forKey: "calendarMeetings.enabled")
        }
        if !calendarID.isEmpty && !selected.contains(calendarID) {
            selected.insert(calendarID)
            preferences.set(selected.sorted(), forKey: "calendarMeetings.selected")
        }
        loadedMonthKeys.removeAll()
        extraRangeMeetings = []
        if let eventStart,
           let monthInterval = calendar.dateInterval(of: .month, for: eventStart) {
            let currentNow = clock()
            if let defaultStart = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: currentNow)),
               let defaultEnd = calendar.date(byAdding: .day, value: 29, to: calendar.startOfDay(for: currentNow)),
               !(monthInterval.start >= defaultStart && monthInterval.end <= defaultEnd) {
                let comps = calendar.dateComponents([.year, .month], from: monthInterval.start)
                let key = "\(comps.year ?? 0)-\(comps.month ?? 0)"
                rememberExtraRangeMonth(key: key, start: monthInterval.start)
            }
        }
        cancelAutomaticJoin()
        armedAfter = clock()
        refresh(requestPermission: true)
    }
    private struct CandidateDeduplicationKey: Hashable {
        let identity: MeetingRoomIdentity
        let probeKey: URL
    }

    private func resolveInvitations(_ rawMeetings: [CalendarMeeting]) async -> [CalendarMeeting] {
        var incoming = rawMeetings
        let candidateGroups = incoming.map { meeting -> [[URL]] in
            if let bound = state.bindings[meeting.id] ?? state.bindings[meeting.seriesID] { return [[bound]] }
            var seen: Set<CandidateDeduplicationKey> = []
            return meeting.linkGroups.map { group in
                group.links.compactMap(invitationNormalizer).filter { url in
                    guard let identity = MeetingRoomIdentity(url) else { return false }
                    return seen.insert(CandidateDeduplicationKey(identity: identity, probeKey: probeKey(url))).inserted
                }
            }
        }
        let currentNow = clock()
        let prioritizedIndices = incoming.indices.sorted { lhs, rhs in
            let leftUpcoming = incoming[lhs].end > currentNow
            let rightUpcoming = incoming[rhs].end > currentNow
            if leftUpcoming != rightUpcoming { return leftUpcoming }
            if leftUpcoming {
                return (incoming[lhs].start, incoming[lhs].id) < (incoming[rhs].start, incoming[rhs].id)
            }
            return (incoming[lhs].start, incoming[lhs].id) > (incoming[rhs].start, incoming[rhs].id)
        }
        var prioritizedCandidates: [URL] = []
        for idx in prioritizedIndices {
            for group in candidateGroups[idx] {
                prioritizedCandidates.append(contentsOf: group)
            }
        }
        let proofs = await probe(prioritizedCandidates)
        guard !Task.isCancelled else { return incoming }
        for index in incoming.indices {
            for group in candidateGroups[index] {
                var unresolvedConflict = false
                let supported = group.compactMap { url -> (URL, MeetingEngineKind, URL?)? in
                    let key = self.probeKey(url)
                    let kind: MeetingEngineKind?
                    var endpoint: URL? = nil
                    switch proofs[key] ?? .unknown {
                    case .verified(.guest(let discoveredEndpoint)):
                        kind = .guest
                        endpoint = discoveredEndpoint
                        self.resolvedEndpoints[key] = discoveredEndpoint
                    case .verified(.community): kind = .community
                    case .verified(.telemost): kind = .telemost
                    case .verified(.trueconf): kind = .trueconf
                    case .verified(.jitsi): kind = .jitsi
                    case .ambiguous:
                        kind = self.knownEngine(url)
                        if kind == .guest { endpoint = self.resolvedEndpoints[key] }
                        unresolvedConflict = unresolvedConflict || kind == nil
                    case .unknown:
                        kind = self.knownEngine(url)
                        if kind == .guest { endpoint = self.resolvedEndpoints[key] }
                    }
                    return kind.map { (url, $0, endpoint) }
                }
                if unresolvedConflict || supported.count > 1 { incoming[index].requiresChoice = true; break }
                if let (url, kind, endpoint) = supported.first {
                    incoming[index].invitation = url
                    incoming[index].engine = kind
                    incoming[index].endpoint = endpoint
                    break
                }
            }
        }
        return incoming.filter { !$0.allDay || $0.hasResolvedInvitation || $0.requiresChoice }
    }
    func bind(_ meeting: CalendarMeeting, to url: URL, series: Bool) {
        guard let url = invitationNormalizer(url) else { return }
        state.bindings[series ? meeting.seriesID : meeting.id] = url
        if series { state.bindings.removeValue(forKey: meeting.id) }
        persist(); choosingMeeting = nil; refresh()
        onLocalScheduleSnapshot?(localMeetings, state.bindings, state.suppressed, (enabled && access == .allowed) ? selected : [])
    }
    func forgetBindings() { state.bindings = [:]; persist(); refresh() }
    private func upcomingMeeting(matching invitation: URL, engine: MeetingEngineKind?) -> CalendarMeeting? {
        if let engine, let identity = MeetingRoomIdentity(invitation, engine: engine) {
            return cachedUpcomingByIdentity[identity]
        }
        return meeting(matching: invitation, engine: engine, in: cachedUpcoming)
    }
    private func meeting(matching invitation: URL, engine: MeetingEngineKind?, in candidates: [CalendarMeeting]) -> CalendarMeeting? {
        candidates.first { candidate in
            candidate.hasResolvedInvitation &&
                MeetingRoomIdentity(invitation, engine: engine ?? candidate.engine) == candidate.roomIdentity
        }
    }
    func subtitle(for room: RecentRoom) -> String? {
        guard (enabled && access == .allowed) || !syncedRemoteMeetings.isEmpty else { return nil }
        if let meeting = upcomingMeeting(matching: room.joinURL, engine: room.engine) {
            return CalendarMeetingPresentation.subtitle(meeting, at: now, roomTitle: room.displayTitle)
        }
        if let visit = state.visits[room.id] {
            return L("Scheduled: %@ · %@", visit.start.formatted(date: .abbreviated, time: .shortened), visit.title)
        }
        return nil
    }
    func timing(for room: RecentRoom) -> String? {
        guard (enabled && access == .allowed) || !syncedRemoteMeetings.isEmpty else { return nil }
        if let meeting = upcomingMeeting(matching: room.joinURL, engine: room.engine) {
            return CalendarMeetingPresentation.timeRange(meeting)
        }
        return state.visits[room.id].map { $0.start.formatted(date: .abbreviated, time: .shortened) }
    }
    func noteJoined(_ room: RecentRoom, invitation: URL) {
        guard let meeting = meeting(matching: invitation, engine: room.engine,
                                    in: meetings.filter { $0.isScheduledNow(Date()) }) else { return }
        state.visits[room.id] = Visit(title: meeting.title, start: meeting.start, end: meeting.end)
        state.suppressed[meeting.id] = meeting.end
        persist()
    }

    func currentScheduledMeeting(matching connection: ActiveRoomConnection, at date: Date? = nil) -> CalendarMeeting? {
        let current = date ?? clock()
        return meetings.filter {
            !$0.allDay && !$0.tentative && $0.hasResolvedInvitation &&
                $0.isScheduledNow(current) && $0.isConnected(in: [connection])
        }.max { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    func matchingHistoryOccurrences(_ connection: ActiveRoomConnection, at date: Date) -> [CalendarMeeting] {
        let roomEvents = meetings.filter {
            !$0.allDay && !$0.tentative && $0.hasResolvedInvitation && $0.isConnected(in: [connection])
        }
        return roomEvents.filter { event in
            let next = roomEvents.filter { $0.start > event.start }.map(\.start).min()
            let association = MeetingCalendarAssociation(event, room: connection.room)
            return event.isScheduledNow(date) || association.allowsRejoin(at: date, before: next)
        }
    }

    func nextTransitionDate(matching connections: [ActiveRoomConnection], after date: Date) -> Date? {
        guard !connections.isEmpty else { return nil }
        var earliest: Date?
        for meeting in meetings where !meeting.allDay && !meeting.tentative &&
            meeting.hasResolvedInvitation && meeting.isConnected(in: connections) {
            if meeting.start > date { earliest = min(earliest ?? meeting.start, meeting.start) }
            if meeting.end > date { earliest = min(earliest ?? meeting.end, meeting.end) }
        }
        return earliest
    }

    func noteConnected(invitation: URL, engine: MeetingEngineKind?, endpoint: URL? = nil,
                       since: Date, roomID: String? = nil, at ref: Date? = nil) {
        let current = ref ?? clock()
        guard let room = MeetingRoomIdentity(invitation, engine: engine) else { return }
        let connection = ActiveRoomConnection(room: room, endpoint: endpoint)
        let matches = meetings.filter {
            $0.hasResolvedInvitation && !$0.allDay && !$0.tentative &&
                $0.isConnected(in: [connection]) && $0.start <= current && $0.end > since
        }
        guard !matches.isEmpty else { return }
        var changed = false
        for item in matches where state.suppressed[item.id] != item.end {
            state.suppressed[item.id] = item.end
            changed = true
        }
        if let roomID, let latest = matches.max(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
            let visit = Visit(title: latest.title, start: latest.start, end: latest.end)
            if state.visits[roomID]?.title != visit.title ||
                state.visits[roomID]?.start != visit.start ||
                state.visits[roomID]?.end != visit.end {
                state.visits[roomID] = visit
                changed = true
            }
        }
        if changed { persist() }
    }
    func preferredInvitation(for room: RecentRoom) -> URL {
        upcomingMeeting(matching: room.joinURL, engine: room.engine)?.invitation ?? room.joinURL
    }
    func preferredEngine(for room: RecentRoom) -> MeetingEngineKind? {
        upcomingMeeting(matching: room.joinURL, engine: room.engine)?.engine ?? room.engine
    }
    func cancelAutomaticJoin(suppress: Bool = false, preservingActivity: Bool = false) {
        if suppress { invalidateScheduledAdmission() }
        if suppress, let meeting = joiningMeeting { state.suppressed[meeting.id] = meeting.end; persist() }
        countdownTask?.cancel(); countdownTask = nil; countdown = nil; joiningMeeting = nil
        if !preservingActivity { finishScheduledTransportPreparation() }
    }
    func suppressAutomaticJoin(for meeting: CalendarMeeting) {
        invalidateScheduledAdmission()
        state.suppressed[meeting.id] = meeting.end; persist()
        cancelAutomaticJoin()
        scheduleBoundary()
    }
    private func considerAutomaticJoin() {
        defer { automaticEntry = false }
        let selection: (meeting: CalendarMeeting, scheduled: Bool)? = {
            if automaticJoinAllowed(scheduled: true),
               let scheduledMeeting = automaticCandidate(at: now, scheduled: true) {
                return (scheduledMeeting, true)
            }
            if foreground && automaticEntry && automaticJoinAllowed(scheduled: false),
               let openingMeeting = automaticCandidate(at: now, scheduled: false) {
                return (openingMeeting, false)
            }
            return nil
        }()
        guard let (meeting, scheduled) = selection,
              canAutomaticallyJoin(meeting) else { return }
        joiningMeeting = meeting; countdown = 5
        if scheduled { onScheduledActivity(meeting.start.addingTimeInterval(15)) }
        countdownTask = Task { [weak self] in
            for remaining in stride(from: 5, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.joiningMeeting?.id == meeting.id else { return }
                guard self.automaticJoinAllowed(scheduled: scheduled), self.canAutomaticallyJoin(meeting) else { self.cancelAutomaticJoin(); return }
                self.countdown = remaining
                do { try await Task.sleep(for: self.countdownInterval) } catch { return }
            }
            guard !Task.isCancelled, let self, self.joiningMeeting?.id == meeting.id else { return }
            guard self.automaticJoinAllowed(scheduled: scheduled), self.canAutomaticallyJoin(meeting),
                  self.automaticCandidate(at: self.clock(), scheduled: scheduled)?.id == meeting.id else { self.cancelAutomaticJoin(); return }
            self.state.suppressed[meeting.id] = meeting.end; self.persist()
            self.scheduledTransportPreparing = scheduled
            self.cancelAutomaticJoin(preservingActivity: scheduled); self.automaticEntry = false
            if scheduled { self.onScheduledJoin(meeting) } else { self.onAutomaticJoin(meeting) }
            self.scheduleBoundary()
        }
    }
    private func automaticJoinAllowed(scheduled: Bool) -> Bool {
        if scheduled {
            return scheduledJoiningEnabled && schedulingAvailable && schedulingIsAvailable() &&
                !scheduledUIBlocked && !showingMacSettings && reminders.editing == nil
        }
        return foreground && (automaticJoinMode == .whenOpening || hasPerMeetingAutoJoinCandidate)
    }
    func scheduledTransportAdmission(for meeting: CalendarMeeting) -> () -> Bool {
        let revision = admissionRevision
        return { [weak self] in
            guard let self else { return false }
            return self.admissionRevision == revision && self.automaticJoinAllowed(scheduled: true) &&
                self.allowsAutomaticJoin(meeting, scheduled: true) &&
                self.meetings.first(where: { $0.id == meeting.id }) == meeting && meeting.start >= self.armedAfter &&
                (0...15).contains(self.clock().timeIntervalSince(meeting.start)) && !self.reminders.skipped(meeting) &&
                self.meetings.filter { !$0.allDay && !$0.tentative && $0.start <= self.clock() && $0.end > self.clock() }.count == 1
        }
    }
    func finishScheduledTransportPreparation() {
        scheduledTransportPreparing = false; onScheduledActivity(nil)
    }
    private func invalidateScheduledAdmission() {
        admissionRevision = UUID(); onScheduledInvalidation()
    }
    private var preparingScheduledMeeting: CalendarMeeting? {
        guard automaticJoinAllowed(scheduled: true) else { return nil }
        return meetings.first { $0.hasResolvedInvitation && !$0.allDay && !$0.tentative &&
            $0.start >= armedAfter && (-10...30).contains($0.start.timeIntervalSince(clock())) &&
            !state.suppressed.keys.contains($0.id) && !reminders.skipped($0) &&
            allowsAutomaticJoin($0, scheduled: true) }
    }
    private func automaticCandidate(at date: Date, scheduled: Bool) -> CalendarMeeting? {
        if !scheduled {
            guard let candidate = CalendarAutoJoinPolicy.candidate(in: meetings, at: date, suppressed: Set(state.suppressed.keys)),
                  allowsAutomaticJoin(candidate, scheduled: false) else { return nil }
            return candidate
        }
        let overlapping = meetings.filter { !$0.allDay && !$0.tentative && $0.start <= date && $0.end > date }
        guard overlapping.count == 1, let meeting = overlapping.first,
              meeting.hasResolvedInvitation, meeting.start >= armedAfter,
              date.timeIntervalSince(meeting.start) <= 10, !state.suppressed.keys.contains(meeting.id),
              !reminders.skipped(meeting), allowsAutomaticJoin(meeting, scheduled: true) else { return nil }
        return meeting
    }
    private func scheduleBoundary() {
        boundaryTask?.cancel()
        let scheduled = isMac && enabled && (automaticJoinMode == .scheduled || hasPerMeetingAutoJoinCandidate) && schedulingAvailable
        guard foreground || hasVisibleWindow() || scheduled else { finishScheduledTransportPreparation(); return }
        let current = clock()
        var dates = meetings.flatMap { [$0.start.addingTimeInterval(-900),
            $0.start.addingTimeInterval(-HomeMeetingPolicy.soonInterval), $0.start, $0.end] }.filter { $0 > now }
        if scheduled {
            dates = meetings.flatMap { [$0.start.addingTimeInterval(-30), $0.start, $0.end] }.filter { $0 > current }
            if let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: current)) { dates.append(midnight) }
        }
        let delay = max(0.05, scheduled ? dates.min()?.timeIntervalSince(current) ?? 300 : min(300, dates.min()?.timeIntervalSince(current) ?? 300))
        if joiningMeeting == nil && !scheduledTransportPreparing {
            onScheduledActivity(scheduled ? preparingScheduledMeeting?.start.addingTimeInterval(15) : nil)
        }
        boundaryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            let previous = self.now; self.now = self.clock()
            if scheduled { self.refresh(); return }
            if Calendar.current.isDate(previous, inSameDayAs: self.now) { self.updateReminders(); self.scheduleBoundary() }
            else { self.refresh() }
        }
    }
    private func persist() {
        do { try storage.write(JSONEncoder().encode(state)) }
        catch { self.error = L("Calendar choices are not saved yet. Try again.") }
    }
}
