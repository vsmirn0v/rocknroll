import Combine
import ConferenceCore
import CryptoKit
import Foundation
import MeetingEngine
import Network
import os
import UserNotifications

enum IOSRemoteAIConsentError: LocalizedError {
    case permissionRequired

    var errorDescription: String? {
        L("Allow meeting data sharing in Assistant settings before using this AI provider.")
    }
}

private extension PortableOutcomeConfiguration {
    var consentIdentifier: String? {
        guard providerKind.needsKey, let endpoint else { return nil }
        let identifier = providerKind.rawValue + "|" + endpoint.absoluteString
        return Data(SHA256.hash(data: Data(identifier.utf8))).base64EncodedString()
    }
}

enum IOSSameRoomTransitionMode: String, CaseIterable, Codable, Sendable {
    case separateSessions
    case continuousSession

    var title: String {
        switch self {
        case .separateSessions: return L("Separate summaries & notes")
        case .continuousSession: return L("Keep as one continuous meeting")
        }
    }
}

@MainActor
final class IOSWorkspaceCoordinator: ObservableObject {
    enum SyncZoneKind: Hashable, CaseIterable, Sendable {
        case library
        case transcripts
        case schedule
    }

    static weak var active: IOSWorkspaceCoordinator?
    private static let remoteAIConsentKey = "workspace.remoteAIConsent.v1"
    static let outcomeConfigDefaultsKey = "workspace.portableOutcomeConfig"
    static let autoSeededTaskAliasesDefaultsKey = "ios.workspace.autoSeededTaskAliases"

    @Published private(set) var sessions: [IOSMeetingSessionItem] = [] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var notesBySession: [UUID: IOSMeetingNoteItem] = [:] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var outcomesBySession: [UUID: IOSMeetingOutcomeItem] = [:] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var tasks: [IOSMeetingTaskItem] = [] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var taskProfile = IOSTaskProfile()
    @Published private(set) var taskArchiveDates: [UUID: Date] = [:]
    @Published private(set) var contextSettings: [String: SyncedMeetingContextSettings] = [:]
    @Published private(set) var expertBlocksBySession: [UUID: [SyncedMeetingExpertBlock]] = [:] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var roleObservationsBySession: [UUID: SyncedRoleObservationLog] = [:]
    @Published private(set) var generatingExpertSessionIDs: Set<UUID> = [] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var expertSummaryErrors: [UUID: String] = [:]
    private(set) lazy var taskSync: WorkspaceTaskSyncController = makeTaskSyncController()
    weak var skillsController: IOSAssistantSkillsController?
    weak var assistantCoordinator: IOSAssistantCoordinator?
    @Published var outcomeConfig: PortableOutcomeConfiguration {
        didSet {
            if oldValue.consentIdentifier != outcomeConfig.consentIdentifier { setRemoteAIConsent(false) }
            persistOutcomeConfig()
        }
    }
    @Published private var approvedRemoteAIID: String?
    var remoteAISharingAllowed: Bool {
        guard let current = outcomeConfig.consentIdentifier else { return false }
        return approvedRemoteAIID == current
    }

    func setRemoteAIConsent(_ allowed: Bool) {
        approvedRemoteAIID = allowed ? outcomeConfig.consentIdentifier : nil
        preferences.set(approvedRemoteAIID, forKey: Self.remoteAIConsentKey)
    }

    func permittedAIConfiguration() throws -> PortableOutcomeConfiguration {
        if outcomeConfig.providerKind.needsKey && !remoteAISharingAllowed {
            throw IOSRemoteAIConsentError.permissionRequired
        }
        return outcomeConfig
    }

    var hasPermittedOutcomeWriter: Bool {
        outcomeConfig.hasOnDeviceOrRemoteWriter && (!outcomeConfig.providerKind.needsKey || remoteAISharingAllowed)
    }

    @Published private(set) var generatingSessionIDs: Set<UUID> = [] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var outcomeErrors: [UUID: String] = [:] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var snapshotSessionIDs: Set<UUID> = [] { didSet { viewModelVersion &+= 1 } }
    @Published private(set) var archiveStats = TranscriptArchiveStats(archivedCount: 0, totalBytes: 0, folderName: nil, usesCustomFolder: false)
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var syncError: String?
    @Published private(set) var isSyncing = false
    @Published private(set) var isManualSyncing = false
    @Published private(set) var hasProlongedSyncFailure = false
    private(set) var lastCloudSaveCompletedAt: Date?

    var backoffGate: CloudKitBackoffGate?
    var hasActiveMeeting: () -> Bool = { false }

    let deviceID: String
    let store: IOSWorkspaceStore
    private weak var calendar: CalendarMeetingStore?
    private let syncPreferences: RoomSyncCoordinator
    private let preferences: UserDefaults
    var summaryPromptProvider: (() -> String?)?
    var assistantSyncInputProvider: (() async -> AssistantCloudSync.LocalSnapshotInput)?
    var onAssistantSettingsSynced: (([String: SyncedMeetingContextSettings], AssistantLocalSyncBaseline?) -> AssistantLocalSyncBaseline?)?
    private let outcomeWriter: any PortableOutcomeWriting
    let keychain: WorkspaceAPIKeychain
    let archiveStore: TranscriptArchiveStore
    private let libraryTransport: AnyCloudZoneTransport<MeetingLibrarySyncRecord>
    private let transcriptTransport: AnyCloudZoneTransport<MeetingTranscriptSyncRecord>
    private let scheduleTransport: AnyCloudZoneTransport<MeetingScheduleSyncRecord>
    private let customNetworkOnline: (() -> Bool)?
    private let macGraceOverrideSeconds: TimeInterval?
    private let scheduleTaskNotification: (IOSMeetingTaskItem) async -> Void
    private let cancelTaskNotification: (UUID) -> Void

    private let replicaURL: URL
    private let transcriptSidecarURL: URL
    private var replica: ReplicaState {
        didSet { replicaRevision &+= 1 }
    }
    private var replicaRevision: UInt64 = 0
    private var viewModelVersion: UInt64 = 0
    private var derivedHistoryCacheStorage: DerivedHistoryCache?
    private var lastPersistedRevision: UInt64?
    private var started = false
    private var activeSyncTask: Task<Void, Never>?
    private var pendingSyncTask: Task<Void, Never>?
    private var needsAnotherPass = false
    private var pathMonitor: NWPathMonitor?
    private var reachabilityOnline = true
    private var snapshotObserver: NSObjectProtocol?

    deinit {
        if let snapshotObserver {
            NotificationCenter.default.removeObserver(snapshotObserver)
        }
    }

    private var controllerToSessionID: [UUID: UUID] = [:]
    private var noteDrafts: [UUID: String] = [:]
    private var dirtyNoteSessions: Set<UUID> = []
    private var noteDebounceTasks: [UUID: Task<Void, Never>] = [:]
    private var liveEventsBySession: [UUID: [SyncedTranscriptEvent]] = [:]
    private var lastPersistedEventsBySession: [UUID: [String: SyncedTranscriptEvent]] = [:]
    private var transcriptWriteGenerationBySession: [UUID: UInt64] = [:]
    private var micIntervalsBySession: [UUID: [DateInterval]] = [:]
    private var transcriptWriteTasks: [UUID: Task<Void, Never>] = [:]
    private var lastLocalSchedule: (meetings: [CalendarMeeting], bindings: [String: URL], suppressed: [String: Date], activeCalendarIDs: Set<String>)?
    private var archivedFingerprints: [UUID: Int] = [:]
    private let replicaIOQueue = DispatchQueue(label: "dev.vsmirn0v.ios.workspace.replica-io", qos: .utility)
    private var replicaSaveTask: Task<Void, Never>?
    private var replicaLoadTask: Task<Void, Never>?
    private var replicaLoaded = false
    private var replicaDiskLoadCompleted = false
    private(set) var hasCompletedInitialStartup = false
    private var loggedInitialSyncTiming = false
    private var pendingLocalAssistantExportCount = 0
    private var cloudBackoffUntil: Date = .distantPast
    private var consecutiveCloudBackoffs = 0
    private var pendingZones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases)
    private var deferredForActiveMeeting = false
    private var deferredZones: Set<SyncZoneKind> = []
    private var consecutiveUnresolvedFailures = 0
    private var firstUnresolvedFailureAt: Date?
    internal var cloudBackoffUntilForTesting: Date { cloudBackoffUntil }

    private struct ReplicaDiskState: Sendable {
        var metaDigest: String?
        var cursorsDigest: String?
        var chunkDigests: [String: String] = [:]
    }

    private var cursorsURL: URL {
        replicaURL.deletingLastPathComponent().appendingPathComponent("ios-workspace-sync-cursors.json")
    }

    private let replicaDiskState = OSAllocatedUnfairLock(initialState: ReplicaDiskState())

    private struct ReplicaState: Codable, Sendable {
        var workspaceDoc: MeetingWorkspaceSyncDocument
        var scheduleDoc: CalendarScheduleSyncDocument
        var libraryToken: Data?
        var transcriptToken: Data?
        var scheduleToken: Data?
        var zoneGenerations: [String: String] = [:]
        var acknowledgedLibraryDigests: [String: String] = [:]
        var acknowledgedTranscriptDigests: [String: String] = [:]
        var acknowledgedScheduleDigests: [String: String] = [:]
        var pendingCloudSessions: Set<UUID>?
        var pendingCloudSettings: Set<String>?
        var lastExportedNoteMarkdown: [UUID: String]?
        var lastExportedAssistantBaseline: AssistantLocalSyncBaseline?
        var migratedFromLegacyFormat: Bool = false

        private enum CodingKeys: String, CodingKey {
            case workspaceDoc, scheduleDoc, libraryToken, transcriptToken, scheduleToken
            case zoneGenerations
            case acknowledgedLibraryDigests, acknowledgedTranscriptDigests, acknowledgedScheduleDigests
            case acknowledgedLibrary, acknowledgedTranscripts, acknowledgedSchedule
            case pendingCloudSessions, pendingCloudSettings
            case lastExportedNoteMarkdown, lastExportedAssistantBaseline
        }

        init(
            workspaceDoc: MeetingWorkspaceSyncDocument,
            scheduleDoc: CalendarScheduleSyncDocument
        ) {
            self.workspaceDoc = workspaceDoc
            self.scheduleDoc = scheduleDoc
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            workspaceDoc = try c.decode(MeetingWorkspaceSyncDocument.self, forKey: .workspaceDoc)
            scheduleDoc = try c.decode(CalendarScheduleSyncDocument.self, forKey: .scheduleDoc)
            libraryToken = try c.decodeIfPresent(Data.self, forKey: .libraryToken)
            transcriptToken = try c.decodeIfPresent(Data.self, forKey: .transcriptToken)
            scheduleToken = try c.decodeIfPresent(Data.self, forKey: .scheduleToken)
            zoneGenerations = try c.decodeIfPresent([String: String].self, forKey: .zoneGenerations) ?? [:]

            var migrated = false
            if c.contains(.acknowledgedLibraryDigests) {
                acknowledgedLibraryDigests = try c.decodeIfPresent([String: String].self, forKey: .acknowledgedLibraryDigests) ?? [:]
            } else if let legacy = try c.decodeIfPresent([String: MeetingLibrarySyncRecord].self, forKey: .acknowledgedLibrary) {
                acknowledgedLibraryDigests = legacy.mapValues { SyncRecordDigest.sha256($0) }
                migrated = true
            }
            if c.contains(.acknowledgedTranscriptDigests) {
                acknowledgedTranscriptDigests = try c.decodeIfPresent([String: String].self, forKey: .acknowledgedTranscriptDigests) ?? [:]
            } else if let legacy = try c.decodeIfPresent([String: MeetingTranscriptSyncRecord].self, forKey: .acknowledgedTranscripts) {
                acknowledgedTranscriptDigests = legacy.mapValues { SyncRecordDigest.sha256($0) }
                migrated = true
            }
            if c.contains(.acknowledgedScheduleDigests) {
                acknowledgedScheduleDigests = try c.decodeIfPresent([String: String].self, forKey: .acknowledgedScheduleDigests) ?? [:]
            } else if let legacy = try c.decodeIfPresent([String: MeetingScheduleSyncRecord].self, forKey: .acknowledgedSchedule) {
                acknowledgedScheduleDigests = legacy.mapValues { SyncRecordDigest.sha256($0) }
                migrated = true
            }

            pendingCloudSessions = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingCloudSessions)
            pendingCloudSettings = try c.decodeIfPresent(Set<String>.self, forKey: .pendingCloudSettings)
            lastExportedNoteMarkdown = try c.decodeIfPresent([UUID: String].self, forKey: .lastExportedNoteMarkdown)
            lastExportedAssistantBaseline = try c.decodeIfPresent(AssistantLocalSyncBaseline.self, forKey: .lastExportedAssistantBaseline)
            migratedFromLegacyFormat = migrated
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(workspaceDoc, forKey: .workspaceDoc)
            try c.encode(scheduleDoc, forKey: .scheduleDoc)
            try c.encodeIfPresent(libraryToken, forKey: .libraryToken)
            try c.encodeIfPresent(transcriptToken, forKey: .transcriptToken)
            try c.encodeIfPresent(scheduleToken, forKey: .scheduleToken)
            try c.encode(zoneGenerations, forKey: .zoneGenerations)
            try c.encode(acknowledgedLibraryDigests, forKey: .acknowledgedLibraryDigests)
            try c.encode(acknowledgedTranscriptDigests, forKey: .acknowledgedTranscriptDigests)
            try c.encode(acknowledgedScheduleDigests, forKey: .acknowledgedScheduleDigests)
            try c.encodeIfPresent(pendingCloudSessions, forKey: .pendingCloudSessions)
            try c.encodeIfPresent(pendingCloudSettings, forKey: .pendingCloudSettings)
            try c.encodeIfPresent(lastExportedNoteMarkdown, forKey: .lastExportedNoteMarkdown)
            try c.encodeIfPresent(lastExportedAssistantBaseline, forKey: .lastExportedAssistantBaseline)
        }
    }

    init(
        store: IOSWorkspaceStore = IOSWorkspaceStore(),
        calendar: CalendarMeetingStore?,
        syncPreferences: RoomSyncCoordinator,
        preferences: UserDefaults = .standard,
        outcomeWriter: any PortableOutcomeWriting = PortableOutcomeService(),
        keychain: WorkspaceAPIKeychain = WorkspaceAPIKeychain(),
        archiveStore: TranscriptArchiveStore? = nil,
        libraryTransport: AnyCloudZoneTransport<MeetingLibrarySyncRecord>? = nil,
        transcriptTransport: AnyCloudZoneTransport<MeetingTranscriptSyncRecord>? = nil,
        scheduleTransport: AnyCloudZoneTransport<MeetingScheduleSyncRecord>? = nil,
        isNetworkOnline: (() -> Bool)? = nil,
        macGraceOverrideSeconds: TimeInterval? = nil,
        scheduleTaskNotification: ((IOSMeetingTaskItem) async -> Void)? = nil,
        cancelTaskNotification: ((UUID) -> Void)? = nil
    ) {
        self.deviceID = syncPreferences.deviceID
        self.store = store
        self.calendar = calendar
        self.syncPreferences = syncPreferences
        self.preferences = preferences
        approvedRemoteAIID = preferences.string(forKey: Self.remoteAIConsentKey)
        self.outcomeWriter = outcomeWriter
        self.keychain = keychain
        self.archiveStore = archiveStore ?? TranscriptArchiveStore(preferences: preferences)
        self.libraryTransport = libraryTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingLibrarySyncRecord>(zoneName: "MeetingLibrary", subscriptionID: "MeetingLibraryChanges")
        )
        self.transcriptTransport = transcriptTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingTranscriptSyncRecord>(zoneName: "MeetingTranscripts", subscriptionID: "MeetingTranscriptsChanges")
        )
        self.scheduleTransport = scheduleTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingScheduleSyncRecord>(zoneName: "MeetingSchedule", subscriptionID: "MeetingScheduleChanges")
        )
        self.macGraceOverrideSeconds = macGraceOverrideSeconds
        self.scheduleTaskNotification = scheduleTaskNotification ?? { task in
            await Self.defaultScheduleNotification(for: task)
        }
        self.cancelTaskNotification = cancelTaskNotification ?? { id in
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["meeting-task-" + id.uuidString])
        }

        if let data = preferences.data(forKey: Self.outcomeConfigDefaultsKey),
           let decoded = try? JSONDecoder().decode(PortableOutcomeConfiguration.self, from: data) {
            self.outcomeConfig = decoded
        } else {
            self.outcomeConfig = PortableOutcomeConfiguration()
        }

        self.replicaURL = store.root.appendingPathComponent("ios-workspace-sync-replica.json")
        self.transcriptSidecarURL = store.root.appendingPathComponent("ios-workspace-sync-transcripts")
        self.replica = ReplicaState(
            workspaceDoc: MeetingWorkspaceSyncDocument(device: syncPreferences.deviceID),
            scheduleDoc: CalendarScheduleSyncDocument(device: syncPreferences.deviceID)
        )

        self.customNetworkOnline = isNetworkOnline
    }

    var openTasksCount: Int {
        tasks.filter { !$0.done && taskArchivedAt($0) == nil }.count
    }

    var defaultTransitionMode: IOSSameRoomTransitionMode {
        guard let raw = contextSettings["all"]?.sameRoomTransition?.value else { return .separateSessions }
        return IOSSameRoomTransitionMode(rawValue: raw) ?? .separateSessions
    }

    func taskArchivedAt(_ task: IOSMeetingTaskItem) -> Date? {
        taskProfile.owns(task) ? taskArchiveDates[task.id] : nil
    }

    func start() {
        Self.active = self
        guard !started else { return }
        started = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let online = (path.status == .satisfied)
                let becameOnline = !self.reachabilityOnline && online
                self.reachabilityOnline = online
                if becameOnline {
                    UniversalMeetingEngine.shared.nudgeActiveRecoveries()
                    if self.syncPreferences.enabled {
                        self.scheduleSync(delayMilliseconds: 250)
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.vsmirn0v.ios.workspace.reachability"))
        pathMonitor = monitor

        if let calendar {
            calendar.onLocalScheduleSnapshot = { [weak self] meetings, bindings, suppressed, activeCalendarIDs in
                guard let self else { return }
                if let previous = self.lastLocalSchedule,
                   previous.meetings == meetings, previous.bindings == bindings,
                   previous.suppressed == suppressed, previous.activeCalendarIDs == activeCalendarIDs { return }
                self.lastLocalSchedule = (meetings, bindings, suppressed, activeCalendarIDs)
                if self.syncPreferences.enabled && self.syncPreferences.shareCalendar {
                    if self.replicaDiskLoadCompleted {
                        let beforeDoc = self.replica.scheduleDoc
                        self.updateScheduleFromLocalCalendar()
                        self.applyProjectedScheduleToCalendar()
                        if self.replica.scheduleDoc != beforeDoc {
                            self.persistReplica()
                        }
                    }
                    self.scheduleSync(zones: [.schedule], delayMilliseconds: 400)
                }
            }
            calendar.onLocalOccurrenceStateChanged = { [weak self] occurrenceKey in
                guard let self else { return }
                self.updateSingleLocalOccurrenceState(occurrenceKey: occurrenceKey)
                if self.syncPreferences.enabled && self.syncPreferences.shareCalendar {
                    self.scheduleSync(zones: [.schedule], delayMilliseconds: 300)
                }
            }
        }

        if snapshotObserver == nil {
            snapshotObserver = NotificationCenter.default.addObserver(
                forName: MeetingSnapshotStore.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.snapshotSessionIDs = await MeetingSnapshotStore.shared.allSessionIDsWithSnapshots()
                }
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = ProcessInfo.processInfo.systemUptime
            self.snapshotSessionIDs = await MeetingSnapshotStore.shared.allSessionIDsWithSnapshots()
            await self.loadReplicaFromDiskIfNeeded()
            await Task.yield()
            await self.ingestLocalAssistantStateIntoDocument()
            await self.reloadFromStore()
            await self.migrateLegacyTaskProfileName()
            await self.seedTaskProfileWithMeetingName(self.preferences.string(forKey: "savedDisplayName") ?? "")
            await self.refreshArchiveStats()
            AppDiagnostics.log("startup-timing", [
                "phase": "ios-workspace-start",
                "ms": Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            ])
            if !self.syncPreferences.enabled || !self.syncPreferences.shareCalendar {
                self.calendar?.applyRemoteSchedule([], deletedOccurrences: [], localDeviceID: self.deviceID)
            } else {
                if self.lastLocalSchedule != nil {
                    let beforeDoc = self.replica.scheduleDoc
                    self.updateScheduleFromLocalCalendar()
                    if self.replica.scheduleDoc != beforeDoc {
                        self.persistReplica()
                    }
                }
                if !self.replica.scheduleDoc.occurrences.isEmpty {
                    self.applyProjectedScheduleToCalendar()
                }
            }
            self.hasCompletedInitialStartup = true
            self.scheduleSync(delayMilliseconds: 1_500)
        }
    }

    func reloadFromStore() async {
        do {
            let snapshot = try await store.loadSnapshot()
            if sessions != snapshot.sessions { sessions = snapshot.sessions }
            if notesBySession != snapshot.notesBySession { notesBySession = snapshot.notesBySession }
            if outcomesBySession != snapshot.outcomesBySession { outcomesBySession = snapshot.outcomesBySession }
            if tasks != snapshot.tasks { tasks = snapshot.tasks }
            if taskProfile != snapshot.taskProfile { taskProfile = snapshot.taskProfile }
            if taskArchiveDates != snapshot.taskArchiveDates { taskArchiveDates = snapshot.taskArchiveDates }
            if expertBlocksBySession != snapshot.expertBlocksBySession { expertBlocksBySession = snapshot.expertBlocksBySession }
            if roleObservationsBySession != snapshot.roleObservationsBySession { roleObservationsBySession = snapshot.roleObservationsBySession }
            if contextSettings != snapshot.contextSettings {
                contextSettings = snapshot.contextSettings
                calendar?.refreshAutoJoinSchedule()
            }
            if let json = snapshot.contextSettings[TaskSyncPreferences.syncScopeKey]?.about?.value,
               let remotePrefs = TaskSyncPreferences.decodeSyncJSON(json) {
                taskSync.updatePreferencesFromRemoteSync(remotePrefs)
            }
            taskSync.refreshHandoverState()
            applySyncedAssistantSettingsIfAvailable(snapshotSettings: snapshot.contextSettings)
        } catch {
            syncError = error.localizedDescription
        }
    }

    func syncAssistantStateToCloudNow() {
        pendingLocalAssistantExportCount += 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingLocalAssistantExportCount = max(0, self.pendingLocalAssistantExportCount - 1) }
            await self.loadReplicaFromDiskIfNeeded()
            await self.ingestLocalAssistantStateIntoDocument()
            self.persistReplica()
            if self.syncPreferences.enabled && self.syncPreferences.syncWorkspace {
                self.scheduleSync(zones: [.library], delayMilliseconds: 250)
            }
        }
    }

    private func ingestLocalAssistantStateIntoDocument() async {
        guard let input = await assistantSyncInputProvider?() else { return }
        var workspaceDoc = replica.workspaceDoc
        var baseline = replica.lastExportedAssistantBaseline
        let changedKeys = AssistantCloudSync.exportLocalState(
            input,
            into: &workspaceDoc,
            baseline: &baseline
        )
        replica.workspaceDoc = workspaceDoc
        replica.lastExportedAssistantBaseline = baseline
        guard !changedKeys.isEmpty else { return }
        for key in changedKeys {
            if let entry = replica.workspaceDoc.contextSettings[key] {
                try? await store.saveContextSettings(entry)
            }
        }
    }

    private func applySyncedAssistantSettingsIfAvailable(snapshotSettings: [String: SyncedMeetingContextSettings]) {
        guard pendingLocalAssistantExportCount == 0 else { return }
        guard let onAssistantSettingsSynced else { return }
        var assistantSettings = snapshotSettings.filter { AssistantCloudSync.isAssistantScopeKey($0.key) }
        for (key, value) in replica.workspaceDoc.contextSettings where AssistantCloudSync.isAssistantScopeKey(key) {
            if let existing = assistantSettings[key] {
                assistantSettings[key] = existing.merging(value)
            } else {
                assistantSettings[key] = value
            }
        }
        guard !assistantSettings.isEmpty else { return }
        if let updated = onAssistantSettingsSynced(assistantSettings, replica.lastExportedAssistantBaseline),
           updated != replica.lastExportedAssistantBaseline {
            replica.lastExportedAssistantBaseline = updated
            persistReplica()
        }
    }

    // MARK: - Live Meeting Lifecycle

    func workspaceSessionID(forControllerID controllerID: UUID) -> UUID? {
        controllerToSessionID[controllerID]
    }

    func controllerID(forSessionID sessionID: UUID) -> UUID? {
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        return controllerToSessionID.first(where: { $0.value == sessionID || $0.value == canonical })?.key
    }

    @discardableResult
    func beginSession(
        controllerID: UUID,
        requestedWorkspaceID: UUID?,
        title: String,
        invitation: URL,
        roomIdentity: String,
        calendarMeeting: CalendarMeeting?,
        engine: MeetingEngineKind? = nil
    ) -> UUID {
        let now = Date()
        let transitionMode = effectiveTransitionMode(roomURL: invitation.absoluteString, seriesID: calendarMeeting?.seriesID)
        let association = calendarMeeting.flatMap { meeting in
            MeetingRoomIdentity(invitation, engine: engine).map { MeetingCalendarAssociation(meeting, room: $0) }
        }
        let occKey = MeetingWorkspaceSyncDocument.occurrenceKey(
            calendarSeriesExternalID: calendarMeeting?.externalSeriesID,
            roomIdentity: roomIdentity,
            startedAt: now
        )

        let sessionID: UUID
        if let requested = requestedWorkspaceID {
            sessionID = replica.workspaceDoc.resolveCanonicalSessionID(for: requested)
        } else if let existing = findMatchingSessionID(
            association: association,
            roomIdentity: roomIdentity,
            transitionMode: transitionMode,
            now: now
        ) {
            sessionID = replica.workspaceDoc.resolveCanonicalSessionID(for: existing)
        } else {
            sessionID = UUID()
        }

        controllerToSessionID[controllerID] = sessionID

        let existing = sessions.first { $0.id == sessionID }
        var legs = existing?.legs ?? replica.workspaceDoc.sessions[sessionID]?.legs ?? [:]
        var myLeg = legs[deviceID] ?? DeviceParticipationLeg(
            deviceID: deviceID,
            deviceKind: .ios,
            joinedAt: now,
            hasOutcomeWriter: outcomeConfig.autoGenerateOnLeave && hasPermittedOutcomeWriter,
            updatedAt: now
        )
        myLeg.joinedAt = min(myLeg.joinedAt, now)
        myLeg.endInterval(at: myLeg.leftAt ?? myLeg.updatedAt)
        myLeg.beginInterval(id: controllerID, at: now)
        myLeg.leftAt = nil
        myLeg.hasOutcomeWriter = outcomeConfig.autoGenerateOnLeave && hasPermittedOutcomeWriter
        myLeg.updatedAt = now
        legs[deviceID] = myLeg

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = IOSMeetingSessionItem(
            id: sessionID,
            occurrenceKey: occKey,
            title: cleanTitle.isEmpty ? (existing?.title ?? L("Meeting")) : cleanTitle,
            hasTitleOverride: existing?.hasTitleOverride ?? false,
            invitation: invitation,
            roomIdentity: roomIdentity,
            calendarSeriesID: calendarMeeting?.seriesID ?? existing?.calendarSeriesID,
            externalSeriesID: calendarMeeting?.externalSeriesID ?? existing?.externalSeriesID,
            startedAt: min(existing?.startedAt ?? now, now),
            endedAt: nil,
            timeZoneID: existing?.timeZoneID ?? TimeZone.current.identifier,
            state: "active",
            legs: legs,
            outcomeClaim: existing?.outcomeClaim,
            obsidianReceipt: existing?.obsidianReceipt,
            manualObsidianSaveAt: existing?.manualObsidianSaveAt,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )

        upsertSessionIntoDoc(session, fieldChanges: .all)
        if let association, var synced = replica.workspaceDoc.sessions[sessionID],
           synced.calendarAssociation?.value == nil || (requestedWorkspaceID == nil &&
               synced.calendarAssociation?.value?.matches(association) == true) {
            synced.calendarAssociation = SyncValue(association, version: replica.workspaceDoc.nextVersion())
            replica.workspaceDoc.upsertSession(synced)
        }
        persistReplica()
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.store.upsertSession(session)
            await self.reloadFromStore()
            self.scheduleSync(delayMilliseconds: 200)
        }
        return sessionID
    }

    func updateSessionTitle(_ title: String, controllerID: UUID) {
        guard let sid = controllerToSessionID[controllerID] else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var existing = sessions.first(where: { $0.id == sid }),
              !existing.hasTitleOverride, existing.title != clean else { return }
        existing.title = clean
        existing.updatedAt = Date()
        upsertSessionIntoDoc(existing, fieldChanges: .title)
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.store.upsertSession(existing)
            await self.reloadFromStore()
            self.scheduleSync(delayMilliseconds: 400)
        }
    }

    func recordLiveEvents(
        controllerID: UUID,
        events: [SyncedTranscriptEvent],
        micIntervals: [DateInterval]
    ) {
        guard let sid = controllerToSessionID[controllerID] else { return }
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
        liveEventsBySession[canonical] = events
        if !micIntervals.isEmpty {
            micIntervalsBySession[canonical] = micIntervals
        }
        let sessionStart = sessions.first(where: { $0.id == canonical })?.startedAt ?? Date()
        let chunkSize = 200
        if !events.isEmpty {
            for (idx, start) in stride(from: 0, to: events.count, by: chunkSize).enumerated() {
                let slice = Array(events[start..<min(start + chunkSize, events.count)])
                let chunk = SyncedTranscriptChunk(
                    sessionID: canonical,
                    deviceID: deviceID,
                    chunkIndex: idx,
                    sessionStartedAt: sessionStart,
                    micActiveIntervals: micIntervals,
                    events: slice,
                    updatedAt: Date()
                )
                let existing = replica.workspaceDoc.transcriptChunks[chunk.id]
                if existing?.events != chunk.events || existing?.micActiveIntervals != chunk.micActiveIntervals {
                    replica.workspaceDoc.upsertTranscriptChunk(chunk)
                }
            }
        }
        transcriptWriteTasks[canonical]?.cancel()
        let writeGen = (transcriptWriteGenerationBySession[canonical] ?? 0) &+ 1
        transcriptWriteGenerationBySession[canonical] = writeGen
        transcriptWriteTasks[canonical] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            let latest = self.liveEventsBySession[canonical] ?? events
            let previous = self.lastPersistedEventsBySession[canonical] ?? [:]
            let delta = latest.filter { previous[$0.id] != $0 }
            if !delta.isEmpty {
                do {
                    try await self.store.appendTranscriptEvents(sessionID: canonical, events: delta)
                    if !Task.isCancelled, self.liveEventsBySession[canonical] != nil {
                        var updated = self.lastPersistedEventsBySession[canonical] ?? [:]
                        for ev in delta {
                            updated[ev.id] = ev
                        }
                        self.lastPersistedEventsBySession[canonical] = updated
                    }
                } catch {}
            }
            if self.transcriptWriteGenerationBySession[canonical] == writeGen {
                self.transcriptWriteTasks[canonical] = nil
            }
        }
    }

    func finishSession(controllerID: UUID, endedAt: Date = Date()) {
        guard let rawSID = controllerToSessionID.removeValue(forKey: controllerID) else { return }
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: rawSID)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.transcriptWriteTasks[sid]?.cancel()
            self.transcriptWriteTasks[sid] = nil
            await self.flushNote(sessionID: sid)

            guard var session = (try? await self.store.session(sid)) ?? self.sessions.first(where: { $0.id == sid }) else { return }
            var legs = session.legs
            var myLeg = legs[self.deviceID] ?? DeviceParticipationLeg(
                deviceID: self.deviceID,
                deviceKind: .ios,
                joinedAt: session.startedAt,
                hasOutcomeWriter: self.outcomeConfig.autoGenerateOnLeave && self.hasPermittedOutcomeWriter,
                updatedAt: endedAt
            )
            myLeg.endInterval(id: controllerID, at: endedAt)
            myLeg.leftAt = endedAt
            let chunkSize = 200
            if let liveCount = self.liveEventsBySession[sid]?.count {
                myLeg.transcriptChunkCount = liveCount == 0 ? 0 : (liveCount + chunkSize - 1) / chunkSize
            }
            myLeg.updatedAt = endedAt
            legs[self.deviceID] = myLeg

            let stillActiveRemote = legs.values.contains { $0.deviceID != self.deviceID && $0.leftAt == nil }
            session.legs = legs
            session.endedAt = stillActiveRemote ? nil : endedAt
            session.state = stillActiveRemote ? "active" : "ended"
            session.updatedAt = Date()

            let cachedEvents = self.liveEventsBySession[sid]
            let finalEvents: [SyncedTranscriptEvent]
            if let cachedEvents {
                finalEvents = cachedEvents
                try? await self.store.appendTranscriptEvents(sessionID: sid, events: cachedEvents)
            } else {
                finalEvents = (try? await self.store.loadTranscriptEvents(sessionID: sid)) ?? []
            }
            let finalMicIntervals = self.micIntervalsBySession[sid] ?? []
            self.liveEventsBySession.removeValue(forKey: sid)
            self.lastPersistedEventsBySession.removeValue(forKey: sid)
            self.micIntervalsBySession.removeValue(forKey: sid)
            if !finalEvents.isEmpty {
                for (idx, start) in stride(from: 0, to: finalEvents.count, by: chunkSize).enumerated() {
                    let slice = Array(finalEvents[start..<min(start + chunkSize, finalEvents.count)])
                    let chunk = SyncedTranscriptChunk(
                        sessionID: sid,
                        deviceID: self.deviceID,
                        chunkIndex: idx,
                        sessionStartedAt: session.startedAt,
                        sessionEndedAt: session.endedAt,
                        micActiveIntervals: finalMicIntervals,
                        events: slice,
                        updatedAt: Date()
                    )
                    let existing = self.replica.workspaceDoc.transcriptChunks[chunk.id]
                    if existing?.events != chunk.events || existing?.sessionEndedAt != chunk.sessionEndedAt ||
                        existing?.micActiveIntervals != chunk.micActiveIntervals {
                        self.replica.workspaceDoc.upsertTranscriptChunk(chunk)
                    }
                }
            }

            self.upsertSessionIntoDoc(session, fieldChanges: .stateAndEnd)
            try? await self.store.upsertSession(session)
            await self.reloadFromStore()
            await self.archiveSessionIfNeeded(sessionID: sid)
            self.scheduleSync(delayMilliseconds: 250)

            await self.coordinateOutcomeAfterLeave(sessionID: sid)
        }
    }

    // MARK: - Outcome Coordination & Generation

    private var deferredOutcomeSessionIDs: [UUID] = []

    private func enqueueDeferredOutcome(_ sessionID: UUID) {
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard !deferredOutcomeSessionIDs.contains(canonical) else { return }
        deferredOutcomeSessionIDs.append(canonical)
        AppDiagnostics.log("meeting-summary-deferred", ["reason": "activeMeeting"])
    }

    private func coordinateOutcomeAfterLeave(sessionID: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let overrides = resolvedAutoExportOverrides(for: sid)
        let corePolicy = effectiveCoreOutcomePolicy(for: sid)
        let wantsCore = (overrides.autoGenerateSummary ?? outcomeConfig.autoGenerateOnLeave) && corePolicy != .expertOnly
        let wantsExpert = hasSpecialOrAdvisorRoleForAutoCapture(sessionID: sid)
        guard wantsCore || wantsExpert else { return }
        if !wantsExpert && outcomesBySession[sid]?.state == "ready" { return }
        if hasActiveMeeting() {
            enqueueDeferredOutcome(sid)
            return
        }

        guard let syncedSession = replica.workspaceDoc.sessions[sid] else { return }
        if let deadline = OutcomeCoordinatorPolicy.deferToMacDeadline(
            session: syncedSession,
            localDeviceID: deviceID,
            localIsMac: false,
            isOnline: customNetworkOnline?() ?? reachabilityOnline
        ) {
            let waitSeconds: TimeInterval
            if let override = macGraceOverrideSeconds {
                waitSeconds = override
            } else {
                waitSeconds = max(0, deadline.timeIntervalSinceNow)
            }
            if waitSeconds > 0 {
                try? await Task.sleep(for: .milliseconds(Int(waitSeconds * 1000)))
            }
            if hasActiveMeeting() {
                enqueueDeferredOutcome(sid)
                return
            }
            await synchronizeNow()
        }

        let resolvedSID = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
        let needsCore = wantsCore
            && outcomesBySession[resolvedSID]?.state != "ready"
            && replica.workspaceDoc.sessions[resolvedSID]?.outcomeClaim?.value?.state != "ready"
        if needsCore {
            if hasActiveMeeting() {
                enqueueDeferredOutcome(resolvedSID)
                return
            }
            guard hasPermittedOutcomeWriter else {
                var fields = outcomeDiagnosticConfiguration(outcomeConfig)
                fields["reason"] = "writerUnavailable"
                AppDiagnostics.log("meeting-summary-skipped", fields)
                return
            }
            if let currentSynced = replica.workspaceDoc.sessions[resolvedSID],
               !OutcomeCoordinatorPolicy.canClaimGeneration(session: currentSynced, localDeviceID: deviceID) {
                return
            }
            await generateOutcomeNow(sessionID: resolvedSID, automatic: true)
        }
        if wantsExpert {
            await autoCaptureExpertBlockIfNeeded(sessionID: resolvedSID)
        }
    }

    func canonicalSessionID(for sessionID: UUID) -> UUID {
        replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
    }

    func relatedSnapshotSessionIDs(for sessionID: UUID, includeHistoryGroup: Bool = true) -> [UUID] {
        let cache = derivedHistoryCache()
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        var ids: Set<UUID> = [sessionID, canonical]
        if let related = cache.relatedIDsByCanonical[canonical] {
            ids.formUnion(related)
        }
        if includeHistoryGroup {
            for source in linkedHistorySources(for: canonical) {
                ids.insert(source.id)
            }
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    func generateOutcomeNow(sessionID: UUID, automatic: Bool = false) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        if automatic && effectiveCoreOutcomePolicy(for: sid) == .expertOnly {
            return
        }
        if automatic && hasActiveMeeting() {
            enqueueDeferredOutcome(sid)
            return
        }
        if outcomeConfig.providerKind.needsKey && !remoteAISharingAllowed {
            if !automatic { outcomeErrors[sid] = IOSRemoteAIConsentError.permissionRequired.localizedDescription }
            return
        }
        guard !generatingSessionIDs.contains(sid) else { return }
        generatingSessionIDs.insert(sid)
        outcomeErrors[sid] = nil
        defer { generatingSessionIDs.remove(sid) }

        if !automatic {
            await flushNotesNow()
        }

        if var session = sessions.first(where: { $0.id == sid }) {
            let nowClaim = Date()
            let claim = OutcomeGenerationClaim(
                ownerDeviceID: deviceID,
                deviceKind: .ios,
                claimedAt: nowClaim,
                leaseExpiresAt: nowClaim.addingTimeInterval(180),
                state: "pending"
            )
            session.outcomeClaim = claim
            upsertSessionIntoDoc(session, fieldChanges: .outcomeClaim)
            try? await store.upsertSession(session)
        }

        let (events, _) = await transcriptForDisplay(sessionID: sid)
        let noteText = noteDraft(for: sid)
        let session = sessions.first { $0.id == sid }
        let title = session?.title ?? L("Meeting")
        let endedAt = session?.endedAt ?? Date()
        let appLanguage = Localization.preferredAppLanguageCode()
        let language = MeetingLanguageResolver.resolve(
            events: events,
            notes: noteText,
            title: title,
            appLanguage: appLanguage
        )
        let configuration = outcomeConfig
        var diagnostic = outcomeDiagnosticConfiguration(configuration)
        diagnostic["attempt"] = UUID().uuidString
        diagnostic["trigger"] = automatic ? "automatic" : "manual"
        diagnostic["language"] = language
        diagnostic["transcriptCount"] = events.filter { $0.kind == "transcript" }.count
        diagnostic["chatCount"] = events.filter { $0.kind == "chat" }.count
        diagnostic["hasNotes"] = !noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        AppDiagnostics.log("meeting-summary-start", diagnostic)

        var stage = "generate"
        do {
            // Reading the transcript can suspend while the user changes providers or revokes consent.
            _ = try permittedAIConfiguration()
            let visualRecords = await MeetingSnapshotStore.shared.snapshots(for: relatedSnapshotSessionIDs(for: sid))
            let visualContext = MeetingSnapshotMarkdown.summaryPromptContext(snapshots: visualRecords)
            let trimmedNotes = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
            let combinedNotes: String = {
                switch (trimmedNotes.isEmpty ? nil : noteText, visualContext) {
                case (let n?, let v?): return n + "\n\n" + v
                case (let n?, nil): return n
                case (nil, let v?): return v
                case (nil, nil): return noteText
                }
            }()
            let result = try await outcomeWriter.generateOutcome(
                title: title,
                endedAt: endedAt,
                events: events,
                notes: combinedNotes,
                language: language,
                configuration: configuration,
                customInstructions: summaryPromptProvider?()
            )

            stage = "save"
            let prior = outcomesBySession[sid]
            let outcomeID = prior?.outcomeID ?? UUID()
            let now = Date()
            let v = replica.workspaceDoc.nextVersion()

            let existingCandidates = tasks.map { item in
                let sess = sessions.first(where: { $0.id == item.sessionID })
                return TaskReconciliationCandidateInput(
                    id: item.id,
                    sessionID: item.sessionID,
                    text: item.text,
                    owner: item.owner,
                    dueDay: item.dueDay,
                    dueAt: item.dueAt,
                    done: item.done,
                    completedAt: item.completedAt,
                    extended: item.extended,
                    seriesID: sess?.calendarSeriesID,
                    roomIdentity: sess?.roomIdentity,
                    isOwnedByCurrentUser: taskProfile.owns(item),
                    updatedAt: item.updatedAt
                )
            }
            let allowNetworkEnrichment = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                && (remoteAISharingAllowed || !configuration.providerKind.needsKey)
            let enrichment: TaskContextEnrichmentResult
            if allowNetworkEnrichment, configuration.hasOnDeviceOrRemoteWriter {
                enrichment = await TaskContextLLMService.enrichAndMatch(
                    sessionID: sid,
                    meetingTitle: title,
                    endedAt: endedAt,
                    events: events,
                    notes: noteText,
                    decisions: result.decisions,
                    extractedTasks: result.tasks,
                    existingOpenTasks: existingCandidates.filter { !$0.done && $0.sessionID != sid },
                    configuration: configuration,
                    language: language,
                    keychain: keychain
                )
            } else {
                let enriched = result.tasks.map {
                    CrossMeetingTaskReconciler.enrichExtractedTaskContext(
                        snapshot: $0,
                        meetingTitle: title,
                        endedAt: endedAt,
                        sessionID: sid,
                        events: events,
                        decisions: result.decisions
                    )
                }
                let followUps = CrossMeetingTaskReconciler.analyzeTranscriptUpdates(
                    meetingTitle: title,
                    endedAt: endedAt,
                    sessionID: sid,
                    seriesID: session?.calendarSeriesID,
                    roomIdentity: session?.roomIdentity,
                    events: events,
                    notes: noteText,
                    decisions: result.decisions,
                    existingTasks: existingCandidates.filter { !$0.done && $0.sessionID != sid },
                    onlyUpdateOwnedExistingTasks: taskSync.preferences.roleMode == .personalOwner,
                    myAliases: taskProfile.aliases
                )
                enrichment = TaskContextEnrichmentResult(enrichedSnapshots: enriched, standaloneFollowUps: followUps)
            }

            let reconciliation = CrossMeetingTaskReconciler.reconcile(
                sessionID: sid,
                meetingTitle: title,
                endedAt: endedAt,
                seriesID: session?.calendarSeriesID,
                roomIdentity: session?.roomIdentity,
                extractedTasks: enrichment.enrichedSnapshots,
                existingTasks: existingCandidates,
                transcriptFollowUps: enrichment.standaloneFollowUps,
                llmMatches: enrichment.followUpsByExtractedID,
                myAliases: taskProfile.aliases,
                onlyUpdateOwnedExistingTasks: taskSync.preferences.roleMode == .personalOwner
            )

            let existingOpenTasks = tasks.filter { $0.sessionID == sid && !$0.done }
            var deduplicatedMappedTasks: [IOSMeetingTaskItem] = []
            for reconciled in reconciliation.newTasks {
                let snap = reconciled.snapshot
                let dupInExisting = existingOpenTasks.contains { existing in
                    MeetingTaskDeduplicator.isDuplicate(
                        candidateTitle: snap.text,
                        candidateOwner: snap.owner,
                        existingTitle: existing.text,
                        existingOwner: existing.owner
                    )
                }
                let dupInBatch = deduplicatedMappedTasks.contains { added in
                    MeetingTaskDeduplicator.isDuplicate(
                        candidateTitle: snap.text,
                        candidateOwner: snap.owner,
                        existingTitle: added.text,
                        existingOwner: added.owner
                    )
                }
                guard !dupInExisting && !dupInBatch else { continue }
                let idx = deduplicatedMappedTasks.count
                var ext = snap.extended
                ext.applyDoneFlag(snap.done)
                let probeItem = IOSMeetingTaskItem(
                    id: snap.id, sessionID: sid, outcomeID: outcomeID, ordinal: idx,
                    text: snap.text, owner: snap.owner, assigneeID: snap.assigneeID,
                    dueDay: snap.dueDay, dueAt: snap.dueAt, reminderAt: snap.reminderAt,
                    done: snap.done, completedAt: snap.completedAt, updatedAt: now, extended: ext
                )
                deduplicatedMappedTasks.append(IOSMeetingTaskItem(
                    id: snap.id,
                    sessionID: sid,
                    outcomeID: outcomeID,
                    ordinal: idx,
                    text: snap.text,
                    owner: snap.owner,
                    assigneeID: taskProfile.owns(probeItem) ? taskProfile.assigneeID : snap.assigneeID,
                    dueDay: snap.dueDay,
                    dueAt: snap.dueAt,
                    reminderAt: snap.reminderAt,
                    done: snap.done,
                    completedAt: snap.completedAt,
                    updatedAt: now,
                    extended: ext
                ))
            }
            let mappedTasks = deduplicatedMappedTasks

            let duration = max(0, endedAt.timeIntervalSince(session?.startedAt ?? endedAt))
            let existingTasks = tasks.filter { $0.sessionID == sid }
            let reviewingExisting = prior?.state == "ready" || !existingTasks.isEmpty
            var versions = prior?.versions ?? []
            if let prior, prior.state == "ready" {
                let next = (versions.map(\.revision).max() ?? 0) + 1
                versions.append(.init(revision: next, summary: prior.summary, decisions: prior.decisions,
                    openQuestions: prior.openQuestions, savedAt: prior.updatedAt, deviceID: deviceID))
            }
            let manualRegenerate = !automatic && prior?.state == "ready"
            var candidates: [SyncedTaskSnapshot] = manualRegenerate ? [] : (prior?.reviewCandidates ?? [])
            let reviewAdditions = (reviewingExisting ? reconciliation.newTasks : []) + reconciliation.reviewCandidates
            for add in reviewAdditions {
                let dupInTasks = existingTasks.contains { existing in
                    MeetingTaskDeduplicator.isDuplicate(
                        candidateTitle: add.snapshot.text,
                        candidateOwner: add.snapshot.owner,
                        existingTitle: existing.text,
                        existingOwner: existing.owner
                    )
                }
                let dupInCandidates = candidates.contains { existing in
                    MeetingTaskDeduplicator.isDuplicate(
                        candidateTitle: add.snapshot.text,
                        candidateOwner: add.snapshot.owner,
                        existingTitle: existing.text,
                        existingOwner: existing.owner
                    )
                }
                if !dupInTasks && !dupInCandidates {
                    candidates.append(add.snapshot)
                }
            }
            let corePolicy = effectiveCoreOutcomePolicy(for: sid)
            let suppressDetails = corePolicy == .summaryOnly
            let summaryEdited = manualRegenerate || (prior?.summaryEdited ?? false)
            let decisionsEdited = manualRegenerate || (prior?.decisionsEdited ?? false)
            let questionsEdited = manualRegenerate || (prior?.questionsEdited ?? false)
            let resolvedDecisions = suppressDetails ? [] : ((!automatic || prior?.decisionsEdited != true) ? result.decisions : (prior?.decisions ?? []))
            let resolvedQuestions = suppressDetails ? [] : ((!automatic || prior?.questionsEdited != true) ? result.openQuestions : (prior?.openQuestions ?? []))
            let resolvedTasks = suppressDetails ? [] : mappedTasks
            let resolvedCandidates = suppressDetails ? [] : candidates
            let resolvedCanonicalUpdates = suppressDetails ? [] : reconciliation.canonicalUpdates
            let resolvedLinks = suppressDetails ? [] : reconciliation.links

            let newOutcome = IOSMeetingOutcomeItem(
                outcomeID: outcomeID,
                sessionID: sid,
                state: "ready",
                summary: (!automatic || prior?.summaryEdited != true) ? result.summary : (prior?.summary ?? ""),
                decisions: resolvedDecisions,
                openQuestions: resolvedQuestions,
                summaryEdited: summaryEdited,
                decisionsEdited: decisionsEdited,
                questionsEdited: questionsEdited,
                coverageSeconds: duration,
                writerTier: 1,
                versions: Array(versions.suffix(8)),
                reviewCandidates: resolvedCandidates,
                updatedAt: now
            )

            try await store.saveOutcome(newOutcome)
            if !reviewingExisting && !suppressDetails { try await store.replaceTasks(for: sid, tasks: resolvedTasks) }

            let syncedOutcome = SyncedMeetingOutcome(
                outcomeID: outcomeID,
                sessionID: sid,
                state: SyncValue("ready", version: v),
                summary: SyncValue(newOutcome.summary, version: v),
                decisions: SyncValue(newOutcome.decisions, version: v),
                openQuestions: SyncValue(newOutcome.openQuestions, version: v),
                summaryEdited: summaryEdited,
                decisionsEdited: decisionsEdited,
                questionsEdited: questionsEdited,
                coverageSeconds: duration,
                writerTier: 1,
                versions: newOutcome.versions,
                reviewCandidates: SyncValue(newOutcome.reviewCandidates, version: v),
                updatedAt: now,
                isDeleted: SyncValue(false, version: v)
            )
            replica.workspaceDoc.upsertOutcome(syncedOutcome)
            for t in reviewingExisting ? [] : resolvedTasks {
                let syncedTask = toSyncedTask(t, version: v)
                replica.workspaceDoc.upsertTask(syncedTask)
            }

            for update in resolvedCanonicalUpdates {
                if var existingTask = tasks.first(where: { $0.id == update.existingTaskID }) {
                    if let newStatus = update.newStatus {
                        existingTask.extended.workflowStatus = newStatus
                        if newStatus.isTerminalDone {
                            existingTask.done = true
                            existingTask.completedAt = existingTask.completedAt ?? update.historyEntry.observedAt
                            existingTask.reminderAt = nil
                        } else if existingTask.done && update.markDone == false {
                            existingTask.done = false
                            existingTask.completedAt = nil
                        }
                    }
                    if let dueDay = update.updatedDueDay, existingTask.dueDay == nil { existingTask.dueDay = dueDay }
                    if let dueAt = update.updatedDueAt, existingTask.dueAt == nil { existingTask.dueAt = dueAt }
                    existingTask.extended.appendContextNote(update.contextAddition)
                    existingTask.extended.appendHistory(update.historyEntry)
                    if let rule = existingTask.extended.reminderRule, rule.isEnabled {
                        existingTask.reminderAt = rule.nextFireDate(
                            after: now,
                            dueDay: existingTask.dueDay,
                            dueAt: existingTask.dueAt,
                            status: existingTask.extended.workflowStatus,
                            done: existingTask.done,
                            scheduledDiscussions: existingTask.extended.scheduledDiscussions
                        )
                    }
                    existingTask.updatedAt = now
                    try? await store.upsertTask(existingTask)
                    updateTaskInDocument(existingTask)
                }
            }
            if !resolvedLinks.isEmpty {
                try? await store.saveTaskLinks(resolvedLinks)
                for link in resolvedLinks {
                    replica.workspaceDoc.upsertTaskLink(link)
                }
            }

            if var updatedSession = try await store.session(sid) {
                updatedSession.outcomeClaim = OutcomeGenerationClaim(
                    ownerDeviceID: deviceID,
                    deviceKind: .ios,
                    claimedAt: now,
                    leaseExpiresAt: now.addingTimeInterval(60),
                    state: "ready"
                )
                try await store.upsertSession(updatedSession)
                upsertSessionIntoDoc(updatedSession, fieldChanges: .outcomeClaim)
            }

            await reloadFromStore()
            await reconcileTaskNotifications()
            scheduleSync(delayMilliseconds: 150)
            AppDiagnostics.log("meeting-summary-ready", diagnostic)

            let autoSyncAllowed = resolvedAutoExportOverrides(for: sid).autoSyncTasks ?? taskSync.preferences.autoSyncAfterMeetingOutcome
            if autoSyncAllowed && taskSync.preferences.anyProviderEnabled {
                let affectedIDs = Set(mappedTasks.map(\.id))
                    .union(reconciliation.canonicalUpdates.map(\.existingTaskID))
                if !affectedIDs.isEmpty {
                    Task { @MainActor [weak self] in
                        await self?.taskSync.runSync(explicitTaskIDs: affectedIDs, automaticTrigger: true)
                    }
                }
            }
        } catch {
            outcomeErrors[sid] = error.localizedDescription
            let failedAt = Date()
            if var updatedSession = try? await store.session(sid),
               updatedSession.outcomeClaim?.state != "ready" {
                updatedSession.outcomeClaim = OutcomeGenerationClaim(
                    ownerDeviceID: deviceID,
                    deviceKind: .ios,
                    claimedAt: failedAt,
                    leaseExpiresAt: failedAt,
                    state: "failed"
                )
                try? await store.upsertSession(updatedSession)
                upsertSessionIntoDoc(updatedSession, fieldChanges: .outcomeClaim)
                await reloadFromStore()
            }
            diagnostic["stage"] = stage
            switch error as? PortableOutcomeError {
            case .notConfigured: diagnostic["reason"] = "notConfigured"
            case .noMeetingContent: diagnostic["reason"] = "noMeetingContent"
            case .onDeviceUnavailable: diagnostic["reason"] = "onDeviceUnavailable"
            case .missingKey: diagnostic["reason"] = "missingKey"
            case .transport: diagnostic["reason"] = "transport"
            case .invalidResponse: diagnostic["reason"] = "invalidResponse"
            case .http(let status, let code, let parameter):
                diagnostic["reason"] = "http"
                diagnostic["httpStatus"] = status
                diagnostic["providerCode"] = code
                diagnostic["parameter"] = parameter
            case nil:
                let failure = error as NSError
                diagnostic["reason"] = error is CancellationError ? "cancelled" : "systemError"
                diagnostic["domain"] = failure.domain
                diagnostic["code"] = failure.code
            }
            AppDiagnostics.log("meeting-summary-error", diagnostic)
        }
    }

    private func outcomeDiagnosticConfiguration(_ configuration: PortableOutcomeConfiguration) -> [String: Any] {
        var fields: [String: Any] = ["provider": configuration.providerKind.rawValue]
        switch configuration.providerKind {
        case .preferMac, .appleOnDevice:
            fields["model"] = "system"
            fields["endpoint"] = "onDevice"
        case .openAI, .openRouter, .custom:
            let model = configuration.resolvedModel
            fields["endpoint"] = configuration.providerKind == .custom ? "configured" : "default"
            if !model.isEmpty {
                // Only export public-style model IDs. Custom and fine-tuned names can identify an organization.
                let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/")
                let isPublicID = configuration.providerKind != .custom && model.utf8.count <= 100
                    && model.unicodeScalars.allSatisfy { allowed.contains($0) }
                    && !model.split(separator: "/").contains { $0.lowercased().hasPrefix("sk-") }
                fields["model"] = isPublicID ? model : "configured"
            }
        }
        return fields
    }

    // MARK: - Notes, Edits, Tasks & Obsidian

    func noteDraft(for sessionID: UUID) -> String {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        if let draft = noteDrafts[sid] { return draft }
        return notesBySession[sid]?.markdown ?? ""
    }

    func updateNoteDraft(_ text: String, for sessionID: UUID) {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        noteDrafts[sid] = text
        dirtyNoteSessions.insert(sid)
        noteDebounceTasks[sid]?.cancel()
        noteDebounceTasks[sid] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.flushNote(sessionID: sid)
            self?.scheduleSync(delayMilliseconds: 300)
        }
    }

    func flushNotesNow() async {
        for sid in Array(dirtyNoteSessions) {
            await flushNote(sessionID: sid)
        }
    }

    private func flushNote(sessionID: UUID) async {
        noteDebounceTasks[sessionID]?.cancel()
        noteDebounceTasks[sessionID] = nil
        guard dirtyNoteSessions.remove(sessionID) != nil,
              let draft = noteDrafts[sessionID] else { return }
        if notesBySession[sessionID]?.markdown == draft { return }
        do {
            let noteID = notesBySession[sessionID]?.noteID ?? UUID()
            let saved = try await store.saveNote(sessionID: sessionID, noteID: noteID, markdown: draft)
            replica.workspaceDoc.saveNote(sessionID: sessionID, noteID: saved.noteID, markdown: saved.markdown, now: saved.updatedAt)
            var exported = replica.lastExportedNoteMarkdown ?? [:]
            exported[sessionID] = saved.markdown
            replica.lastExportedNoteMarkdown = exported
            await reloadFromStore()
        } catch {
            syncError = error.localizedDescription
        }
    }

    func renameSession(_ id: UUID, title: String) async {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var session = sessions.first(where: { $0.id == id }) else { return }
        session.title = clean
        session.hasTitleOverride = true
        session.updatedAt = Date()
        try? await store.upsertSession(session)
        upsertSessionIntoDoc(session, fieldChanges: .title)
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 200)
    }

    func deleteSession(_ id: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: id)
        lastPersistedEventsBySession.removeValue(forKey: sid)
        try? await store.deleteSession(sid)
        if var existing = replica.workspaceDoc.sessions[sid] {
            existing.isDeleted = SyncValue(true, version: replica.workspaceDoc.nextVersion())
            existing.updatedAt = Date()
            replica.workspaceDoc.upsertSession(existing)
        }
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 200)
    }

    func requestSaveInObsidian(sessionID: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard var session = sessions.first(where: { $0.id == sid }) else { return }
        let now = Date()
        session.manualObsidianSaveAt = now
        session.updatedAt = now
        try? await store.upsertSession(session)
        if var synced = replica.workspaceDoc.sessions[sid] {
            synced.manualObsidianSaveAt = SyncValue(now, version: replica.workspaceDoc.nextVersion())
            synced.updatedAt = now
            replica.workspaceDoc.upsertSession(synced)
        } else {
            upsertSessionIntoDoc(session, fieldChanges: .all)
        }
        await reloadFromStore()
        await synchronizeNow()
    }

    func saveEditedOutcome(sessionID: UUID, summary: String, decisions: [String], openQuestions: [String]) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let now = Date()
        var current = outcomesBySession[sid] ?? IOSMeetingOutcomeItem(
            outcomeID: UUID(), sessionID: sid, state: "ready", summary: "", decisions: [], openQuestions: [],
            summaryEdited: false, decisionsEdited: false, questionsEdited: false,
            coverageSeconds: 0, writerTier: 1, versions: [], reviewCandidates: [], updatedAt: now
        )
        let sumEdited = current.summaryEdited || current.summary != summary
        let decEdited = current.decisionsEdited || current.decisions != decisions
        let qEdited = current.questionsEdited || current.openQuestions != openQuestions
        current.state = "ready"
        current.summary = summary
        current.decisions = decisions
        current.openQuestions = openQuestions
        current.summaryEdited = sumEdited
        current.decisionsEdited = decEdited
        current.questionsEdited = qEdited
        current.updatedAt = now

        try? await store.saveOutcome(current)
        let existing = replica.workspaceDoc.outcomes[sid]
        let synced = SyncedMeetingOutcome(
            outcomeID: current.outcomeID,
            sessionID: sid,
            state: syncValue("ready", reusing: existing?.state),
            summary: syncValue(summary, reusing: existing?.summary),
            decisions: syncValue(decisions, reusing: existing?.decisions),
            openQuestions: syncValue(openQuestions, reusing: existing?.openQuestions),
            summaryEdited: sumEdited,
            decisionsEdited: decEdited,
            questionsEdited: qEdited,
            coverageSeconds: current.coverageSeconds,
            writerTier: max(current.writerTier, existing?.writerTier ?? 0),
            versions: current.versions,
            reviewCandidates: existing?.reviewCandidates ?? SyncValue(current.reviewCandidates, version: replica.workspaceDoc.nextVersion()),
            updatedAt: now,
            isDeleted: existing?.isDeleted ?? SyncValue(false, version: replica.workspaceDoc.nextVersion())
        )
        replica.workspaceDoc.upsertOutcome(synced)
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    func toggleTaskDone(_ taskID: UUID) async {
        guard var task = tasks.first(where: { $0.id == taskID }) else { return }
        let now = Date()
        task.done.toggle()
        task.completedAt = task.done ? now : nil
        if task.done { task.reminderAt = nil }
        task.extended.applyDoneFlag(task.done)
        task.updatedAt = now
        await updateTask(task)
    }

    @discardableResult
    func addTask(sessionID: UUID, text: String, owner: String, dueDay: String?, reminderAt: Date?) async -> (item: IOSMeetingTaskItem, created: Bool)? {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let cleanOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = tasks.first(where: { existing in
            existing.sessionID == sid
                && !existing.done
                && MeetingTaskDeduplicator.isDuplicate(
                    candidateTitle: clean,
                    candidateOwner: cleanOwner,
                    existingTitle: existing.text,
                    existingOwner: existing.owner
                )
        }) {
            return (existing, false)
        }
        let now = Date()
        let outcomeID = outcomesBySession[sid]?.outcomeID
            ?? tasks.first(where: { $0.sessionID == sid })?.outcomeID ?? UUID()
        let nextOrdinal = (tasks.filter { $0.sessionID == sid }.map(\.ordinal).max() ?? -1) + 1
        let item = IOSMeetingTaskItem(
            id: UUID(),
            sessionID: sid,
            outcomeID: outcomeID,
            ordinal: nextOrdinal,
            text: clean,
            owner: cleanOwner,
            assigneeID: nil,
            dueDay: dueDay,
            dueAt: nil,
            reminderAt: reminderAt,
            done: false,
            completedAt: nil,
            updatedAt: now
        )
        do {
            try await store.upsertTask(item)
            // Explicit local creation owns its parent metadata, including a
            // legacy session which has not yet reached the sync replica.
            if let session = try await store.session(sid), replica.workspaceDoc.sessions[sid] == nil {
                upsertSessionIntoDoc(session, fieldChanges: .all)
            }
        } catch { syncError = error.localizedDescription; return nil }
        let v = replica.workspaceDoc.nextVersion()
        let syncedTask = toSyncedTask(item, version: v)
        replica.workspaceDoc.upsertTask(syncedTask)
        do { try await persistReplicaCheckpoint() }
        catch { syncError = error.localizedDescription }
        await reloadFromStore()
        await reconcileTaskNotifications()
        scheduleSync(delayMilliseconds: 250)
        return (item, true)
    }

    @discardableResult
    func updateTask(_ task: IOSMeetingTaskItem) async -> Bool {
        let needsLocalParent = replica.workspaceDoc.tasks[task.id] == nil
        do {
            try await store.upsertTask(task)
            let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: task.sessionID)
            if needsLocalParent, let session = try await store.session(sid), replica.workspaceDoc.sessions[sid] == nil {
                upsertSessionIntoDoc(session, fieldChanges: .all)
            }
        } catch { syncError = error.localizedDescription; return false }
        updateTaskInDocument(task)
        do { try await persistReplicaCheckpoint() }
        catch { syncError = error.localizedDescription; return false }
        await reloadFromStore()
        await reconcileTaskNotifications()
        scheduleSync(delayMilliseconds: 250)
        return true
    }

    private func updateTaskInDocument(_ task: IOSMeetingTaskItem) {
        let existing = replica.workspaceDoc.tasks[task.id]
        if let existing {
            var synced = existing
            if synced.text.value != task.text { synced.text = SyncValue(task.text, version: replica.workspaceDoc.nextVersion()) }
            if synced.owner.value != task.owner { synced.owner = SyncValue(task.owner, version: replica.workspaceDoc.nextVersion()) }
            if synced.assigneeID.value != task.assigneeID { synced.assigneeID = SyncValue(task.assigneeID, version: replica.workspaceDoc.nextVersion()) }
            if synced.dueDay.value != task.dueDay { synced.dueDay = SyncValue(task.dueDay, version: replica.workspaceDoc.nextVersion()) }
            if synced.dueAt.value != task.dueAt { synced.dueAt = SyncValue(task.dueAt, version: replica.workspaceDoc.nextVersion()) }
            if synced.reminderAt.value != task.reminderAt { synced.reminderAt = SyncValue(task.reminderAt, version: replica.workspaceDoc.nextVersion()) }
            if synced.done.value != task.done { synced.done = SyncValue(task.done, version: replica.workspaceDoc.nextVersion()) }
            if synced.completedAt.value != task.completedAt { synced.completedAt = SyncValue(task.completedAt, version: replica.workspaceDoc.nextVersion()) }
            if synced.extended?.value != task.extended { synced.extended = SyncValue(task.extended, version: replica.workspaceDoc.nextVersion()) }
            synced.updatedAt = task.updatedAt
            replica.workspaceDoc.upsertTask(synced)
        } else {
            let v = replica.workspaceDoc.nextVersion()
            let syncedTask = toSyncedTask(task, version: v)
            replica.workspaceDoc.upsertTask(syncedTask)
        }
    }

    @discardableResult
    func deleteTask(_ taskID: UUID) async -> Bool {
        guard let task = tasks.first(where: { $0.id == taskID }) else { return true }
        let previous = replica.workspaceDoc.tasks[taskID]
        let version = replica.workspaceDoc.nextVersion()
        var synced = previous ?? toSyncedTask(task, version: version)
        synced.isDeleted = SyncValue(true, version: replica.workspaceDoc.nextVersion())
        synced.updatedAt = Date()
        replica.workspaceDoc.upsertTask(synced)
        do {
            // Persist the tombstone before removing the last local copy of the task.
            try await persistReplicaCheckpoint()
        } catch {
            // Roll back only this failed deletion. Keep any fields changed while
            // the checkpoint was in flight, and preserve an older tombstone.
            if previous?.isDeleted.value != true,
               var current = replica.workspaceDoc.tasks[taskID], current.isDeleted == synced.isDeleted {
                current.isDeleted = SyncValue(false, version: replica.workspaceDoc.nextVersion())
                replica.workspaceDoc.upsertTask(current)
            }
            syncError = error.localizedDescription
            return false
        }
        do { try await store.deleteTask(taskID) }
        catch {
            // The durable deletion is retried by recovery; do not resurrect it.
            syncError = error.localizedDescription
            return false
        }
        cancelTaskNotification(taskID)
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 250)
        return true
    }

    func setTaskArchived(_ taskID: UUID, archived: Bool) async {
        guard let task = tasks.first(where: { $0.id == taskID }), taskProfile.owns(task) else { return }
        let profileKey = taskProfile.profileID.isEmpty ? "default" : taskProfile.profileID
        let archivedDate: Date?
        do { archivedDate = try await store.setTaskArchived(taskID: taskID, profileID: profileKey, archived: archived) }
        catch { syncError = error.localizedDescription; return }
        if var synced = replica.workspaceDoc.tasks[taskID] {
            synced.archivedByProfile[profileKey] = SyncValue(archivedDate, version: replica.workspaceDoc.nextVersion())
            synced.updatedAt = Date()
            replica.workspaceDoc.upsertTask(synced)
        }
        do { try await persistReplicaCheckpoint() }
        catch { syncError = error.localizedDescription }
        await reloadFromStore()
        await reconcileTaskNotifications()
        scheduleSync(delayMilliseconds: 250)
    }

    func acceptReviewCandidate(_ snap: SyncedTaskSnapshot, sessionID: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        await addTask(sessionID: sid, text: snap.text, owner: snap.owner, dueDay: snap.dueDay, reminderAt: snap.reminderAt)
        await dismissReviewCandidate(snap.id, sessionID: sid)
    }

    func dismissReviewCandidate(_ snapID: UUID, sessionID: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard var outcome = outcomesBySession[sid] else { return }
        outcome.reviewCandidates.removeAll { $0.id == snapID }
        outcome.updatedAt = Date()
        try? await store.saveOutcome(outcome)
        if var synced = replica.workspaceDoc.outcomes[sid] {
            synced.reviewCandidates = SyncValue(outcome.reviewCandidates, version: replica.workspaceDoc.nextVersion())
            synced.updatedAt = outcome.updatedAt
            replica.workspaceDoc.upsertOutcome(synced)
        }
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 250)
    }

    private func migrateLegacyTaskProfileName() async {
        let key = "ios.workspace.taskProfileNameAliasMigrated"
        guard !preferences.bool(forKey: key) else { return }
        let profileID = taskProfile.profileID.isEmpty ? "default" : taskProfile.profileID
        // The old phone editor stored its primary name in assigneeID. Only migrate
        // a field authored on this phone; a Mac identity can be an opaque ID.
        if let stored = replica.workspaceDoc.taskProfiles[profileID],
           stored.assigneeID.version.device == deviceID,
           let name = stored.assigneeID.value, !name.isEmpty {
            var profile = taskProfile
            if profile.appendAliasIfMissing(name) { await saveTaskProfile(profile) }
        }
        preferences.set(true, forKey: key)
    }

    func saveTaskProfile(_ profile: IOSTaskProfile, lowPriorityInitialSeed: Bool = false) async {
        try? await store.saveTaskProfile(profile)
        let key = profile.profileID.isEmpty ? "default" : profile.profileID
        let existing = replica.workspaceDoc.taskProfiles[key]
        let assigneeVal: SyncValue<String?>
        let aliasesVal: SyncValue<[String]>
        if lowPriorityInitialSeed && existing == nil {
            let lowVersion = SyncVersion(counter: 0, device: deviceID)
            assigneeVal = SyncValue(profile.assigneeID, version: lowVersion)
            aliasesVal = SyncValue(profile.aliases, version: lowVersion)
        } else {
            assigneeVal = syncValue(profile.assigneeID, reusing: existing?.assigneeID)
            aliasesVal = syncValue(profile.aliases, reusing: existing?.aliases)
        }
        let synced = SyncedTaskProfile(
            profileID: key,
            assigneeID: assigneeVal,
            aliases: aliasesVal
        )
        replica.workspaceDoc.upsertTaskProfile(synced)
        await reloadFromStore()
        await reconcileTaskNotifications()
        scheduleSync(delayMilliseconds: 250)
    }

    @discardableResult
    func seedTaskProfileWithMeetingName(_ rawName: String) async -> Bool {
        let cleaned = IOSTaskProfile.cleanedAlias(rawName)
        guard !cleaned.isEmpty else { return false }
        let key = IOSTaskProfile.normalized(cleaned)
        var profile = (try? await store.taskProfile()) ?? taskProfile
        var seeded = Set(preferences.stringArray(forKey: Self.autoSeededTaskAliasesDefaultsKey) ?? [])
        if profile.aliases.contains(where: { IOSTaskProfile.normalized($0) == key }) {
            if seeded.insert(key).inserted {
                preferences.set(Array(seeded).sorted(), forKey: Self.autoSeededTaskAliasesDefaultsKey)
            }
            return false
        }
        guard !seeded.contains(key) else { return false }

        let wasEmpty = !profile.isConfigured
        guard profile.appendAliasIfMissing(cleaned) else { return false }
        seeded.insert(key)
        preferences.set(Array(seeded).sorted(), forKey: Self.autoSeededTaskAliasesDefaultsKey)
        await saveTaskProfile(profile, lowPriorityInitialSeed: wasEmpty && replica.workspaceDoc.taskProfiles.isEmpty)
        return true
    }

    // MARK: - Context Settings

    func settings(for scopeKey: String) -> SyncedMeetingContextSettings? {
        contextSettings[scopeKey] ?? replica.workspaceDoc.contextSettings[scopeKey]
    }

    func autoJoinOverride(seriesIDs: [String], roomKeys: [String]) -> Bool? {
        for sid in seriesIDs {
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let value = settings(for: "series:" + trimmed)?.autoJoin?.value {
                return value
            }
        }
        for key in roomKeys {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let value = settings(for: "room:" + trimmed)?.autoJoin?.value {
                return value
            }
        }
        return nil
    }

    struct ResolvedAutoFacilitatorConfiguration: Equatable {
        var skillID: String? = nil
        var presetID: String? = nil
        var engagementMode: AssistantEngagementMode? = nil
        var coreOutcomePolicy: CoreOutcomePolicy? = nil
        var exportDestinationID: UUID? = nil
        var routeEntireMeeting: Bool? = nil
    }

    func autoFacilitatorSkillID(seriesIDs: [String], roomKeys: [String]) -> String? {
        autoFacilitatorConfiguration(seriesIDs: seriesIDs, roomKeys: roomKeys).skillID
    }

    func autoFacilitatorConfiguration(seriesIDs: [String], roomKeys: [String]) -> ResolvedAutoFacilitatorConfiguration {
        func sanitized(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let slug = AssistantSkill.sanitizedSlug(from: raw)
            return slug.isEmpty ? nil : slug
        }
        var result = ResolvedAutoFacilitatorConfiguration()
        var scopes: [SyncedMeetingContextSettings] = []
        for sid in seriesIDs {
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let entry = settings(for: "series:" + trimmed) {
                scopes.append(entry)
            }
        }
        for key in roomKeys {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let entry = settings(for: "room:" + trimmed) {
                scopes.append(entry)
            }
        }
        if let allEntry = settings(for: "all") {
            scopes.append(allEntry)
        }
        for entry in scopes {
            if result.skillID == nil { result.skillID = sanitized(entry.autoFacilitatorSkillID?.value) }
            if result.presetID == nil { result.presetID = sanitized(entry.autoFacilitatorPresetID?.value) }
            if result.engagementMode == nil,
               let raw = entry.autoEngagementMode?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = AssistantEngagementMode(rawValue: raw) {
                result.engagementMode = parsed
            }
            if result.coreOutcomePolicy == nil,
               let raw = entry.coreOutcomePolicy?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = CoreOutcomePolicy(rawValue: raw) {
                result.coreOutcomePolicy = parsed
            }
            if result.exportDestinationID == nil,
               let raw = entry.exportDestinationID?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               let uuid = UUID(uuidString: raw) {
                result.exportDestinationID = uuid
            }
            if result.routeEntireMeeting == nil {
                result.routeEntireMeeting = entry.routeEntireMeeting?.value
            }
        }
        return result
    }

    func effectiveCoreOutcomePolicy(for sessionID: UUID) -> CoreOutcomePolicy {
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let session = sessions.first(where: { $0.id == canonical || $0.id == sessionID })
        let seriesIDs = [session?.externalSeriesID, session?.calendarSeriesID].compactMap { $0 }
        let roomKeys = [session?.invitation?.absoluteString, session?.roomIdentity].compactMap { $0 }
        let autoConfig = autoFacilitatorConfiguration(seriesIDs: seriesIDs, roomKeys: roomKeys)
        let exportOverride = resolvedAutoExportOverrides(for: canonical).coreOutcomePolicy
        let skillID = session?.dominantRole?.skillID ?? autoConfig.skillID
        let presetID = session?.dominantRole?.presetID ?? autoConfig.presetID
        let skill = skillID.flatMap { id in skillsController?.skills.first(where: { $0.id == id }) ?? DefaultAssistantSkills.skill(id: id) }
        let preset = presetID.flatMap { pid in skillsController?.presets.first(where: { $0.id == pid && (skillID == nil || $0.skillID == skillID) }) }
        return DominantRoleResolver.effectiveCoreOutcomePolicy(
            dominantRole: session?.dominantRole,
            skill: skill,
            preset: preset,
            perMeetingOverride: autoConfig.coreOutcomePolicy ?? exportOverride
        )
    }

    func resolvedAutoExportOverrides(seriesIDs: [String], roomKeys: [String]) -> MeetingAutoExportOverrides {
        var resolved = MeetingAutoExportOverrides()
        for sid in seriesIDs {
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let export = settings(for: "series:" + trimmed)?.autoExportSettings else { continue }
            resolved = resolved.mergingFallback(export.overrides)
        }
        for key in roomKeys {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let export = settings(for: "room:" + trimmed)?.autoExportSettings else { continue }
            resolved = resolved.mergingFallback(export.overrides)
        }
        return resolved
    }

    func resolvedAutoExportOverrides(for sessionID: UUID) -> MeetingAutoExportOverrides {
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard let session = sessions.first(where: { $0.id == canonical || $0.id == sessionID }) else {
            return .init()
        }
        let seriesIDs = [session.externalSeriesID, session.calendarSeriesID].compactMap { $0 }
        let roomKeys = [session.invitation?.absoluteString, session.roomIdentity].compactMap { $0 }
        return resolvedAutoExportOverrides(seriesIDs: seriesIDs, roomKeys: roomKeys)
    }

    func resolvedJiraBoardConfig(
        seriesIDs: [String] = [],
        roomKeys: [String] = [],
        defaultBoardURL: String,
        defaultProjectKey: String,
        lastBoardURL: String? = nil,
        jiraSettings: JiraConnectionSettings
    ) -> (boardURL: URL?, projectKeys: [String]) {
        func validBoardURL(_ raw: String?) -> URL? {
            guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !clean.isEmpty,
                  let url = URL(string: clean),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else { return nil }
            return url
        }

        let cleanSeries = seriesIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanRooms = roomKeys
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chosenURL: URL?
        for sid in cleanSeries {
            if let url = validBoardURL(settings(for: "series:" + sid)?.jiraBoardURL?.value) {
                chosenURL = url
                break
            }
        }
        if chosenURL == nil {
            for roomKey in cleanRooms {
                if let url = validBoardURL(settings(for: "room:" + roomKey)?.jiraBoardURL?.value) {
                    chosenURL = url
                    break
                }
            }
        }
        if chosenURL == nil {
            chosenURL = validBoardURL(defaultBoardURL)
                ?? validBoardURL(lastBoardURL)
                ?? jiraSettings.normalizedBaseURL
        }

        var chosenProjects: [String] = []
        for sid in cleanSeries {
            if let keys = settings(for: "series:" + sid)?.jiraProjectKeys?.value {
                let normalized = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: keys.joined(separator: ","))
                if !normalized.isEmpty {
                    chosenProjects = normalized
                    break
                }
            }
        }
        if chosenProjects.isEmpty {
            for roomKey in cleanRooms {
                if let keys = settings(for: "room:" + roomKey)?.jiraProjectKeys?.value {
                    let normalized = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: keys.joined(separator: ","))
                    if !normalized.isEmpty {
                        chosenProjects = normalized
                        break
                    }
                }
            }
        }
        if chosenProjects.isEmpty {
            let fallbackText = [defaultProjectKey, jiraSettings.cleanProjectKey]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ",")
            chosenProjects = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: fallbackText)
        }

        return (chosenURL, chosenProjects)
    }

    func resolvedJiraBoardConfig(
        for sessionID: UUID?,
        defaultBoardURL: String,
        defaultProjectKey: String,
        lastBoardURL: String? = nil,
        jiraSettings: JiraConnectionSettings
    ) -> (boardURL: URL?, projectKeys: [String]) {
        guard let sessionID else {
            return resolvedJiraBoardConfig(
                seriesIDs: [],
                roomKeys: [],
                defaultBoardURL: defaultBoardURL,
                defaultProjectKey: defaultProjectKey,
                lastBoardURL: lastBoardURL,
                jiraSettings: jiraSettings
            )
        }
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let session = sessions.first(where: { $0.id == canonical || $0.id == sessionID })
        let seriesIDs = [session?.externalSeriesID, session?.calendarSeriesID].compactMap { $0 }
        let roomKeys = [session?.invitation?.absoluteString, session?.roomIdentity].compactMap { $0 }
        let resolved = resolvedJiraBoardConfig(
            seriesIDs: seriesIDs,
            roomKeys: roomKeys,
            defaultBoardURL: defaultBoardURL,
            defaultProjectKey: defaultProjectKey,
            lastBoardURL: lastBoardURL,
            jiraSettings: jiraSettings
        )
        let sessionScopeCandidates = Array(Set(["session:" + canonical.uuidString, sessionID.uuidString, "session:" + sessionID.uuidString]))
        func validSessionURL(_ raw: String?) -> URL? {
            guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !clean.isEmpty,
                  let normalized = SyncedMeetingContextSettings.normalizedBoardURLString(from: clean),
                  let url = URL(string: normalized),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else { return nil }
            return url
        }
        let hasSeriesOrRoomURL = seriesIDs.contains { validSessionURL(settings(for: "series:" + $0)?.jiraBoardURL?.value) != nil }
            || roomKeys.contains { validSessionURL(settings(for: "room:" + $0)?.jiraBoardURL?.value) != nil }
        var finalURL = resolved.boardURL
        if !hasSeriesOrRoomURL {
            for key in sessionScopeCandidates {
                if let url = validSessionURL(settings(for: key)?.jiraBoardURL?.value) {
                    finalURL = url
                    break
                }
            }
        }
        let hasSeriesOrRoomProjects = seriesIDs.contains {
            !(settings(for: "series:" + $0)?.jiraProjectKeys?.value ?? []).isEmpty
        } || roomKeys.contains {
            !(settings(for: "room:" + $0)?.jiraProjectKeys?.value ?? []).isEmpty
        }
        var finalProjects = resolved.projectKeys
        if !hasSeriesOrRoomProjects {
            for key in sessionScopeCandidates {
                if let keys = settings(for: key)?.jiraProjectKeys?.value {
                    let normalized = SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: keys.joined(separator: ","))
                    if !normalized.isEmpty {
                        finalProjects = normalized
                        break
                    }
                }
            }
        }
        return (finalURL, finalProjects)
    }

    func saveDefaultTransitionMode(_ mode: IOSSameRoomTransitionMode) async {
        let current = settings(for: "all")
        await saveContextSettings(
            scopeKey: "all",
            scopeKind: .allMeetings,
            title: L("All my meetings"),
            sameRoomTransition: mode.rawValue,
            about: current?.about?.value,
            matters: current?.matters?.value,
            never: current?.never?.value,
            people: current?.people?.value
        )
    }

    func saveContextSettings(
        scopeKey: String,
        scopeKind: SyncedMeetingContextSettings.ScopeKind,
        title: String,
        sameRoomTransition: String?,
        about: String?,
        matters: String?,
        never: String?,
        people: [String]?,
        autoJoin: Bool? = nil,
        updateAutoJoin: Bool = false,
        autoFacilitatorSkillID: String? = nil,
        updateAutoFacilitatorSkillID: Bool = false,
        autoFacilitatorPresetID: String? = nil,
        updateAutoFacilitatorPresetID: Bool = false,
        autoEngagementMode: String? = nil,
        updateAutoEngagementMode: Bool = false,
        coreOutcomePolicy: String? = nil,
        updateCoreOutcomePolicy: Bool = false,
        exportDestinationID: String? = nil,
        updateExportDestinationID: Bool = false,
        routeEntireMeeting: Bool? = nil,
        updateRouteEntireMeeting: Bool = false,
        jiraBoardURL: String? = nil,
        updateJiraBoardURL: Bool = false,
        jiraProjectKeys: [String]? = nil,
        updateJiraProjectKeys: Bool = false,
        autoExportOverrides: MeetingAutoExportOverrides? = nil,
        updateAutoExportOverrides: Bool = false
    ) async {
        await loadReplicaFromDiskIfNeeded()
        let existing = replica.workspaceDoc.contextSettings[scopeKey]
        func scalar<V: Equatable>(_ value: V, _ prev: SyncValue<V>?) -> SyncValue<V> {
            if let prev, prev.value == value { return prev }
            return SyncValue(value, version: replica.workspaceDoc.nextVersion())
        }
        func nullableScalar<V: Equatable>(_ value: V?, _ prev: SyncValue<V?>?) -> SyncValue<V?>? {
            if value == nil && prev == nil { return nil }
            return scalar(value, prev)
        }
        func opt(_ value: String?, _ prev: SyncValue<String>?) -> SyncValue<String>? {
            if let value { return scalar(value, prev) }
            guard prev != nil else { return nil }
            return scalar("", prev)
        }
        func optArray<E: Equatable>(_ value: [E]?, _ prev: SyncValue<[E]>?) -> SyncValue<[E]>? {
            if let value { return scalar(value, prev) }
            guard prev != nil else { return nil }
            return scalar([], prev)
        }
        let nextAutoJoin = updateAutoJoin ? nullableScalar(autoJoin, existing?.autoJoin) : existing?.autoJoin
        let sanitizedSkill = autoFacilitatorSkillID.flatMap { raw -> String? in
            let slug = AssistantSkill.sanitizedSlug(from: raw)
            return slug.isEmpty ? nil : slug
        }
        let nextAutoSkill = updateAutoFacilitatorSkillID
            ? nullableScalar(sanitizedSkill, existing?.autoFacilitatorSkillID)
            : existing?.autoFacilitatorSkillID
        let sanitizedPreset = autoFacilitatorPresetID.flatMap { raw -> String? in
            let slug = AssistantSkill.sanitizedSlug(from: raw)
            return slug.isEmpty ? nil : slug
        }
        let nextAutoPreset = updateAutoFacilitatorPresetID
            ? nullableScalar(sanitizedPreset, existing?.autoFacilitatorPresetID)
            : existing?.autoFacilitatorPresetID
        let trimmedAutoMode = autoEngagementMode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextAutoMode = updateAutoEngagementMode
            ? nullableScalar(trimmedAutoMode.flatMap { $0.isEmpty ? nil : $0 }, existing?.autoEngagementMode)
            : existing?.autoEngagementMode
        let trimmedPolicy = coreOutcomePolicy?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextPolicy = updateCoreOutcomePolicy
            ? nullableScalar(trimmedPolicy.flatMap { $0.isEmpty ? nil : $0 }, existing?.coreOutcomePolicy)
            : existing?.coreOutcomePolicy
        let trimmedDestID = exportDestinationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextDestID = updateExportDestinationID
            ? nullableScalar(trimmedDestID.flatMap { $0.isEmpty ? nil : $0 }, existing?.exportDestinationID)
            : existing?.exportDestinationID
        let nextRouteEntire = updateRouteEntireMeeting
            ? nullableScalar(routeEntireMeeting, existing?.routeEntireMeeting)
            : existing?.routeEntireMeeting

        let cleanedBoard = jiraBoardURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBoard = cleanedBoard.flatMap { SyncedMeetingContextSettings.normalizedBoardURLString(from: $0) }
        let nextBoardURL = updateJiraBoardURL
            ? nullableScalar(normalizedBoard, existing?.jiraBoardURL)
            : existing?.jiraBoardURL

        let normalizedProjects = jiraProjectKeys.map {
            SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: $0.joined(separator: ","))
        }
        let cleanProjects = (normalizedProjects?.isEmpty == false) ? normalizedProjects : nil
        let nextProjectKeys = updateJiraProjectKeys
            ? nullableScalar(cleanProjects, existing?.jiraProjectKeys)
            : existing?.jiraProjectKeys

        let nextAutoExport: SyncedMeetingAutoExportSettings?
        if updateAutoExportOverrides, let overrides = autoExportOverrides {
            let oldExport = existing?.autoExportSettings
            if overrides.isEmpty && oldExport == nil {
                nextAutoExport = nil
            } else {
                nextAutoExport = SyncedMeetingAutoExportSettings(
                    autoExport: nullableScalar(overrides.autoExport, oldExport?.autoExport),
                    includeTranscript: nullableScalar(overrides.includeTranscript, oldExport?.includeTranscript),
                    includeSummary: nullableScalar(overrides.includeSummary, oldExport?.includeSummary),
                    includeNotes: nullableScalar(overrides.includeNotes, oldExport?.includeNotes),
                    includeTasks: nullableScalar(overrides.includeTasks, oldExport?.includeTasks),
                    includeDecisions: nullableScalar(overrides.includeDecisions, oldExport?.includeDecisions),
                    includeQuestions: nullableScalar(overrides.includeQuestions, oldExport?.includeQuestions),
                    autoGenerateSummary: nullableScalar(overrides.autoGenerateSummary, oldExport?.autoGenerateSummary),
                    autoSyncTasks: nullableScalar(overrides.autoSyncTasks, oldExport?.autoSyncTasks)
                )
            }
        } else {
            nextAutoExport = existing?.autoExportSettings
        }

        let updated = SyncedMeetingContextSettings(
            scopeKey: scopeKey,
            scopeKind: scopeKind,
            title: scalar(title, existing?.title),
            sameRoomTransition: scalar(sameRoomTransition, existing?.sameRoomTransition),
            attentionMode: existing?.attentionMode,
            urgency: existing?.urgency,
            suggestReplies: existing?.suggestReplies,
            about: opt(about, existing?.about),
            matters: opt(matters, existing?.matters),
            never: opt(never, existing?.never),
            people: optArray(people, existing?.people),
            defaultReminderOverride: existing?.defaultReminderOverride,
            autoJoin: nextAutoJoin,
            autoFacilitatorSkillID: nextAutoSkill,
            autoFacilitatorPresetID: nextAutoPreset,
            autoEngagementMode: nextAutoMode,
            coreOutcomePolicy: nextPolicy,
            exportDestinationID: nextDestID,
            routeEntireMeeting: nextRouteEntire,
            jiraBoardURL: nextBoardURL,
            jiraProjectKeys: nextProjectKeys,
            autoExportSettings: nextAutoExport,
            guidanceRules: existing?.guidanceRules ?? [:]
        )
        replica.workspaceDoc.upsertContextSettings(updated)
        try? await store.saveContextSettings(updated)
        try? await persistReplicaCheckpoint()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    func saveContextAttentionMode(
        _ attentionMode: String?,
        scopeKey: String,
        scopeKind: SyncedMeetingContextSettings.ScopeKind,
        title: String
    ) async {
        await loadReplicaFromDiskIfNeeded()
        let existing = replica.workspaceDoc.contextSettings[scopeKey]
        let version = replica.workspaceDoc.nextVersion()
        let titleBox: SyncValue<String> = {
            if let prev = existing?.title, prev.value == title { return prev }
            return SyncValue(title, version: version)
        }()
        let updated = SyncedMeetingContextSettings(
            scopeKey: scopeKey,
            scopeKind: scopeKind,
            title: titleBox,
            sameRoomTransition: existing?.sameRoomTransition,
            attentionMode: SyncValue(attentionMode, version: replica.workspaceDoc.nextVersion()),
            urgency: existing?.urgency,
            suggestReplies: existing?.suggestReplies,
            about: existing?.about,
            matters: existing?.matters,
            never: existing?.never,
            people: existing?.people,
            defaultReminderOverride: existing?.defaultReminderOverride,
            autoJoin: existing?.autoJoin,
            autoFacilitatorSkillID: existing?.autoFacilitatorSkillID,
            autoFacilitatorPresetID: existing?.autoFacilitatorPresetID,
            autoEngagementMode: existing?.autoEngagementMode,
            coreOutcomePolicy: existing?.coreOutcomePolicy,
            exportDestinationID: existing?.exportDestinationID,
            routeEntireMeeting: existing?.routeEntireMeeting,
            jiraBoardURL: existing?.jiraBoardURL,
            jiraProjectKeys: existing?.jiraProjectKeys,
            autoExportSettings: existing?.autoExportSettings,
            guidanceRules: existing?.guidanceRules ?? [:]
        )
        replica.workspaceDoc.upsertContextSettings(updated)
        try? await store.saveContextSettings(updated)
        try? await persistReplicaCheckpoint()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    func addGuidanceRule(
        _ text: String,
        scopeKey: String,
        scopeKind: SyncedMeetingContextSettings.ScopeKind,
        title: String
    ) async {
        await loadReplicaFromDiskIfNeeded()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let fallbackV = replica.workspaceDoc.nextVersion()
        var current = replica.workspaceDoc.contextSettings[scopeKey] ?? SyncedMeetingContextSettings(
            scopeKey: scopeKey, scopeKind: scopeKind, title: SyncValue(title, version: fallbackV)
        )
        guard !current.guidanceRules.values.contains(where: { !$0.value.deleted && $0.value.text == clean }) else { return }
        let ruleID = UUID()
        current.guidanceRules[ruleID] = SyncValue(SyncedGuidanceRule(id: ruleID, text: clean), version: replica.workspaceDoc.nextVersion())
        replica.workspaceDoc.upsertContextSettings(current)
        try? await store.saveContextSettings(current)
        persistReplica()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    func removeGuidanceRule(id: UUID, scopeKey: String) async {
        await loadReplicaFromDiskIfNeeded()
        guard var current = replica.workspaceDoc.contextSettings[scopeKey],
              var rule = current.guidanceRules[id]?.value else { return }
        rule.deleted = true
        current.guidanceRules[id] = SyncValue(rule, version: replica.workspaceDoc.nextVersion())
        replica.workspaceDoc.upsertContextSettings(current)
        try? await store.saveContextSettings(current)
        persistReplica()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    // MARK: - Transcripts & Archive

    private struct DerivedHistoryCache {
        let replicaRevision: UInt64
        let viewModelVersion: UInt64
        let historySessions: [IOSMeetingSessionItem]
        let meaningfulHistorySessions: [IOSMeetingSessionItem]
        let sourcesByHistoryID: [UUID: [IOSMeetingSessionItem]]
        let openTaskCountsBySession: [UUID: Int]
        let relatedIDsByCanonical: [UUID: [UUID]]
    }

    private func derivedHistoryCache() -> DerivedHistoryCache {
        if let cached = derivedHistoryCacheStorage,
           cached.replicaRevision == replicaRevision,
           cached.viewModelVersion == viewModelVersion {
            return cached
        }
        let workspaceDoc = replica.workspaceDoc
        let visibleIDs = Set(sessions.map(\.id))
        var historySessions: [IOSMeetingSessionItem] = []
        historySessions.reserveCapacity(sessions.count)
        var sourcesByHistoryID: [UUID: [IOSMeetingSessionItem]] = [:]
        var relatedIDsByCanonical: [UUID: [UUID]] = [:]

        for sid in workspaceDoc.sessions.keys {
            let canonical = workspaceDoc.resolveCanonicalSessionID(for: sid)
            relatedIDsByCanonical[canonical, default: []].append(sid)
        }
        for session in sessions {
            let historyID = workspaceDoc.resolveHistorySessionID(for: session.id, visibleIDs: visibleIDs)
            sourcesByHistoryID[historyID, default: []].append(session)
            if historyID == session.id {
                historySessions.append(session)
            }
        }

        var taskCountsBySession: [UUID: Int] = [:]
        var openTaskCountsBySession: [UUID: Int] = [:]
        for task in tasks {
            taskCountsBySession[task.sessionID, default: 0] += 1
            if !task.done {
                openTaskCountsBySession[task.sessionID, default: 0] += 1
            }
        }

        var canonicalSnapshotMatches: Set<UUID> = []
        for sid in snapshotSessionIDs {
            canonicalSnapshotMatches.insert(workspaceDoc.resolveCanonicalSessionID(for: sid))
        }

        var chunksByCanonicalStorage: [UUID: [SyncedTranscriptChunk]]?
        func chunks(for canonicalID: UUID) -> [SyncedTranscriptChunk] {
            if chunksByCanonicalStorage == nil {
                var grouped: [UUID: [SyncedTranscriptChunk]] = [:]
                for chunk in workspaceDoc.transcriptChunks.values where !chunk.isDeleted && !chunk.events.isEmpty {
                    let sid = workspaceDoc.resolveCanonicalSessionID(for: chunk.sessionID)
                    grouped[sid, default: []].append(chunk)
                }
                chunksByCanonicalStorage = grouped
            }
            return chunksByCanonicalStorage?[canonicalID] ?? []
        }

        let meaningfulHistorySessions = historySessions.filter { session in
            let sources = sourcesByHistoryID[session.id] ?? [session]
            return sources.contains { src in
                let canonicalID = workspaceDoc.resolveCanonicalSessionID(for: src.id)
                let note = notesBySession[src.id]
                let outcome = outcomesBySession[src.id]
                let isFailedOutcome = outcome?.state == "failed" || outcomeErrors[src.id] != nil
                let hasFailedWithInput = isFailedOutcome && chunks(for: canonicalID).contains { chunk in
                    chunk.events.contains { event in
                        (event.kind == "transcript" || event.kind == "chat") &&
                        !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                }
                let hasSnapshots = snapshotSessionIDs.contains(src.id) || canonicalSnapshotMatches.contains(canonicalID)
                let hasExperts = !(expertBlocksBySession[src.id]?.filter { !$0.isDeleted.value }.isEmpty ?? true)
                let input = MeetingMeaningfulnessInput(
                    hasNotes: note?.isEmpty == false,
                    notePreview: note?.markdown,
                    outcomeSummary: outcome?.summary,
                    decisionsCount: outcome?.decisions.count ?? 0,
                    tasksCount: taskCountsBySession[src.id] ?? 0,
                    openQuestionsCount: outcome?.openQuestions.count ?? 0,
                    isGeneratingOutcome: generatingSessionIDs.contains(src.id) || outcome?.state == "pending",
                    hasFailedOutcomeWithInput: hasFailedWithInput,
                    hasSnapshots: hasSnapshots,
                    hasExpertBlocks: hasExperts,
                    isGeneratingExpertBlock: generatingExpertSessionIDs.contains(src.id)
                )
                return MeetingContentMeaningfulness.isMeaningful(input) {
                    let sessionChunks = chunks(for: canonicalID)
                    return AnySequence<String> {
                        var chunkIndex = 0
                        var eventIndex = 0
                        return AnyIterator {
                            while chunkIndex < sessionChunks.count {
                                let events = sessionChunks[chunkIndex].events
                                if eventIndex < events.count {
                                    let event = events[eventIndex]
                                    eventIndex += 1
                                    if event.kind == "transcript" || event.kind == "chat" {
                                        let trimmed = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !trimmed.isEmpty {
                                            return trimmed
                                        }
                                    }
                                } else {
                                    chunkIndex += 1
                                    eventIndex = 0
                                }
                            }
                            return nil
                        }
                    }
                }
            }
        }

        let built = DerivedHistoryCache(
            replicaRevision: replicaRevision,
            viewModelVersion: viewModelVersion,
            historySessions: historySessions,
            meaningfulHistorySessions: meaningfulHistorySessions,
            sourcesByHistoryID: sourcesByHistoryID,
            openTaskCountsBySession: openTaskCountsBySession,
            relatedIDsByCanonical: relatedIDsByCanonical
        )
        derivedHistoryCacheStorage = built
        return built
    }

    var historySessions: [IOSMeetingSessionItem] {
        derivedHistoryCache().historySessions
    }

    var openTaskCountsBySession: [UUID: Int] {
        derivedHistoryCache().openTaskCountsBySession
    }

    func visibleHistorySessions(includeEmpty: Bool) -> [IOSMeetingSessionItem] {
        let cache = derivedHistoryCache()
        return includeEmpty ? cache.historySessions : cache.meaningfulHistorySessions
    }

    func linkedHistorySources(for id: UUID) -> [IOSMeetingSessionItem] {
        (derivedHistoryCache().sourcesByHistoryID[id] ?? []).filter { $0.id != id }
    }

    func calendarAssociation(for sessionID: UUID) -> MeetingCalendarAssociation? {
        let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        return replica.workspaceDoc.sessions[canonical]?.calendarAssociation?.value
    }

    func historyTranscriptForDisplay(sessionID: UUID) async -> (events: [SyncedTranscriptEvent], isLocalArchiveOnly: Bool) {
        let sources = linkedHistorySources(for: sessionID)
        guard !sources.isEmpty else { return await transcriptForDisplay(sessionID: sessionID) }
        var perSource: [[SyncedTranscriptEvent]] = []
        perSource.reserveCapacity(1 + sources.count)
        var archiveOnly = true
        for id in [sessionID] + sources.map(\.id) {
            let (events, local) = await transcriptForDisplay(sessionID: id)
            if !events.isEmpty { archiveOnly = archiveOnly && local }
            perSource.append(events)
        }
        let merged = await Task.detached(priority: .userInitiated) {
            var byID: [String: SyncedTranscriptEvent] = [:]
            for events in perSource {
                for event in events {
                    let older = byID[event.id]
                    var preferred = older.map { $0.revisions.count > event.revisions.count ? $0 : event } ?? event
                    preferred.isBookmarked = event.isBookmarked || older?.isBookmarked == true
                    byID[event.id] = preferred
                }
            }
            return byID.values.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        }.value
        return (merged, archiveOnly)
    }

    func hasLocalOnlyTranscript(sessionID: UUID) async -> Bool {
        let sources = linkedHistorySources(for: sessionID)
        let targetIDs = [sessionID] + sources.map(\.id)
        let doc = replica.workspaceDoc
        let retention = syncPreferences.transcriptRetention
        let retentionInterval = retention.timeInterval
        let now = Date()
        var startedAtByCanonical: [UUID: Date] = [:]
        var canonicals: [UUID] = []
        for id in targetIDs {
            let sid = doc.resolveCanonicalSessionID(for: id)
            if !canonicals.contains(sid) {
                canonicals.append(sid)
                startedAtByCanonical[sid] = sessions.first(where: { $0.id == sid })?.startedAt ?? now
            }
        }
        let targetCanonicalSet = Set(canonicals)
        let chunkCheck = await Task.detached(priority: .utility) { () -> (hasAnyByCanonical: Set<UUID>, hasSpeechByCanonical: Set<UUID>) in
            var hasAny: Set<UUID> = []
            var hasSpeech: Set<UUID> = []
            for chunk in doc.transcriptChunks.values where !chunk.isDeleted && !chunk.events.isEmpty {
                let sid = doc.resolveCanonicalSessionID(for: chunk.sessionID)
                guard targetCanonicalSet.contains(sid) else { continue }
                hasAny.insert(sid)
                if !hasSpeech.contains(sid) && chunk.events.contains(where: { $0.kind == "transcript" }) {
                    hasSpeech.insert(sid)
                }
            }
            return (hasAny, hasSpeech)
        }.value

        var hasAnyNonEmptySource = false
        var allNonEmptySourcesLocalOnly = true
        var hasAnySpeechEvent = false

        for sid in canonicals {
            if chunkCheck.hasAnyByCanonical.contains(sid) {
                hasAnyNonEmptySource = true
                if chunkCheck.hasSpeechByCanonical.contains(sid) {
                    hasAnySpeechEvent = true
                }
                let startedAt = startedAtByCanonical[sid] ?? now
                let agedOut = retentionInterval.map { now.timeIntervalSince(startedAt) > $0 } ?? (retention == .off)
                if !agedOut {
                    allNonEmptySourcesLocalOnly = false
                }
                continue
            }
            let local = (try? await store.loadTranscriptEvents(sessionID: sid)) ?? []
            if !local.isEmpty {
                hasAnyNonEmptySource = true
                if local.contains(where: { $0.kind == "transcript" }) {
                    hasAnySpeechEvent = true
                }
                continue
            }
            if let archived = await archiveStore.loadTranscript(sessionID: sid), !archived.isEmpty {
                hasAnyNonEmptySource = true
                if archived.contains(where: { $0.kind == "transcript" }) {
                    hasAnySpeechEvent = true
                }
            }
        }
        return hasAnyNonEmptySource && allNonEmptySourcesLocalOnly && hasAnySpeechEvent
    }

    func transcriptForDisplay(sessionID: UUID) async -> (events: [SyncedTranscriptEvent], isLocalArchiveOnly: Bool) {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let workspaceDoc = replica.workspaceDoc
        let merged = await Task.detached(priority: .userInitiated) {
            workspaceDoc.mergedTranscript(for: sid)
        }.value
        let retentionInterval = syncPreferences.transcriptRetention.timeInterval
        let startedAt = sessions.first(where: { $0.id == sid })?.startedAt ?? Date()
        let agedOut = retentionInterval.map { Date().timeIntervalSince(startedAt) > $0 } ?? (syncPreferences.transcriptRetention == .off)

        if !merged.isEmpty {
            return (merged, agedOut)
        }
        let local = (try? await store.loadTranscriptEvents(sessionID: sid)) ?? []
        if !local.isEmpty {
            return (local, true)
        }
        if let archived = await archiveStore.loadTranscript(sessionID: sid), !archived.isEmpty {
            return (archived, true)
        }
        return ([], agedOut)
    }

    func refreshArchiveStats() async {
        archiveStats = await archiveStore.stats()
    }

    func exportArchiveBundle(to directory: URL) async throws -> Int {
        var payload: [(session: SyncedMeetingSession, events: [SyncedTranscriptEvent])] = []
        for item in sessions {
            let (events, _) = await transcriptForDisplay(sessionID: item.id)
            guard !events.isEmpty else { continue }
            if let synced = replica.workspaceDoc.sessions[item.id] {
                payload.append((synced, events))
            }
        }
        let count = try await archiveStore.exportBundle(sessions: payload, to: directory)
        await refreshArchiveStats()
        return count
    }

    func importArchiveBundle(from directory: URL) async throws -> Int {
        let docs = try await archiveStore.importBundle(from: directory)
        for doc in docs {
            try? await store.appendTranscriptEvents(sessionID: doc.sessionID, events: doc.events)
        }
        await refreshArchiveStats()
        return docs.count
    }

    // MARK: - Search & Config

    func search(query: String) async -> [IOSWorkspaceSearchHit] {
        (try? await store.search(query: query)) ?? []
    }

    func readAPIKey(for kind: PortableOutcomeProviderKind) -> String {
        keychain.read(kind: kind) ?? ""
    }

    func hasAPIKey(for kind: PortableOutcomeProviderKind) -> Bool {
        !(keychain.read(kind: kind)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func saveAPIKey(_ value: String, for kind: PortableOutcomeProviderKind) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            _ = keychain.delete(kind: kind)
        } else {
            _ = keychain.write(clean, kind: kind)
        }
        objectWillChange.send()
    }

    // MARK: - Sync Engine

    func scheduleSync(
        zones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases),
        delayMilliseconds: Int = 500,
        userInitiated: Bool = false
    ) {
        // Local edits must survive relaunch even when iCloud is disabled or offline.
        persistReplica()
        guard syncPreferences.enabled else { return }
        if userInitiated {
            isManualSyncing = true
            deferredForActiveMeeting = false
            deferredZones.removeAll()
        } else if hasActiveMeeting() {
            deferredForActiveMeeting = true
            deferredZones.formUnion(zones)
            return
        }
        pendingZones.formUnion(zones)
        let gateUntil = userInitiated ? .distantPast : (backoffGate?.backoffUntil() ?? .distantPast)
        let earliestAllowed = max(cloudBackoffUntil, gateUntil)
        let remainingMs = userInitiated ? 0 : max(0, Int(ceil(earliestAllowed.timeIntervalSinceNow * 1000)))
        let effectiveDelay = userInitiated ? 0 : max(delayMilliseconds, remainingMs)
        pendingSyncTask?.cancel()
        pendingSyncTask = Task { @MainActor [weak self] in
            if effectiveDelay > 0 {
                try? await Task.sleep(for: .milliseconds(effectiveDelay))
            }
            guard !Task.isCancelled, let self else { return }
            if !userInitiated && self.hasActiveMeeting() {
                self.deferredForActiveMeeting = true
                self.deferredZones.formUnion(self.pendingZones)
                self.pendingZones.removeAll()
                return
            }
            await self.synchronizeNow(zones: zones, userInitiated: userInitiated)
        }
    }

    func requestManualSync() {
        cloudBackoffUntil = .distantPast
        backoffGate?.recordSuccess()
        deferredForActiveMeeting = false
        deferredZones.removeAll()
        Task { @MainActor [weak self] in
            await self?.synchronizeNow(zones: Set(SyncZoneKind.allCases), userInitiated: true)
        }
    }

    func noteActiveMeetingsChanged() {
        guard !hasActiveMeeting() else { return }
        if deferredForActiveMeeting {
            let zones = deferredZones.isEmpty ? Set(SyncZoneKind.allCases) : deferredZones
            deferredForActiveMeeting = false
            deferredZones.removeAll()
            scheduleSync(zones: zones, delayMilliseconds: 400)
        }
        if !deferredOutcomeSessionIDs.isEmpty {
            let queued = deferredOutcomeSessionIDs
            deferredOutcomeSessionIDs.removeAll()
            Task { @MainActor [weak self] in
                for sid in queued {
                    guard let self else { return }
                    if self.hasActiveMeeting() {
                        self.enqueueDeferredOutcome(sid)
                        continue
                    }
                    await self.coordinateOutcomeAfterLeave(sessionID: sid)
                }
            }
        }
    }

    func synchronizeNow(
        zones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases),
        userInitiated: Bool = false
    ) async {
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        pendingZones.formUnion(zones)
        if userInitiated {
            isManualSyncing = true
            deferredForActiveMeeting = false
            deferredZones.removeAll()
        }
        if let active = activeSyncTask {
            needsAnotherPass = true
            await active.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSyncLoop()
        }
        activeSyncTask = task
        await task.value
        activeSyncTask = nil
    }

    func clearCloudData() async throws {
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        pendingZones.removeAll()
        deferredForActiveMeeting = false
        deferredZones.removeAll()
        needsAnotherPass = false
        let inFlight = activeSyncTask
        inFlight?.cancel()
        _ = await inFlight?.value
        activeSyncTask = nil
        for transportClear in [
            { () async throws in
                let s = try await self.libraryTransport.connect()
                try await self.libraryTransport.clear(session: s)
            },
            { () async throws in
                let s = try await self.transcriptTransport.connect()
                try await self.transcriptTransport.clear(session: s)
            },
            { () async throws in
                let s = try await self.scheduleTransport.connect()
                try await self.scheduleTransport.clear(session: s)
            }
        ] {
            do { try await transportClear() } catch CloudZoneError.noAccount, CloudZoneError.restricted {}
        }
        replica.libraryToken = nil
        replica.transcriptToken = nil
        replica.scheduleToken = nil
        replica.zoneGenerations.removeAll()
        replica.acknowledgedLibraryDigests.removeAll()
        replica.acknowledgedTranscriptDigests.removeAll()
        replica.acknowledgedScheduleDigests.removeAll()
        replica.lastExportedAssistantBaseline = nil
        calendar?.applyRemoteSchedule([], localDeviceID: deviceID)
        persistReplica()
    }

    private func handleSyncPassError(
        _ error: Error,
        pass: String,
        unresolvedPassError: inout String?
    ) -> Bool {
        syncError = error.localizedDescription
        let ns = error as NSError
        var fields: [String: Any] = ["pass": pass, "domain": ns.domain, "code": ns.code]
        if let retryAfter = CloudKitRateLimit.retryAfter(for: error, consecutiveFailures: consecutiveCloudBackoffs + 1) {
            consecutiveCloudBackoffs += 1
            let gateDelay = backoffGate?.recordRateLimit(for: error) ?? 0
            let effectiveDelay = max(retryAfter, gateDelay)
            let until = Date().addingTimeInterval(effectiveDelay)
            cloudBackoffUntil = max(cloudBackoffUntil, until)
            fields["retryAfter"] = Int(effectiveDelay.rounded())
            AppDiagnostics.log("workspace-sync-error", fields)
            return true
        }
        if !CloudKitRateLimit.isTransientSyncError(error) {
            unresolvedPassError = unresolvedPassError ?? error.localizedDescription
        }
        AppDiagnostics.log("workspace-sync-error", fields)
        return false
    }

    private func runSyncLoop() async {
        await loadReplicaFromDiskIfNeeded()
        if sessions.isEmpty {
            await reloadFromStore()
        }
        isSyncing = true
        defer {
            isSyncing = false
            isManualSyncing = false
        }

        repeat {
            let passStartedAt = ProcessInfo.processInfo.systemUptime
            needsAnotherPass = false
            let runZones = pendingZones.isEmpty ? Set(SyncZoneKind.allCases) : pendingZones
            pendingZones.removeAll()
            guard syncPreferences.enabled else {
                calendar?.applyRemoteSchedule([], localDeviceID: deviceID)
                consecutiveUnresolvedFailures = 0
                firstUnresolvedFailureAt = nil
                hasProlongedSyncFailure = false
                break
            }
            let effectiveBackoff = max(cloudBackoffUntil, backoffGate?.backoffUntil() ?? .distantPast)
            if !isManualSyncing && Date() < effectiveBackoff {
                pendingZones.formUnion(runZones)
                scheduleSync(zones: runZones, delayMilliseconds: 0)
                break
            }
            if isManualSyncing {
                cloudBackoffUntil = .distantPast
                backoffGate?.recordSuccess()
            }
            syncError = nil
            await flushNotesNow()

            var hitRateLimit = false
            var anyPassSucceeded = false
            var unresolvedPassError: String?

            if syncPreferences.syncWorkspace && (runZones.contains(.library) || runZones.contains(.transcripts)) {
                do {
                    if runZones.contains(.library) {
                        try await syncLibraryPass()
                    }
                    if runZones.contains(.transcripts) {
                        try await syncTranscriptsPass()
                    }
                    anyPassSucceeded = true
                } catch is CancellationError {
                    break
                } catch {
                    hitRateLimit = handleSyncPassError(error, pass: "library", unresolvedPassError: &unresolvedPassError)
                }
            }

            if Task.isCancelled { break }
            if syncPreferences.shareCalendar && runZones.contains(.schedule) {
                if !hitRateLimit {
                    do {
                        try await syncSchedulePass()
                        anyPassSucceeded = true
                    } catch is CancellationError {
                        break
                    } catch {
                        if handleSyncPassError(error, pass: "schedule", unresolvedPassError: &unresolvedPassError) {
                            hitRateLimit = true
                        }
                    }
                } else {
                    pendingZones.insert(.schedule)
                }
            } else if !syncPreferences.shareCalendar {
                calendar?.applyRemoteSchedule([], localDeviceID: deviceID)
            }

            if unresolvedPassError != nil || hitRateLimit {
                if unresolvedPassError != nil {
                    consecutiveUnresolvedFailures += 1
                }
                if firstUnresolvedFailureAt == nil {
                    firstUnresolvedFailureAt = Date()
                }
                let elapsed = firstUnresolvedFailureAt.map { Date().timeIntervalSince($0) } ?? 0
                let totalFailures = max(consecutiveUnresolvedFailures, consecutiveCloudBackoffs)
                hasProlongedSyncFailure = totalFailures >= 5 || elapsed >= 900
            }

            if anyPassSucceeded && !hitRateLimit {
                consecutiveCloudBackoffs = 0
                cloudBackoffUntil = .distantPast
                backoffGate?.recordSuccess()
                if unresolvedPassError == nil {
                    consecutiveUnresolvedFailures = 0
                    firstUnresolvedFailureAt = nil
                    hasProlongedSyncFailure = false
                }
                lastSyncedAt = Date()
                persistReplica()
            } else if anyPassSucceeded {
                lastSyncedAt = Date()
                persistReplica()
            }
            if hitRateLimit {
                scheduleSync(zones: runZones, delayMilliseconds: 0)
                break
            }
            if !loggedInitialSyncTiming {
                loggedInitialSyncTiming = true
                AppDiagnostics.log("startup-timing", [
                    "phase": "ios-sync-pass",
                    "ms": Int(((ProcessInfo.processInfo.systemUptime - passStartedAt) * 1000).rounded())
                ])
            }
        } while needsAnotherPass && !Task.isCancelled
    }

    private func recoverPersistedTasks() async throws {
        // Older versions saved edits only in SQLite until a cloud pass succeeded.
        // Rehydrate missing/newer task fields without retimestamping unchanged ones.
        let storedTasks = try await store.allTasks()
        let storedSessions = try await store.allSessions()
        var mutated = false
        for task in storedTasks {
            if replica.workspaceDoc.tasks[task.id]?.isDeleted.value == true {
                try await store.deleteTask(task.id)
                continue
            }
            let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: task.sessionID)
            guard replica.workspaceDoc.sessions[sid]?.isDeleted.value != true else { continue }
            let saved = replica.workspaceDoc.tasks[task.id]
            if let saved, saved.updatedAt >= task.updatedAt { continue }
            // Recover a legacy local task's parent only when the task itself was
            // absent. A received task can precede its real parent; its SQLite
            // placeholder must never be uploaded as a newly ended meeting.
            if saved == nil, replica.workspaceDoc.sessions[sid] == nil,
               let session = storedSessions.first(where: { $0.id == sid }) {
                upsertSessionIntoDoc(session, fieldChanges: .all)
            }
            updateTaskInDocument(task)
            mutated = true
        }
        if mutated {
            try await persistReplicaCheckpoint()
        }
    }

    private func applyPendingCloudChanges(preMergeLocalNoteMarkdown: [UUID: String] = [:]) async throws {
        guard let sessions = replica.pendingCloudSessions else { return }
        var report = MeetingWorkspaceSyncDocument.LibraryMergeOutcome()
        report.changedSessions = sessions
        report.changedSettingsKeys = replica.pendingCloudSettings ?? []
        try await applyReportToLocalStore(report, preMergeLocalNoteMarkdown: preMergeLocalNoteMarkdown)
        replica.pendingCloudSessions = nil
        replica.pendingCloudSettings = nil
        try await persistReplicaCheckpoint()
    }

    private func ingestLocalNotesIntoDocument() async {
        guard let localNotes = try? await store.allNotes() else { return }
        var exported = replica.lastExportedNoteMarkdown ?? [:]
        for (rawSID, note) in localNotes {
            let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: rawSID)
            if exported[sid] != note.markdown && replica.workspaceDoc.notes[sid]?.markdown != note.markdown {
                replica.workspaceDoc.saveNote(sessionID: sid, noteID: note.noteID, markdown: note.markdown, now: note.updatedAt)
            }
            exported[sid] = note.markdown
        }
        replica.lastExportedNoteMarkdown = exported
    }

    private func syncLibraryPass() async throws {
        try await applyPendingCloudChanges()
        try await recoverPersistedTasks()
        await ingestLocalNotesIntoDocument()
        await ingestLocalAssistantStateIntoDocument()
        let preMergeLocalNoteMarkdown = replica.workspaceDoc.notes.mapValues(\.markdown)
        let session = try await connectZone(name: "library", transport: libraryTransport) {
            self.replica.libraryToken = nil
            self.replica.acknowledgedLibraryDigests.removeAll()
        }
        let changes = try await libraryTransport.fetch(session: session, after: replica.libraryToken)
        replica.libraryToken = changes.token

        let localModeOverrides: [String: String] = contextSettings.reduce(into: [:]) { acc, entry in
            if let raw = entry.value.sameRoomTransition?.value {
                acc[entry.key] = raw
            }
        }
        let revisionBeforeMerge = replicaRevision
        let baseDoc = replica.workspaceDoc
        let incomingRecords = changes.records
        let mergeOutcome = await Task.detached(priority: .utility) { () -> (doc: MeetingWorkspaceSyncDocument, report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome, redirects: [(loser: UUID, winner: UUID)]) in
            var doc = baseDoc
            var report = doc.mergeLibraryRecords(incomingRecords)
            report.changedSessions.formUnion(doc.inferCalendarAssociations())
            let redirects = doc.coalesceOverlappingSessions { roomIdentity in
                guard let roomIdentity else { return nil }
                return localModeOverrides["room:" + roomIdentity]
            }
            return (doc, report, redirects)
        }.value

        var report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome
        let redirects: [(loser: UUID, winner: UUID)]
        if replicaRevision == revisionBeforeMerge {
            replica.workspaceDoc = mergeOutcome.doc
            report = mergeOutcome.report
            redirects = mergeOutcome.redirects
        } else {
            var doc = replica.workspaceDoc
            report = doc.mergeLibraryRecords(incomingRecords)
            report.changedSessions.formUnion(doc.inferCalendarAssociations())
            redirects = doc.coalesceOverlappingSessions { roomIdentity in
                guard let roomIdentity else { return nil }
                return localModeOverrides["room:" + roomIdentity]
            }
            replica.workspaceDoc = doc
        }
        for redirect in redirects {
            report.changedSessions.insert(redirect.winner)
            report.changedSessions.insert(redirect.loser)
            if let mapped = controllerToSessionID.first(where: { $0.value == redirect.loser })?.key {
                controllerToSessionID[mapped] = redirect.winner
            }
        }

        if !report.changedSessions.isEmpty || !report.changedTaskIDs.isEmpty ||
            !report.changedProfileIDs.isEmpty || !report.changedSettingsKeys.isEmpty {
            replica.pendingCloudSessions = report.changedSessions
            replica.pendingCloudSettings = report.changedSettingsKeys
            try await persistReplicaCheckpoint()
            try await applyPendingCloudChanges(preMergeLocalNoteMarkdown: preMergeLocalNoteMarkdown)
        }

        let libDoc = replica.workspaceDoc
        let libAck = replica.acknowledgedLibraryDigests
        let pendingResult = await Task.detached(priority: .utility) {
            Self.filterPendingSyncRecords(libDoc.allLibraryRecords, acknowledged: libAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await libraryTransport.save(pendingResult.pending, session: session)
            if !saved.isEmpty { lastCloudSaveCompletedAt = Date() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                replica.acknowledgedLibraryDigests[record.syncRecordID] = savedDigests[record.syncRecordID]
                if case .note(let note) = record {
                    try? await store.saveNoteSyncBase(note.sessionID, markdown: note.markdown)
                }
            }
        }
    }

    private func syncTranscriptsPass() async throws {
        let retention = syncPreferences.transcriptRetention
        if retention == .off && replica.workspaceDoc.expiredCloudTranscriptRecordIDs(retention: retention).isEmpty { return }
        let session = try await connectZone(name: "transcript", transport: transcriptTransport) {
            self.replica.transcriptToken = nil
            self.replica.acknowledgedTranscriptDigests.removeAll()
        }
        if retention != .off {
            let changes = try await transcriptTransport.fetch(session: session, after: replica.transcriptToken)
            replica.transcriptToken = changes.token

            if !changes.records.isEmpty {
                let revisionBeforeMerge = replicaRevision
                let baseDoc = replica.workspaceDoc
                let incomingRecords = changes.records
                let detachedResult = await Task.detached(priority: .utility) { () -> (doc: MeetingWorkspaceSyncDocument, changed: Set<UUID>, mergedBySession: [UUID: [SyncedTranscriptEvent]]) in
                    var doc = baseDoc
                    let changed = doc.mergeTranscriptRecords(incomingRecords)
                    var mergedBySession: [UUID: [SyncedTranscriptEvent]] = [:]
                    for sid in changed {
                        if let s = doc.sessions[sid],
                           s.isDeleted.value || (s.canonicalSessionID?.value != nil && s.canonicalSessionID?.value != sid) {
                            continue
                        }
                        mergedBySession[sid] = doc.mergedTranscript(for: sid)
                    }
                    return (doc, changed, mergedBySession)
                }.value

                let changedSessions: Set<UUID>
                let mergedBySession: [UUID: [SyncedTranscriptEvent]]
                if replicaRevision == revisionBeforeMerge {
                    replica.workspaceDoc = detachedResult.doc
                    changedSessions = detachedResult.changed
                    mergedBySession = detachedResult.mergedBySession
                } else {
                    changedSessions = replica.workspaceDoc.mergeTranscriptRecords(incomingRecords)
                    let currentDoc = replica.workspaceDoc
                    mergedBySession = await Task.detached(priority: .utility) {
                        var result: [UUID: [SyncedTranscriptEvent]] = [:]
                        for sid in changedSessions {
                            if let s = currentDoc.sessions[sid],
                               s.isDeleted.value || (s.canonicalSessionID?.value != nil && s.canonicalSessionID?.value != sid) {
                                continue
                            }
                            result[sid] = currentDoc.mergedTranscript(for: sid)
                        }
                        return result
                    }.value
                }

                for sid in changedSessions {
                    guard let merged = mergedBySession[sid] else { continue }
                    try? await store.appendTranscriptEvents(sessionID: sid, events: merged)
                    await archiveSessionIfNeeded(sessionID: sid, precomputedEvents: merged)
                }
            }
        }

        let txDoc = replica.workspaceDoc
        let txAck = replica.acknowledgedTranscriptDigests
        let pendingResult = await Task.detached(priority: .utility) {
            let eligible = txDoc.transcriptRecordsForCloud(retention: retention)
            return Self.filterPendingSyncRecords(eligible, acknowledged: txAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await transcriptTransport.save(pendingResult.pending, session: session)
            if !saved.isEmpty { lastCloudSaveCompletedAt = Date() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                replica.acknowledgedTranscriptDigests[record.syncRecordID] = savedDigests[record.syncRecordID]
                if case .chunk(let chunk) = record {
                    replica.workspaceDoc.markTranscriptUploaded(
                        recordID: record.syncRecordID,
                        sessionStartedAt: chunk.sessionStartedAt
                    )
                }
            }
        }

        let expiredIDs = replica.workspaceDoc.expiredCloudTranscriptRecordIDs(retention: retention)
        if !expiredIDs.isEmpty {
            try await transcriptTransport.delete(syncRecordIDs: expiredIDs, session: session)
            for id in expiredIDs {
                replica.workspaceDoc.markTranscriptDeleted(recordID: id)
                replica.acknowledgedTranscriptDigests.removeValue(forKey: id)
            }
        }
    }

    private func syncSchedulePass() async throws {
        updateScheduleFromLocalCalendar()
        let session = try await connectZone(name: "schedule", transport: scheduleTransport) {
            self.replica.scheduleToken = nil
            self.replica.acknowledgedScheduleDigests.removeAll()
        }
        let changes = try await scheduleTransport.fetch(session: session, after: replica.scheduleToken)
        replica.scheduleToken = changes.token
        let tombstonesBefore = Set(
            replica.scheduleDoc.activeRemoteTombstones().map {
                "\($0.occurrenceKey)|\($0.isDeleted.version.counter)|\($0.isDeleted.version.device)"
            }
        )
        _ = replica.scheduleDoc.merge(changes.records)

        let expired = replica.scheduleDoc.pruneExpired()
        if !expired.isEmpty {
            try? await scheduleTransport.delete(syncRecordIDs: expired, session: session)
            for id in expired { replica.acknowledgedScheduleDigests.removeValue(forKey: id) }
        }

        let scheduleRecords = replica.scheduleDoc.records
        let scheduleAck = replica.acknowledgedScheduleDigests
        let pendingResult = await Task.detached(priority: .utility) {
            Self.filterPendingSyncRecords(scheduleRecords, acknowledged: scheduleAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await scheduleTransport.save(pendingResult.pending, session: session)
            if !saved.isEmpty { lastCloudSaveCompletedAt = Date() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                replica.acknowledgedScheduleDigests[record.syncRecordID] = savedDigests[record.syncRecordID]
            }
        }

        let remoteTombstones = replica.scheduleDoc.activeRemoteTombstones()
        let localSnapshot = lastLocalSchedule?.meetings ?? []
        let localKeys = Set(localSnapshot.map(\.occurrenceSyncKey))
        var localFingerprintsBySlot: [CalendarOccurrenceSemanticFingerprint.SlotKey: [CalendarOccurrenceSemanticFingerprint]]?
        let hasNewMatchingTombstone = remoteTombstones.contains { occ in
            let versionKey = "\(occ.occurrenceKey)|\(occ.isDeleted.version.counter)|\(occ.isDeleted.version.device)"
            guard !tombstonesBefore.contains(versionKey) else { return false }
            if localKeys.contains(occ.occurrenceKey) { return true }
            if localFingerprintsBySlot == nil {
                var built: [CalendarOccurrenceSemanticFingerprint.SlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
                for local in localSnapshot {
                    let fp = local.semanticFingerprint
                    built[fp.slotKey, default: []].append(fp)
                }
                localFingerprintsBySlot = built
            }
            let occFP = occ.semanticFingerprint
            return localFingerprintsBySlot?[occFP.slotKey]?.contains(where: { occFP.matches($0) }) == true
        }
        if hasNewMatchingTombstone {
            calendar?.refresh(refreshSources: true)
        }

        applyProjectedScheduleToCalendar()
    }

    private func applyReportToLocalStore(
        _ report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome,
        preMergeLocalNoteMarkdown: [UUID: String] = [:]
    ) async throws {
        var exportedNotes = replica.lastExportedNoteMarkdown ?? [:]
        for sid in report.changedSessions {
            if let synced = replica.workspaceDoc.sessions[sid] {
                _ = try await store.applyRemoteSession(synced)
                if synced.isDeleted.value || (synced.canonicalSessionID?.value != nil && synced.canonicalSessionID?.value != sid) {
                    let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
                    if !synced.isDeleted.value, canonical != sid {
                        Task { try? await MeetingSnapshotStore.shared.migrate(from: sid, to: canonical) }
                    }
                    noteDrafts.removeValue(forKey: sid)
                    dirtyNoteSessions.remove(sid)
                    exportedNotes.removeValue(forKey: sid)
                    continue
                }
            }
            if let syncedNote = replica.workspaceDoc.notes[sid] {
                let (merged, _) = try await store.applyRemoteNote(
                    syncedNote,
                    localDeviceID: deviceID,
                    alreadyMergedFromLocalMarkdown: preMergeLocalNoteMarkdown[sid],
                    syncBaseMarkdown: replica.workspaceDoc.noteBases[sid]?.markdown
                )
                if merged != syncedNote.markdown && !syncedNote.isDeleted.value {
                    replica.workspaceDoc.saveNote(sessionID: sid, noteID: syncedNote.noteID, markdown: merged)
                }
                if syncedNote.isDeleted.value {
                    exportedNotes.removeValue(forKey: sid)
                } else {
                    exportedNotes[sid] = merged
                }
                if !dirtyNoteSessions.contains(sid) {
                    noteDrafts[sid] = merged
                }
            }
            let sessionOutcome = replica.workspaceDoc.outcomes[sid]
            let sessionTasks = replica.workspaceDoc.tasks.values.filter {
                replica.workspaceDoc.resolveCanonicalSessionID(for: $0.sessionID) == sid
            }
            let sessionLinks = replica.workspaceDoc.taskLinks.values.filter {
                replica.workspaceDoc.resolveCanonicalSessionID(for: $0.sessionID) == sid
            }
            if sessionOutcome != nil || !sessionTasks.isEmpty || !sessionLinks.isEmpty {
                try await store.applyRemoteOutcomeAndTasks(
                    sessionID: sid,
                    outcome: sessionOutcome,
                    tasks: Array(sessionTasks),
                    links: Array(sessionLinks)
                )
            }
            for block in replica.workspaceDoc.expertBlocks(for: sid, includeDeleted: true) {
                try? await store.upsertExpertBlock(block)
            }
            if let roleObs = replica.workspaceDoc.roleObservations[sid] {
                try? await store.upsertRoleObservations(roleObs)
            }
        }
        replica.lastExportedNoteMarkdown = exportedNotes

        if let profile = replica.workspaceDoc.canonicalTaskProfile {
            let mapped = IOSTaskProfile(profileID: profile.profileID, assigneeID: profile.assigneeID.value, aliases: profile.aliases.value)
            try await store.saveTaskProfile(mapped)
        }

        for key in report.changedSettingsKeys {
            if let settings = replica.workspaceDoc.contextSettings[key] {
                try await store.saveContextSettings(settings)
            }
        }

        await reloadFromStore()
        await reconcileTaskNotifications()
    }

    // MARK: - Helpers

    private enum SessionFieldMask {
        case all, title, stateAndEnd, outcomeClaim
    }

    private func upsertSessionIntoDoc(_ session: IOSMeetingSessionItem, fieldChanges: SessionFieldMask) {
        if var existing = replica.workspaceDoc.sessions[session.id] {
            switch fieldChanges {
            case .all:
                existing.title = SyncValue(session.title, version: replica.workspaceDoc.nextVersion())
                existing.hasTitleOverride = SyncValue(session.hasTitleOverride, version: replica.workspaceDoc.nextVersion())
                existing.invitation = SyncValue(session.invitation, version: replica.workspaceDoc.nextVersion())
                existing.endedAt = SyncValue(session.endedAt, version: replica.workspaceDoc.nextVersion())
                existing.state = SyncValue(session.state, version: replica.workspaceDoc.nextVersion())
                if let claim = session.outcomeClaim {
                    existing.outcomeClaim = SyncValue(claim, version: replica.workspaceDoc.nextVersion())
                }
                if existing.dominantRole?.value != session.dominantRole {
                    existing.dominantRole = SyncValue(session.dominantRole, version: replica.workspaceDoc.nextVersion())
                }
                if existing.roleSegments?.value != session.roleSegments {
                    existing.roleSegments = SyncValue(session.roleSegments, version: replica.workspaceDoc.nextVersion())
                }
            case .title:
                existing.title = SyncValue(session.title, version: replica.workspaceDoc.nextVersion())
                existing.hasTitleOverride = SyncValue(session.hasTitleOverride, version: replica.workspaceDoc.nextVersion())
            case .stateAndEnd:
                existing.endedAt = SyncValue(session.endedAt, version: replica.workspaceDoc.nextVersion())
                existing.state = SyncValue(session.state, version: replica.workspaceDoc.nextVersion())
            case .outcomeClaim:
                if let claim = session.outcomeClaim {
                    existing.outcomeClaim = SyncValue(claim, version: replica.workspaceDoc.nextVersion())
                }
            }
            existing.legs = existing.legs.merging(session.legs) { $0.merging($1) }
            existing.updatedAt = max(existing.updatedAt, session.updatedAt)
            replica.workspaceDoc.upsertSession(existing)
        } else {
            let v = replica.workspaceDoc.nextVersion()
            let synced = SyncedMeetingSession(
                id: session.id,
                occurrenceKey: session.occurrenceKey,
                title: SyncValue(session.title, version: v),
                hasTitleOverride: SyncValue(session.hasTitleOverride, version: v),
                invitation: SyncValue(session.invitation, version: v),
                roomIdentity: session.roomIdentity,
                calendarSeriesID: session.calendarSeriesID,
                externalSeriesID: session.externalSeriesID,
                startedAt: session.startedAt,
                endedAt: SyncValue(session.endedAt, version: v),
                timeZoneID: session.timeZoneID,
                state: SyncValue(session.state, version: v),
                legs: session.legs,
                outcomeClaim: session.outcomeClaim.map { SyncValue($0, version: v) },
                obsidianReceipt: session.obsidianReceipt.map { SyncValue($0, version: v) },
                manualObsidianSaveAt: session.manualObsidianSaveAt.map { SyncValue($0, version: v) },
                dominantRole: session.dominantRole.map { SyncValue($0, version: v) },
                roleSegments: session.roleSegments.isEmpty ? nil : SyncValue(session.roleSegments, version: v),
                isDeleted: SyncValue(false, version: v),
                createdAt: session.createdAt,
                updatedAt: session.updatedAt
            )
            replica.workspaceDoc.upsertSession(synced)
        }
    }

    // MARK: - Role State, Observations & Expert Summaries

    func setSessionRoleState(
        sessionID: UUID,
        dominantRole: DominantRoleBinding?,
        roleSegments: [SessionRoleSegment]
    ) async {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        try? await store.setSessionRoleState(sid, dominantRole: dominantRole, roleSegments: roleSegments)
        if var existing = replica.workspaceDoc.sessions[sid] {
            existing.dominantRole = SyncValue(dominantRole, version: replica.workspaceDoc.nextVersion())
            existing.roleSegments = SyncValue(roleSegments, version: replica.workspaceDoc.nextVersion())
            existing.updatedAt = Date()
            replica.workspaceDoc.upsertSession(existing)
        }
        try? await persistReplicaCheckpoint()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 250)
    }

    func upsertRoleObservations(_ log: SyncedRoleObservationLog) async {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: log.sessionID)
        var scoped = log
        scoped.sessionID = sid
        try? await store.upsertRoleObservations(scoped)
        replica.workspaceDoc.upsertRoleObservations(scoped)
        try? await persistReplicaCheckpoint()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 300)
    }

    func hasSpecialOrAdvisorRoleForAutoCapture(sessionID: UUID) -> Bool {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard let session = sessions.first(where: { $0.id == sid || $0.id == sessionID }) else {
            return false
        }
        if let dom = session.dominantRole {
            if dom.skillID != AssistantSkill.personalAssistantID { return true }
            if dom.mode == .observe || dom.mode == .advise || dom.mode == .facilitate { return true }
        }
        let seriesIDs = [session.externalSeriesID, session.calendarSeriesID].compactMap { $0 }
        let roomKeys = [session.invitation?.absoluteString, session.roomIdentity].compactMap { $0 }
        let cfg = autoFacilitatorConfiguration(seriesIDs: seriesIDs, roomKeys: roomKeys)
        if let configured = cfg.skillID, configured != AssistantSkill.personalAssistantID {
            return true
        }
        if let mode = cfg.engagementMode, mode == .observe || mode == .advise || mode == .facilitate {
            return true
        }
        return false
    }

    func autoCaptureExpertBlockIfNeeded(sessionID: UUID) async {
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard let session = sessions.first(where: { $0.id == sid || $0.id == sessionID }) else { return }
        let seriesIDs = [session.externalSeriesID, session.calendarSeriesID].compactMap { $0 }
        let roomKeys = [session.invitation?.absoluteString, session.roomIdentity].compactMap { $0 }
        let cfg = autoFacilitatorConfiguration(seriesIDs: seriesIDs, roomKeys: roomKeys)
        let activeSkillID = session.dominantRole?.skillID ?? cfg.skillID ?? AssistantSkill.personalAssistantID
        let activePresetID = session.dominantRole?.presetID ?? cfg.presetID
        let activeMode = session.dominantRole?.mode ?? cfg.engagementMode ?? .off
        let isSpecialRole = activeSkillID != AssistantSkill.personalAssistantID || activeMode == .observe || activeMode == .advise || activeMode == .facilitate
        guard isSpecialRole else { return }
        let existing = expertBlocksBySession[sid]?.filter { !$0.isDeleted.value } ?? []
        if existing.contains(where: { $0.skillID == activeSkillID && $0.presetID == activePresetID }) {
            return
        }
        guard let skill = skillsController?.skills.first(where: { $0.id == activeSkillID })
            ?? DefaultAssistantSkills.skill(id: activeSkillID) else { return }
        let preset = activePresetID.flatMap { pid in
            skillsController?.presets.first(where: { $0.id == pid && $0.skillID == activeSkillID })
        }
        guard hasPermittedOutcomeWriter else { return }
        _ = try? await generateExpertSummary(
            sessionID: sid,
            skill: skill,
            preset: preset,
            focusSpeakers: [],
            adHocContext: "",
            makePrimary: true,
            exportDestinationID: cfg.exportDestinationID,
            routeEntireMeeting: cfg.routeEntireMeeting,
            existingBlock: nil
        )
    }

    @discardableResult
    func generateExpertSummary(
        sessionID: UUID,
        skill: AssistantSkill,
        preset: AssistantRolePreset? = nil,
        focusSpeakers: [String] = [],
        adHocContext: String = "",
        makePrimary: Bool = true,
        exportDestinationID: UUID? = nil,
        routeEntireMeeting: Bool? = nil,
        existingBlock: SyncedMeetingExpertBlock? = nil
    ) async throws -> SyncedMeetingExpertBlock {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        let config = try permittedAIConfiguration()
        generatingExpertSessionIDs.insert(sid)
        expertSummaryErrors[sid] = nil
        defer { generatingExpertSessionIDs.remove(sid) }

        do {
            guard let session = sessions.first(where: { $0.id == sid || $0.id == sessionID }) else {
                throw PortableOutcomeError.noMeetingContent
            }
            let (events, _) = await transcriptForDisplay(sessionID: sid)
            let notes = noteDraft(for: sid)
            let obsItems = roleObservationsBySession[sid]?.items ?? []
            let pinnedObs = obsItems.filter { $0.skillID == skill.id && $0.isPinned && !$0.isDismissed }
            let dismissedObs = obsItems.filter { $0.skillID == skill.id && $0.isDismissed }
            let resolvedFocus = !focusSpeakers.isEmpty
                ? focusSpeakers
                : (existingBlock?.contextSnapshot.value.focusSpeakers ?? [])
            let resolvedContext = !adHocContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? adHocContext.trimmingCharacters(in: .whitespacesAndNewlines)
                : (existingBlock?.contextSnapshot.value.adHocContext ?? "")
            let finalFocus = !resolvedFocus.isEmpty
                ? resolvedFocus
                : (skill.id == "hiring-interviewer"
                    ? Array(FullTranscriptEvaluationWindowBuilder.detectedExternalSpeakers(
                        events: events,
                        localNames: taskProfile.aliases,
                        teamMemberNames: skillsController?.people.entries.map(\.displayName) ?? []
                    ).prefix(2))
                    : [])

            let window = FullTranscriptEvaluationWindowBuilder.build(
                events: events,
                notes: notes,
                snapshotCaptions: [],
                focusSpeakers: finalFocus,
                focusSpeakerRole: preset?.focusSpeakerRole ?? "",
                localNames: taskProfile.aliases,
                teamMemberNames: skillsController?.people.entries.map(\.displayName) ?? [],
                contextTokens: config.contextTokens,
                onDevice: config.providerKind == .appleOnDevice
            )
            let language = MeetingLanguageResolver.resolve(
                events: events,
                notes: notes,
                title: session.title,
                appLanguage: Localization.preferredAppLanguageCode()
            )
            let service = PortableExpertEvaluationService(apiKeyProvider: { [keychain] kind in
                keychain.read(kind: kind)
            })
            let result = try await service.generateExpertBlock(
                meetingTitle: session.title,
                endedAt: session.endedAt ?? Date(),
                skill: skill,
                preset: preset,
                adHocContext: resolvedContext,
                focusSpeakers: finalFocus,
                window: window,
                notes: notes,
                pinnedObservations: pinnedObs,
                dismissedObservations: dismissedObs,
                snapshotCaptions: [],
                language: language,
                configuration: config
            )

            var resolvedCitations: [String: [String]] = [:]
            for (heading, refs) in result.citations {
                resolvedCitations[heading] = refs.compactMap { window.refToEventID[$0] ?? $0 }
            }
            let presetSlug = preset?.exportDestinationSlug.flatMap { $0.isEmpty ? nil : $0 }
            let skillSlug = skill.exportDestinationSlug.flatMap { $0.isEmpty ? nil : $0 }
            let destSlug = presetSlug ?? skillSlug
            let matchedDestID = destSlug.flatMap { slug in
                skillsController?.syncedVaultDestinations.first(where: { $0.slug == slug })?.id
            }
            let resolvedDestID = exportDestinationID ?? existingBlock?.exportDestinationID.value ?? matchedDestID
            let resolvedRouteEntire = routeEntireMeeting
                ?? existingBlock?.routeEntireMeeting.value
                ?? preset?.routeEntireMeeting
                ?? skill.routeEntireMeeting

            let targetBlockID = existingBlock?.id
                ?? expertBlocksBySession[sid]?.first(where: { !$0.isDeleted.value && $0.skillID == skill.id && $0.presetID == preset?.id })?.id
                ?? UUID()
            let now = Date()
            var updatedVersions = existingBlock?.versions ?? []
            if let prev = existingBlock, !prev.markdownBody.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updatedVersions.insert(
                    ExpertBlockVersionSnapshot(
                        revision: updatedVersions.count + 1,
                        headlineVerdict: prev.headlineVerdict.value,
                        markdownBody: prev.markdownBody.value,
                        savedAt: prev.updatedAt,
                        deviceID: deviceID
                    ),
                    at: 0
                )
                if updatedVersions.count > 5 { updatedVersions = Array(updatedVersions.prefix(5)) }
            }
            let v = replica.workspaceDoc.nextVersion()
            let baseTitle = preset.map { "\(skill.resolvedSummaryBlockTitle) — \($0.name)" } ?? skill.resolvedSummaryBlockTitle
            let snapshot = RoleContextSnapshot(
                skillID: skill.id,
                skillName: skill.name,
                presetID: preset?.id,
                presetName: preset?.name,
                focusSpeakers: finalFocus,
                adHocContext: resolvedContext,
                rubricDimensions: preset?.rubricDimensions ?? [],
                instructionsDigest: AssistantCloudSync.skillDigest(skill),
                capturedInstructions: [skill.instructions, preset?.instructions ?? ""]
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n\n")
            )
            let block = SyncedMeetingExpertBlock(
                id: targetBlockID,
                sessionID: sid,
                skillID: skill.id,
                presetID: preset?.id,
                title: SyncValue(baseTitle, version: v),
                visibility: SyncValue(skill.summaryVisibility, version: v),
                headlineVerdict: SyncValue(result.headlineVerdict, version: v),
                markdownBody: SyncValue(result.markdownBody, version: v),
                isEdited: false,
                contextSnapshot: SyncValue(snapshot, version: v),
                citations: SyncValue(resolvedCitations, version: v),
                exportDestinationID: SyncValue(resolvedDestID, version: v),
                routeEntireMeeting: SyncValue(resolvedRouteEntire, version: v),
                sourceCoverageLabel: window.sourceCoverageLabel,
                transcriptFingerprint: window.fingerprint,
                versions: updatedVersions,
                isDeleted: SyncValue(false, version: v),
                createdAt: existingBlock?.createdAt ?? now,
                updatedAt: now
            )
            let nextDominant = DominantRoleResolver.resolveRetroactiveAdd(
                existingDominant: session.dominantRole,
                newBlock: block,
                coreOutcomePolicy: preset?.coreOutcomePolicy ?? skill.coreOutcomePolicy,
                makePrimary: makePrimary,
                at: now
            )
            try? await store.upsertExpertBlock(block)
            replica.workspaceDoc.upsertExpertBlock(block)
            await setSessionRoleState(sessionID: sid, dominantRole: nextDominant, roleSegments: session.roleSegments)
            return block
        } catch {
            expertSummaryErrors[sid] = error.localizedDescription
            throw error
        }
    }

    func setPrimaryExpertBlock(sessionID: UUID, blockID: UUID) async throws {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard let session = sessions.first(where: { $0.id == sid || $0.id == sessionID }),
              let block = expertBlocksBySession[sid]?.first(where: { $0.id == blockID && !$0.isDeleted.value }) else {
            return
        }
        let skill = skillsController?.skills.first(where: { $0.id == block.skillID }) ?? DefaultAssistantSkills.skill(id: block.skillID)
        let preset = block.presetID.flatMap { pid in skillsController?.presets.first(where: { $0.id == pid && $0.skillID == block.skillID }) }
        let policy = preset?.coreOutcomePolicy ?? skill?.coreOutcomePolicy ?? .full
        let nextDom = DominantRoleResolver.setPrimary(
            block: block,
            coreOutcomePolicy: policy,
            existingMode: session.dominantRole?.mode ?? .off
        )
        await setSessionRoleState(sessionID: sid, dominantRole: nextDom, roleSegments: session.roleSegments)
    }

    func updateExpertBlockMarkdown(sessionID: UUID, blockID: UUID, headlineVerdict: String?, markdownBody: String) async throws {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard var block = expertBlocksBySession[sid]?.first(where: { $0.id == blockID }) else { return }
        let now = Date()
        var versions = block.versions
        if !block.markdownBody.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            versions.insert(
                ExpertBlockVersionSnapshot(
                    revision: versions.count + 1,
                    headlineVerdict: block.headlineVerdict.value,
                    markdownBody: block.markdownBody.value,
                    savedAt: block.updatedAt,
                    deviceID: deviceID
                ),
                at: 0
            )
            if versions.count > 5 { versions = Array(versions.prefix(5)) }
        }
        let v = replica.workspaceDoc.nextVersion()
        block.headlineVerdict = SyncValue(headlineVerdict, version: v)
        block.markdownBody = SyncValue(markdownBody, version: v)
        block.isEdited = true
        block.versions = versions
        block.updatedAt = now
        try? await store.upsertExpertBlock(block)
        replica.workspaceDoc.upsertExpertBlock(block)
        try? await persistReplicaCheckpoint()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 250)
    }

    func deleteExpertBlock(sessionID: UUID, blockID: UUID) async throws {
        await loadReplicaFromDiskIfNeeded()
        let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
        guard var block = expertBlocksBySession[sid]?.first(where: { $0.id == blockID }) else { return }
        let v = replica.workspaceDoc.nextVersion()
        block.isDeleted = SyncValue(true, version: v)
        block.updatedAt = Date()
        try? await store.upsertExpertBlock(block)
        replica.workspaceDoc.upsertExpertBlock(block)
        if let session = sessions.first(where: { $0.id == sid || $0.id == sessionID }),
           session.dominantRole?.expertBlockID == blockID {
            var nextDom = session.dominantRole
            nextDom?.expertBlockID = nil
            await setSessionRoleState(sessionID: sid, dominantRole: nextDom, roleSegments: session.roleSegments)
        } else {
            try? await persistReplicaCheckpoint()
            await reloadFromStore()
            scheduleSync(delayMilliseconds: 250)
        }
    }

    private func toSyncedTask(_ task: IOSMeetingTaskItem, version v: SyncVersion) -> SyncedMeetingTask {
        let profileKey = taskProfile.profileID.isEmpty ? "default" : taskProfile.profileID
        var archiveMap: [String: SyncValue<Date?>] = [:]
        if let date = taskArchiveDates[task.id] {
            archiveMap[profileKey] = SyncValue(date, version: v)
        }
        return SyncedMeetingTask(
            id: task.id,
            sessionID: task.sessionID,
            outcomeID: task.outcomeID,
            ordinal: SyncValue(task.ordinal, version: v),
            text: SyncValue(task.text, version: v),
            owner: SyncValue(task.owner, version: v),
            assigneeID: SyncValue(task.assigneeID, version: v),
            dueDay: SyncValue(task.dueDay, version: v),
            dueAt: SyncValue(task.dueAt, version: v),
            reminderAt: SyncValue(task.reminderAt, version: v),
            done: SyncValue(task.done, version: v),
            completedAt: SyncValue(task.completedAt, version: v),
            archivedByProfile: archiveMap,
            extended: SyncValue(task.extended, version: v),
            isDeleted: SyncValue(false, version: v),
            updatedAt: task.updatedAt
        )
    }

    private func findMatchingSessionID(
        association: MeetingCalendarAssociation?,
        roomIdentity: String,
        transitionMode: IOSSameRoomTransitionMode,
        now: Date
    ) -> UUID? {
        if let association {
            return sessions.filter { session in
                let known = replica.workspaceDoc.sessions[session.id]?.calendarAssociation?.value
                return known?.matches(association) == true && association.allowsRejoin(at: now)
            }.max { $0.updatedAt < $1.updatedAt }?.id
        }
        return sessions.first { existing in
            guard replica.workspaceDoc.sessions[existing.id]?.calendarAssociation == nil,
                  !roomIdentity.isEmpty, existing.roomIdentity.workspaceFolded == roomIdentity.workspaceFolded else { return false }
            if existing.endedAt == nil { return true }
            guard transitionMode == .continuousSession, let ended = existing.endedAt else { return false }
            return now.timeIntervalSince(ended) < 900
        }?.id
    }

    private func effectiveTransitionMode(roomURL: String, seriesID: String?) -> IOSSameRoomTransitionMode {
        if let seriesID,
           let raw = settings(for: "series:" + seriesID)?.sameRoomTransition?.value,
           let parsed = IOSSameRoomTransitionMode(rawValue: raw) {
            return parsed
        }
        if let raw = settings(for: "room:" + roomURL)?.sameRoomTransition?.value,
           let parsed = IOSSameRoomTransitionMode(rawValue: raw) {
            return parsed
        }
        return defaultTransitionMode
    }

    nonisolated private static func filterPendingSyncRecords<Record: SyncZoneRecord>(
        _ records: [Record],
        acknowledged: [String: String]
    ) -> (pending: [Record], digests: [String: String]) {
        var pending: [Record] = []
        var digests: [String: String] = [:]
        digests.reserveCapacity(records.count)
        for record in records {
            let digest = SyncRecordDigest.sha256(record)
            let id = record.syncRecordID
            digests[id] = digest
            if acknowledged[id] != digest {
                pending.append(record)
            }
        }
        return (pending, digests)
    }

    private static func computeSavedRecordDigests<Record: SyncZoneRecord & Sendable>(
        _ saved: [Record]
    ) async -> [String: String] {
        guard !saved.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            var result: [String: String] = [:]
            result.reserveCapacity(saved.count)
            for record in saved {
                result[record.syncRecordID] = SyncRecordDigest.sha256(record)
            }
            return result
        }.value
    }

    private func archiveSessionIfNeeded(sessionID: UUID, precomputedEvents: [SyncedTranscriptEvent]? = nil) async {
        guard let syncedSession = replica.workspaceDoc.sessions[sessionID], !syncedSession.isDeleted.value else { return }
        let merged: [SyncedTranscriptEvent]
        if let precomputedEvents {
            merged = precomputedEvents
        } else {
            let doc = replica.workspaceDoc
            merged = await Task.detached(priority: .utility) {
                doc.mergedTranscript(for: sessionID)
            }.value
        }
        let events = !merged.isEmpty ? merged : ((try? await store.loadTranscriptEvents(sessionID: sessionID)) ?? [])
        guard !events.isEmpty else { return }
        var hasher = Hasher()
        hasher.combine(events.count)
        hasher.combine(events.last?.id)
        hasher.combine(events.last?.text)
        let fp = hasher.finalize()
        guard archivedFingerprints[sessionID] != fp else { return }
        archivedFingerprints[sessionID] = fp
        try? await archiveStore.archive(session: syncedSession, events: events)
        await refreshArchiveStats()
    }

    private func reconcileTaskNotifications() async {
        let now = Date()
        var advancedAny = false
        var candidates: [IOSMeetingTaskItem] = []
        for idx in tasks.indices {
            var task = tasks[idx]
            let canRemind = taskProfile.owns(task) || task.extended.reminderRule?.isEnabled == true
            if !task.done, taskArchivedAt(task) == nil, canRemind,
               let rule = task.extended.reminderRule, rule.isEnabled,
               task.reminderAt == nil || task.reminderAt! <= now {
                let nextFire = rule.nextFireDate(
                    after: now,
                    dueDay: task.dueDay,
                    dueAt: task.dueAt,
                    status: task.extended.workflowStatus,
                    done: task.done,
                    scheduledDiscussions: task.extended.scheduledDiscussions
                )
                if nextFire != task.reminderAt {
                    task.reminderAt = nextFire
                    task.updatedAt = now
                    tasks[idx] = task
                    try? await store.upsertTask(task)
                    updateTaskInDocument(task)
                    advancedAny = true
                }
            }
            let eligible = !task.done && taskArchivedAt(task) == nil && canRemind &&
                (task.reminderAt.map { $0 > now } ?? false)
            if eligible {
                candidates.append(task)
            } else {
                cancelTaskNotification(task.id)
            }
        }
        let sortedSoonest = candidates.sorted {
            ($0.reminderAt ?? .distantFuture) < ($1.reminderAt ?? .distantFuture)
        }
        let scheduledSet = Set(sortedSoonest.prefix(48).map(\.id))
        for task in sortedSoonest {
            if scheduledSet.contains(task.id) {
                await scheduleTaskNotification(task)
            } else {
                cancelTaskNotification(task.id)
            }
        }
        if advancedAny {
            persistReplica()
            scheduleSync(delayMilliseconds: 250)
        }
    }

    private static func defaultScheduleNotification(for task: IOSMeetingTaskItem) async {
        guard let at = task.reminderAt, at > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = L("Meeting Task Reminder")
        content.body = task.text
        content.sound = .default
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: "meeting-task-" + task.id.uuidString, content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func applyProjectedScheduleToCalendar() {
        calendar?.applyRemoteSchedule(
            replica.scheduleDoc.projectedOccurrences(),
            deletedOccurrences: replica.scheduleDoc.activeRemoteTombstones(),
            localDeviceID: deviceID
        )
    }

    private func updateScheduleFromLocalCalendar() {
        guard let calendar, let snapshot = lastLocalSchedule else { return }
        var reminderStates: [String: (override: ReminderOverride?, skipped: Bool, snooze: Date?, snoozeScope: ReminderDeliveryScope?, attended: Bool)] = [:]
        for meeting in snapshot.meetings where !meeting.isRemoteSynced {
            if let occ = calendar.reminders.occurrence(for: meeting),
               let st = calendar.reminders.repository.states[occ.id] {
                reminderStates[meeting.occurrenceSyncKey] = (st.override, st.skipped, st.snooze, st.snoozeScope, st.attended)
            }
        }
        replica.scheduleDoc.updateLocalMeetings(
            snapshot.meetings,
            bindings: snapshot.bindings,
            suppressed: snapshot.suppressed,
            reminderStates: reminderStates,
            activeCalendarIDs: snapshot.activeCalendarIDs
        )
    }

    private func updateSingleLocalOccurrenceState(occurrenceKey: String) {
        guard let calendar,
              let meeting = calendar.meetings.first(where: { $0.occurrenceSyncKey == occurrenceKey }),
              let occ = calendar.reminders.occurrence(for: meeting),
              let st = calendar.reminders.repository.states[occ.id] else { return }
        replica.scheduleDoc.setOccurrenceState(
            occurrenceKey: occurrenceKey,
            matchingFingerprint: meeting.semanticFingerprint,
            reminderOverride: st.override,
            skipped: st.skipped,
            snoozeUntil: st.snooze,
            snoozeScope: st.snoozeScope,
            attended: st.attended
        )
    }

    private func connectZone<Record: SyncZoneRecord>(
        name: String,
        transport: AnyCloudZoneTransport<Record>,
        onGenerationChanged: () -> Void
    ) async throws -> CloudZoneSession {
        let session = try await transport.connect()
        if let prev = replica.zoneGenerations[name], prev != session.generation {
            onGenerationChanged()
        }
        replica.zoneGenerations[name] = session.generation
        return session
    }

    private func syncValue<V: Equatable>(_ value: V, reusing existing: SyncValue<V>?) -> SyncValue<V> {
        if let existing, existing.value == value { return existing }
        return SyncValue(value, version: replica.workspaceDoc.nextVersion())
    }

    private func persistOutcomeConfig() {
        guard let data = try? JSONEncoder().encode(outcomeConfig) else { return }
        preferences.set(data, forKey: Self.outcomeConfigDefaultsKey)
    }

    private func loadReplicaFromDiskIfNeeded() async {
        if replicaDiskLoadCompleted { return }
        if let inFlight = replicaLoadTask {
            await inFlight.value
            return
        }
        let task = Task { @MainActor [weak self] in
            _ = await self?.performReplicaDiskLoad()
        }
        replicaLoadTask = task
        await task.value
        replicaLoadTask = nil
    }

    private func performReplicaDiskLoad() async {
        guard !replicaLoaded else { return }
        replicaLoaded = true
        let url = replicaURL
        let cursorsURL = self.cursorsURL
        let sidecarURL = transcriptSidecarURL
        let result = await Task.detached(priority: .userInitiated) { () -> (loaded: ReplicaState?, initialMetaDigest: String?, cursorState: WorkspaceSyncCursorState?, cursorDigest: String?, sidecarChunks: [String: SyncedTranscriptChunk], sidecarDigests: [String: String]) in
            let loaded: ReplicaState? = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ReplicaState.self, from: $0) }
            let hasInlineCursors = loaded.map {
                $0.libraryToken != nil ||
                    $0.transcriptToken != nil ||
                    $0.scheduleToken != nil ||
                    !$0.zoneGenerations.isEmpty ||
                    !$0.acknowledgedLibraryDigests.isEmpty ||
                    !$0.acknowledgedTranscriptDigests.isEmpty ||
                    !$0.acknowledgedScheduleDigests.isEmpty ||
                    !$0.workspaceDoc.cloudTranscriptIndex.isEmpty
            } ?? false
            let initialMetaDigest: String?
            if let loaded, !loaded.migratedFromLegacyFormat, loaded.workspaceDoc.transcriptChunks.isEmpty, !hasInlineCursors {
                initialMetaDigest = SyncRecordDigest.sha256(loaded)
            } else {
                initialMetaDigest = nil
            }
            let cursors = WorkspaceSyncCursorSidecar.loadWithDigest(from: cursorsURL)
            let sidecar = WorkspaceTranscriptChunkSidecar.loadChunksWithDigests(from: sidecarURL)
            return (loaded, initialMetaDigest, cursors.state, cursors.digest, sidecar.chunks, sidecar.digests)
        }.value

        replicaDiskState.withLock { state in
            if state.metaDigest == nil { state.metaDigest = result.initialMetaDigest }
            if state.cursorsDigest == nil { state.cursorsDigest = result.cursorDigest }
            for (id, digest) in result.sidecarDigests where state.chunkDigests[id] == nil {
                state.chunkDigests[id] = digest
            }
        }

        if let loaded = result.loaded {
            if replica.workspaceDoc.sessions.isEmpty &&
                replica.workspaceDoc.notes.isEmpty &&
                replica.workspaceDoc.outcomes.isEmpty &&
                replica.workspaceDoc.tasks.isEmpty &&
                replica.workspaceDoc.taskLinks.isEmpty &&
                replica.workspaceDoc.taskProfiles.isEmpty &&
                replica.workspaceDoc.contextSettings.isEmpty &&
                replica.workspaceDoc.transcriptChunks.isEmpty {
                replica.workspaceDoc = loaded.workspaceDoc
            } else {
                _ = replica.workspaceDoc.mergeLibraryRecords(loaded.workspaceDoc.allLibraryRecords)
                _ = replica.workspaceDoc.mergeTranscriptRecords(loaded.workspaceDoc.transcriptChunks.values.map { .chunk($0) })
            }
            if replica.scheduleDoc.occurrences.isEmpty {
                replica.scheduleDoc = loaded.scheduleDoc
            } else {
                _ = replica.scheduleDoc.merge(loaded.scheduleDoc.records)
            }
            if replica.libraryToken == nil { replica.libraryToken = loaded.libraryToken }
            if replica.transcriptToken == nil { replica.transcriptToken = loaded.transcriptToken }
            if replica.scheduleToken == nil { replica.scheduleToken = loaded.scheduleToken }
            for (k, v) in loaded.zoneGenerations where replica.zoneGenerations[k] == nil {
                replica.zoneGenerations[k] = v
            }
            for (k, v) in loaded.acknowledgedLibraryDigests where replica.acknowledgedLibraryDigests[k] == nil {
                replica.acknowledgedLibraryDigests[k] = v
            }
            for (k, v) in loaded.acknowledgedTranscriptDigests where replica.acknowledgedTranscriptDigests[k] == nil {
                replica.acknowledgedTranscriptDigests[k] = v
            }
            for (k, v) in loaded.acknowledgedScheduleDigests where replica.acknowledgedScheduleDigests[k] == nil {
                replica.acknowledgedScheduleDigests[k] = v
            }
            if replica.lastExportedAssistantBaseline == nil {
                replica.lastExportedAssistantBaseline = loaded.lastExportedAssistantBaseline
            }
        }
        if let cs = result.cursorState {
            if result.loaded?.migratedFromLegacyFormat == true {
                for (k, v) in cs.acknowledgedLibraryDigests where replica.acknowledgedLibraryDigests[k] == nil {
                    replica.acknowledgedLibraryDigests[k] = v
                }
                for (k, v) in cs.acknowledgedTranscriptDigests where replica.acknowledgedTranscriptDigests[k] == nil {
                    replica.acknowledgedTranscriptDigests[k] = v
                }
                for (k, v) in cs.acknowledgedScheduleDigests where replica.acknowledgedScheduleDigests[k] == nil {
                    replica.acknowledgedScheduleDigests[k] = v
                }
            } else {
                for (k, v) in cs.acknowledgedLibraryDigests { replica.acknowledgedLibraryDigests[k] = v }
                for (k, v) in cs.acknowledgedTranscriptDigests { replica.acknowledgedTranscriptDigests[k] = v }
                for (k, v) in cs.acknowledgedScheduleDigests { replica.acknowledgedScheduleDigests[k] = v }
            }
            if let token = cs.libraryToken { replica.libraryToken = token }
            if let token = cs.transcriptToken { replica.transcriptToken = token }
            if let token = cs.scheduleToken { replica.scheduleToken = token }
            for (k, v) in cs.zoneGenerations { replica.zoneGenerations[k] = v }
            replica.workspaceDoc.restoreCloudTranscriptIndex(cs.cloudTranscriptIndex)
        }
        if !result.sidecarChunks.isEmpty {
            replica.workspaceDoc.restoreTranscriptChunks(result.sidecarChunks)
        }
        replicaDiskLoadCompleted = true
    }

    private static func writeReplicaToDisk(
        _ snapshot: ReplicaState,
        replicaURL: URL,
        cursorsURL: URL,
        sidecarURL: URL,
        diskState: OSAllocatedUnfairLock<ReplicaDiskState>
    ) throws {
        let cursors = WorkspaceSyncCursorState(
            libraryToken: snapshot.libraryToken,
            transcriptToken: snapshot.transcriptToken,
            scheduleToken: snapshot.scheduleToken,
            zoneGenerations: snapshot.zoneGenerations,
            acknowledgedLibraryDigests: snapshot.acknowledgedLibraryDigests,
            acknowledgedTranscriptDigests: snapshot.acknowledgedTranscriptDigests,
            acknowledgedScheduleDigests: snapshot.acknowledgedScheduleDigests,
            cloudTranscriptIndex: snapshot.workspaceDoc.cloudTranscriptIndex
        )
        var metadata = snapshot
        metadata.workspaceDoc = metadata.workspaceDoc.withoutSyncSidecars()
        metadata.libraryToken = nil
        metadata.transcriptToken = nil
        metadata.scheduleToken = nil
        metadata.zoneGenerations = [:]
        metadata.acknowledgedLibraryDigests = [:]
        metadata.acknowledgedTranscriptDigests = [:]
        metadata.acknowledgedScheduleDigests = [:]
        let metadataData = try SyncRecordDigest.makeCanonicalEncoder().encode(metadata)
        let metaDigest = SyncRecordDigest.sha256(metadataData)
        var state = diskState.withLock { $0 }
        if state.metaDigest != metaDigest {
            try FileManager.default.createDirectory(at: replicaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try metadataData.write(to: replicaURL, options: .atomic)
            state.metaDigest = metaDigest
        }
        try WorkspaceSyncCursorSidecar.sync(
            cursors,
            persistedDigest: &state.cursorsDigest,
            to: cursorsURL
        )
        try WorkspaceTranscriptChunkSidecar.sync(
            chunks: snapshot.workspaceDoc.transcriptChunks,
            persistedDigests: &state.chunkDigests,
            to: sidecarURL
        )
        diskState.withLock { $0 = state }
    }

    func persistReplicaCheckpoint() async throws {
        replicaSaveTask?.cancel()
        replicaSaveTask = nil
        await loadReplicaFromDiskIfNeeded()
        let snapshot = replica
        let revision = replicaRevision
        let url = replicaURL
        let cursorsURL = self.cursorsURL
        let sidecarURL = transcriptSidecarURL
        let diskState = replicaDiskState
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            replicaIOQueue.async {
                do {
                    try Self.writeReplicaToDisk(snapshot, replicaURL: url, cursorsURL: cursorsURL, sidecarURL: sidecarURL, diskState: diskState)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
        lastPersistedRevision = revision
    }

    private func persistReplica() {
        replicaSaveTask?.cancel()
        replicaSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.loadReplicaFromDiskIfNeeded()
            let revision = self.replicaRevision
            if let lastPersistedRevision, lastPersistedRevision == revision { return }
            let snapshot = self.replica
            let url = self.replicaURL
            let cursorsURL = self.cursorsURL
            let sidecarURL = self.transcriptSidecarURL
            let diskState = self.replicaDiskState
            self.replicaIOQueue.async {
                do {
                    try Self.writeReplicaToDisk(snapshot, replicaURL: url, cursorsURL: cursorsURL, sidecarURL: sidecarURL, diskState: diskState)
                } catch {
                    let ns = error as NSError
                    AppDiagnostics.log("workspace-replica-write-failed", ["domain": ns.domain, "code": ns.code])
                }
            }
            self.lastPersistedRevision = revision
        }
    }

    // MARK: - Task Extended Context & External Sync

    private func makeTaskSyncController() -> WorkspaceTaskSyncController {
        WorkspaceTaskSyncController(hooks: .init(
            isMacPlatform: false,
            deviceName: "iPhone",
            loadTasks: { [weak self] in
                await self?.loadWorkspaceTaskRecords() ?? []
            },
            loadContacts: { [weak self] in
                await self?.loadWorkspaceContacts() ?? []
            },
            loadMyAliases: { [weak self] in
                self?.taskProfile.aliases ?? []
            },
            applyMutations: { [weak self] mutations in
                try await self?.applyExternalSyncMutations(mutations)
            },
            persistPreferences: { [weak self] prefs in
                await self?.saveTaskSyncPreferencesToCloud(prefs)
            },
            saveHandoverPacket: { [weak self] packet in
                await self?.saveJiraHandoverPacketToCloud(packet)
            },
            loadHandoverPackets: { [weak self] in
                self?.currentJiraHandoverPackets() ?? []
            },
            onCalendarEventCreated: { [weak self] in
                self?.calendar?.refresh()
            }
        ))
    }

    func currentJiraHandoverPackets() -> [MacJiraHandoverPacket] {
        contextSettings
            .compactMap { key, settings -> MacJiraHandoverPacket? in
                guard key.hasPrefix(MacJiraHandoverPacket.scopeKeyPrefix),
                      let raw = settings.about?.value else { return nil }
                return MacJiraHandoverPacket.decodeSyncJSON(raw)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func saveJiraHandoverPacketToCloud(_ packet: MacJiraHandoverPacket) async {
        let json = packet.encodeSyncJSON()
        let key = packet.scopeKey
        let existing = replica.workspaceDoc.contextSettings[key]
        if existing?.about?.value == json { return }
        let v = replica.workspaceDoc.nextVersion()
        var entry = existing ?? SyncedMeetingContextSettings(
            scopeKey: key,
            scopeKind: .allMeetings,
            title: SyncValue("Jira Handover", version: v)
        )
        entry.about = SyncValue(json, version: replica.workspaceDoc.nextVersion())
        replica.workspaceDoc.upsertContextSettings(entry)
        try? await store.saveContextSettings(entry)

        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        let staleKeys = replica.workspaceDoc.contextSettings.compactMap { k, val -> String? in
            guard k.hasPrefix(MacJiraHandoverPacket.scopeKeyPrefix),
                  k != key,
                  let raw = val.about?.value,
                  let decoded = MacJiraHandoverPacket.decodeSyncJSON(raw),
                  decoded.status != .pendingMac,
                  decoded.updatedAt < cutoff else { return nil }
            return k
        }
        for stale in staleKeys {
            replica.workspaceDoc.removeContextSettings(forKey: stale)
        }

        persistReplica()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 150)
    }

    func saveTaskSyncPreferencesToCloud(_ prefs: TaskSyncPreferences) async {
        let json = prefs.encodeSyncJSON()
        let existing = replica.workspaceDoc.contextSettings[TaskSyncPreferences.syncScopeKey]
        if existing?.about?.value == json { return }
        let v = replica.workspaceDoc.nextVersion()
        var entry = existing ?? SyncedMeetingContextSettings(
            scopeKey: TaskSyncPreferences.syncScopeKey,
            scopeKind: .allMeetings,
            title: SyncValue("Task Sync", version: v)
        )
        entry.about = SyncValue(json, version: replica.workspaceDoc.nextVersion())
        replica.workspaceDoc.upsertContextSettings(entry)
        try? await store.saveContextSettings(entry)
        persistReplica()
        await reloadFromStore()
        scheduleSync(delayMilliseconds: 250)
    }

    func loadWorkspaceTaskRecords() async -> [WorkspaceTaskRecord] {
        let sessionsByID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return tasks.map { task in
            let session = sessionsByID[task.sessionID]
            return WorkspaceTaskRecord(
                id: task.id,
                sessionID: task.sessionID,
                outcomeID: task.outcomeID,
                meetingTitle: session?.title ?? L("Meeting"),
                meetingDate: session?.startedAt,
                text: task.text,
                owner: task.owner,
                assigneeID: task.assigneeID,
                dueDay: task.dueDay,
                dueAt: task.dueAt,
                reminderAt: task.reminderAt,
                done: task.done,
                completedAt: task.completedAt,
                archivedAt: taskArchiveDates[task.id],
                updatedAt: task.updatedAt,
                isOwnedByCurrentUser: taskProfile.owns(task),
                extended: task.extended
            )
        }
    }

    func loadWorkspaceContacts() async -> [AppContactPerson] {
        var byKey: [String: AppContactPerson] = [:]
        if let primaryAlias = taskProfile.aliases.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            let key = JiraContactMatcher.normalizedKey(primaryAlias)
            byKey[key] = AppContactPerson(
                key: key,
                displayName: primaryAlias,
                aliases: taskProfile.aliases,
                isCurrentUser: true
            )
        }
        for task in tasks {
            let cleaned = JiraContactMatcher.cleanedName(task.owner)
            guard !cleaned.isEmpty else { continue }
            let key = JiraContactMatcher.normalizedKey(cleaned)
            let isMine = taskProfile.owns(task)
            if byKey[key] == nil {
                byKey[key] = AppContactPerson(
                    key: key,
                    displayName: cleaned,
                    aliases: isMine ? taskProfile.aliases : [],
                    isCurrentUser: isMine
                )
            }
        }
        return byKey.values.sorted {
            if $0.isCurrentUser != $1.isCurrentUser { return $0.isCurrentUser }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    @discardableResult
    func updateTaskExtendedDetails(
        taskID: UUID,
        payload: TaskDetailEditPayload
    ) async -> Bool {
        guard var latest = tasks.first(where: { $0.id == taskID }) else { return false }
        let now = Date()
        let sessionTitle = sessions.first(where: { $0.id == latest.sessionID })?.title ?? L("Meeting")
        latest.text = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwner = payload.owner.trimmingCharacters(in: .whitespacesAndNewlines)
        if latest.owner != cleanOwner {
            latest.owner = cleanOwner
            latest.assigneeID = nil
            latest.reminderAt = nil
        }
        latest.dueDay = payload.dueDay
        let oldStatus = latest.done ? .done : latest.extended.workflowStatus
        latest.done = payload.status.isTerminalDone
        latest.completedAt = payload.status.isTerminalDone ? (latest.completedAt ?? now) : nil
        latest.reminderAt = latest.done ? nil : payload.reminderAt
        latest.extended.workflowStatus = payload.status
        latest.extended.priority = payload.priority
        latest.extended.issueKind = payload.issueKind
        latest.extended.parentEpicKey = payload.parentEpicKey
        latest.extended.reminderRule = payload.reminderRule
        latest.extended.scheduledDiscussions = payload.scheduledDiscussions
        latest.extended.contextNotes = String(payload.contextNotes.prefix(8_000))
        if oldStatus != payload.status {
            latest.extended.appendHistory(TaskMeetingContextEntry(
                sessionID: latest.sessionID,
                meetingTitle: sessionTitle,
                observedAt: now,
                previousStatus: oldStatus,
                updatedStatus: payload.status,
                note: L("Status changed to %@", payload.status.localizedTitle),
                source: .userEdit
            ))
        }
        latest.updatedAt = now
        let ok = await updateTask(latest)
        if ok {
            await reconcileTaskNotifications()
        }
        return ok
    }

    func applyExternalSyncMutations(_ mutations: [TaskSyncLocalMutation]) async throws {
        let now = Date()
        let importSessionID = TaskExtendedMetadata.externalImportsSessionID
        let importOutcomeID = TaskExtendedMetadata.externalImportsOutcomeID
        var importedNextOrdinal = (tasks.filter { $0.sessionID == importSessionID }.map(\.ordinal).max() ?? -1) + 1

        for mutation in mutations {
            if let existingID = mutation.existingTaskID,
               var existingTask = tasks.first(where: { $0.id == existingID }) {
                existingTask.text = mutation.title
                if !mutation.owner.isEmpty { existingTask.owner = mutation.owner }
                if let dueDay = mutation.dueDay { existingTask.dueDay = dueDay }
                if let dueAt = mutation.dueAt { existingTask.dueAt = dueAt }
                existingTask.done = mutation.done
                existingTask.completedAt = mutation.done ? (mutation.completedAt ?? existingTask.completedAt ?? now) : nil
                if existingTask.done { existingTask.reminderAt = nil }
                existingTask.extended.workflowStatus = mutation.newStatus
                existingTask.extended.applyDoneFlag(mutation.done)
                if let prio = mutation.priority { existingTask.extended.priority = prio }
                if mutation.issueKind != .task { existingTask.extended.issueKind = mutation.issueKind }
                if let epicKey = mutation.parentEpicKey, !epicKey.isEmpty { existingTask.extended.parentEpicKey = epicKey }
                existingTask.extended.appendContextNote(mutation.contextAddition)
                existingTask.extended.appendHistory(mutation.historyEntry)
                existingTask.extended.upsertBinding(mutation.binding)
                if let rule = existingTask.extended.reminderRule, rule.isEnabled {
                    existingTask.reminderAt = rule.nextFireDate(
                        after: now,
                        dueDay: existingTask.dueDay,
                        dueAt: existingTask.dueAt,
                        status: existingTask.extended.workflowStatus,
                        done: existingTask.done,
                        scheduledDiscussions: existingTask.extended.scheduledDiscussions
                    )
                }
                existingTask.updatedAt = now
                try await store.upsertTask(existingTask)
                updateTaskInDocument(existingTask)
            } else {
                let alreadyBound = tasks.contains { task in
                    task.extended.externalBindings.contains { b in
                        b.provider == mutation.binding.provider &&
                            (b.externalID == mutation.binding.externalID ||
                             (b.externalKey != nil && b.externalKey == mutation.binding.externalKey))
                    }
                }
                guard !alreadyBound else { continue }
                var ext = TaskExtendedMetadata(
                    workflowStatus: mutation.newStatus,
                    priority: mutation.priority,
                    issueKind: mutation.issueKind,
                    parentEpicKey: mutation.parentEpicKey,
                    contextNotes: mutation.contextAddition,
                    contextHistory: [mutation.historyEntry],
                    externalBindings: [mutation.binding]
                )
                ext.applyDoneFlag(mutation.done)
                let item = IOSMeetingTaskItem(
                    id: UUID(),
                    sessionID: importSessionID,
                    outcomeID: importOutcomeID,
                    ordinal: importedNextOrdinal,
                    text: mutation.title,
                    owner: mutation.owner,
                    assigneeID: nil,
                    dueDay: mutation.dueDay,
                    dueAt: mutation.dueAt,
                    reminderAt: nil,
                    done: mutation.done,
                    completedAt: mutation.completedAt,
                    updatedAt: now,
                    extended: ext
                )
                importedNextOrdinal += 1
                try await store.upsertTask(item)
                if let session = try? await store.session(importSessionID),
                   replica.workspaceDoc.sessions[importSessionID] == nil {
                    upsertSessionIntoDoc(session, fieldChanges: .all)
                }
                let v = replica.workspaceDoc.nextVersion()
                replica.workspaceDoc.upsertTask(toSyncedTask(item, version: v))
            }
        }
        try await persistReplicaCheckpoint()
        await reloadFromStore()
        await reconcileTaskNotifications()
        scheduleSync(delayMilliseconds: 250)
    }
}
