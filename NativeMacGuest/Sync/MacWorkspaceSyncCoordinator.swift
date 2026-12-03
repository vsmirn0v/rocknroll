import Combine
import CloudKit
import ConferenceCore
import Foundation
import Network
import os

@MainActor
final class MacWorkspaceSyncCoordinator: ObservableObject {
    enum SyncZoneKind: Hashable, CaseIterable, Sendable {
        case library
        case transcripts
        case schedule
    }

    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastLibrarySyncAt: Date?
    @Published private(set) var syncError: String?
    @Published private(set) var isSyncing = false
    @Published private(set) var isManualSyncing = false
    @Published private(set) var hasProlongedSyncFailure = false
    @Published private(set) var nextRetryAt: Date?
    @Published private(set) var historyTopologyRevision: UInt64 = 0
    private(set) var lastCloudSaveCompletedAt: Date?

    let deviceID: String
    var onTranscriptChanged: ((UUID) -> Void)?
    var onTaskSyncPreferencesChanged: ((TaskSyncPreferences) -> Void)?
    var onJiraHandoverPacketsChanged: (() -> Void)?
    var assistantSyncInputProvider: (() async -> AssistantCloudSync.LocalSnapshotInput)?
    var onAssistantSettingsSynced: (([String: SyncedMeetingContextSettings], AssistantLocalSyncBaseline?) async -> AssistantLocalSyncBaseline?)?
    var isApplyingRemoteAssistantSettings: (() -> Bool)?
    private let meetingLibrary: MeetingLibraryController
    private let notes: MeetingNotesController
    private let assistant: AssistantDataStore
    private weak var attentionStore: AttentionStore?
    private let journalProvider: (UUID) -> MeetingWorkspaceJournal?
    private let obsidianExportNow: () async -> Void
    private weak var calendar: CalendarMeetingStore?
    private let syncPreferences: RoomSyncCoordinator
    private let libraryTransport: AnyCloudZoneTransport<MeetingLibrarySyncRecord>
    private let transcriptTransport: AnyCloudZoneTransport<MeetingTranscriptSyncRecord>
    private let scheduleTransport: AnyCloudZoneTransport<MeetingScheduleSyncRecord>
    let archiveStore: TranscriptArchiveStore

    private let replicaURL: URL
    private let cursorsURL: URL
    private let transcriptSidecarURL: URL
    private let replicaDiskState: OSAllocatedUnfairLock<ReplicaDiskState>
    private var replicaLoaded = false
    private var replicaDiskLoadCompleted = false
    private var replicaLoadTask: Task<Void, Never>?
    private var needsPersistAfterReplicaLoad = false
    private let replicaWriter: MacWorkspaceReplicaWriter<ReplicaWriteSnapshot>
    private var replica: ReplicaState {
        didSet { replicaRevision &+= 1 }
    }
    private(set) var replicaRevision: UInt64 = 0
    private var cachedVisibleCardIDs: (revision: UInt64, ids: Set<UUID>)?
    private var cachedHistoryMembers: (cardsRevision: UInt64, replicaRevision: UInt64, byRoot: [UUID: [UUID]])?
    private var cachedRelatedSnapshotIndex: (cardsRevision: UInt64, replicaRevision: UInt64, byCanonical: [UUID: [UUID]], byRoot: [UUID: [UUID]])?
    private var started = false
    private var pendingSyncTask: Task<Void, Never>?
    private var pendingSyncAt: Date?
    private var needsAnotherPass = false
    private var localHistoryNeedsReconciliation = true
    private(set) var localReconciliationCount = 0
    private let now: () -> Date
    private var activeSyncTask: Task<Void, Never>?
    private var applyingRemoteTranscript = false

    private var activeLegsBySession: [UUID: DeviceParticipationLeg] = [:]
    private var micIntervalsBySession: [UUID: [DateInterval]] = [:]
    private var micOpenStartBySession: [UUID: Date] = [:]
    private var remoteEventIDsBySession: [UUID: Set<String>] = [:]
    private var archivedFingerprints: [UUID: Int] = [:]
    private var archiveTask: Task<Void, Never>?
    private var loggedInitialSyncTiming = false

    private var lastLocalSchedule: (meetings: [CalendarMeeting], bindings: [String: URL], suppressed: [String: Date], activeCalendarIDs: Set<String>)?
    private var cancellables: Set<AnyCancellable> = []
    private var pathMonitor: NWPathMonitor?
    private var reachabilityOnline = true
    private var cloudBackoffUntil: Date = .distantPast
    private var consecutiveCloudBackoffs = 0
    private var firstUnresolvedFailureAt: Date?
    private var consecutiveUnresolvedFailures = 0
    private var deferredForActiveMeeting = false
    private var requestedZones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases)
    var backoffGate: CloudKitBackoffGate
    var hasActiveMeeting: () -> Bool = { false }
    private enum DeferredHistoryMerge: Error { case unsavedNotes }

    private struct ReplicaWriteSnapshot: Equatable, Sendable {
        let revision: UInt64
        let state: ReplicaState

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.revision == rhs.revision
        }
    }

    private struct ReplicaDiskState: Sendable {
        var metaDigest: String?
        var cursorsDigest: String?
        var chunkDigests: [String: String]
    }

    private struct ReplicaState: Codable, Equatable, Sendable {
        var workspaceDoc: MeetingWorkspaceSyncDocument
        var scheduleDoc: CalendarScheduleSyncDocument
        var libraryToken: Data?
        var transcriptToken: Data?
        var scheduleToken: Data?
        var zoneGenerations: [String: String] = [:]
        var acknowledgedLibraryDigests: [String: String] = [:]
        var acknowledgedTranscriptDigests: [String: String] = [:]
        var acknowledgedScheduleDigests: [String: String] = [:]
        var knownLocalSessions: Set<UUID> = []
        var localAttendance: [UUID: DeviceParticipationLeg]?
        var calendarLinks: [UUID: SyncValue<MeetingCalendarAssociation?>]?
        var historyGroups: [UUID: SyncValue<UUID?>]?
        var pendingHistoryApply: Set<UUID>?
        var pendingCloudSessions: Set<UUID>?
        var pendingCloudSettings: Set<String>?
        var lastExportedNoteMarkdown: [UUID: String] = [:]
        var lastExportedOutcomes: [UUID: ExportedOutcomeSnapshot] = [:]
        var lastExportedTaskIDs: [UUID: Set<UUID>] = [:]
        var lastExportedProfile: PersonalTaskProfile?
        var lastExportedSettingsRaw: [String: SettingsFingerprint] = [:]
        var lastRemoteSettingsRaw: [String: SettingsFingerprint] = [:]
        var lastExportedAssistantBaseline: AssistantLocalSyncBaseline?
        var migratedFromLegacyFormat: Bool = false

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.workspaceDoc == rhs.workspaceDoc &&
                lhs.scheduleDoc == rhs.scheduleDoc &&
                lhs.libraryToken == rhs.libraryToken &&
                lhs.transcriptToken == rhs.transcriptToken &&
                lhs.scheduleToken == rhs.scheduleToken &&
                lhs.zoneGenerations == rhs.zoneGenerations &&
                lhs.acknowledgedLibraryDigests == rhs.acknowledgedLibraryDigests &&
                lhs.acknowledgedTranscriptDigests == rhs.acknowledgedTranscriptDigests &&
                lhs.acknowledgedScheduleDigests == rhs.acknowledgedScheduleDigests &&
                lhs.knownLocalSessions == rhs.knownLocalSessions &&
                lhs.localAttendance == rhs.localAttendance &&
                lhs.calendarLinks == rhs.calendarLinks &&
                lhs.historyGroups == rhs.historyGroups &&
                lhs.pendingHistoryApply == rhs.pendingHistoryApply &&
                lhs.pendingCloudSessions == rhs.pendingCloudSessions &&
                lhs.pendingCloudSettings == rhs.pendingCloudSettings &&
                lhs.lastExportedNoteMarkdown == rhs.lastExportedNoteMarkdown &&
                lhs.lastExportedOutcomes == rhs.lastExportedOutcomes &&
                lhs.lastExportedTaskIDs == rhs.lastExportedTaskIDs &&
                lhs.lastExportedProfile == rhs.lastExportedProfile &&
                lhs.lastExportedSettingsRaw == rhs.lastExportedSettingsRaw &&
                lhs.lastRemoteSettingsRaw == rhs.lastRemoteSettingsRaw &&
                lhs.lastExportedAssistantBaseline == rhs.lastExportedAssistantBaseline
        }

        private enum CodingKeys: String, CodingKey {
            case workspaceDoc, scheduleDoc, libraryToken, transcriptToken, scheduleToken
            case zoneGenerations
            case acknowledgedLibraryDigests, acknowledgedTranscriptDigests, acknowledgedScheduleDigests
            case acknowledgedLibrary, acknowledgedTranscripts, acknowledgedSchedule
            case knownLocalSessions, localAttendance, calendarLinks, historyGroups
            case pendingHistoryApply, pendingCloudSessions, pendingCloudSettings
            case lastExportedNoteMarkdown, lastExportedOutcomes, lastExportedTaskIDs
            case lastExportedProfile, lastExportedSettingsRaw, lastRemoteSettingsRaw
            case lastExportedAssistantBaseline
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

            knownLocalSessions = try c.decodeIfPresent(Set<UUID>.self, forKey: .knownLocalSessions) ?? []
            localAttendance = try c.decodeIfPresent([UUID: DeviceParticipationLeg].self, forKey: .localAttendance)
            calendarLinks = try c.decodeIfPresent([UUID: SyncValue<MeetingCalendarAssociation?>].self, forKey: .calendarLinks)
            historyGroups = try c.decodeIfPresent([UUID: SyncValue<UUID?>].self, forKey: .historyGroups)
            pendingHistoryApply = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingHistoryApply)
            pendingCloudSessions = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingCloudSessions)
            pendingCloudSettings = try c.decodeIfPresent(Set<String>.self, forKey: .pendingCloudSettings)
            lastExportedNoteMarkdown = try c.decodeIfPresent([UUID: String].self, forKey: .lastExportedNoteMarkdown) ?? [:]
            lastExportedOutcomes = try c.decodeIfPresent([UUID: ExportedOutcomeSnapshot].self, forKey: .lastExportedOutcomes) ?? [:]
            lastExportedTaskIDs = try c.decodeIfPresent([UUID: Set<UUID>].self, forKey: .lastExportedTaskIDs) ?? [:]
            lastExportedProfile = try c.decodeIfPresent(PersonalTaskProfile.self, forKey: .lastExportedProfile)
            lastExportedSettingsRaw = try c.decodeIfPresent([String: SettingsFingerprint].self, forKey: .lastExportedSettingsRaw) ?? [:]
            lastRemoteSettingsRaw = try c.decodeIfPresent([String: SettingsFingerprint].self, forKey: .lastRemoteSettingsRaw) ?? [:]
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
            try c.encode(knownLocalSessions, forKey: .knownLocalSessions)
            try c.encodeIfPresent(localAttendance, forKey: .localAttendance)
            try c.encodeIfPresent(calendarLinks, forKey: .calendarLinks)
            try c.encodeIfPresent(historyGroups, forKey: .historyGroups)
            try c.encodeIfPresent(pendingHistoryApply, forKey: .pendingHistoryApply)
            try c.encodeIfPresent(pendingCloudSessions, forKey: .pendingCloudSessions)
            try c.encodeIfPresent(pendingCloudSettings, forKey: .pendingCloudSettings)
            try c.encode(lastExportedNoteMarkdown, forKey: .lastExportedNoteMarkdown)
            try c.encode(lastExportedOutcomes, forKey: .lastExportedOutcomes)
            try c.encode(lastExportedTaskIDs, forKey: .lastExportedTaskIDs)
            try c.encodeIfPresent(lastExportedProfile, forKey: .lastExportedProfile)
            try c.encode(lastExportedSettingsRaw, forKey: .lastExportedSettingsRaw)
            try c.encode(lastRemoteSettingsRaw, forKey: .lastRemoteSettingsRaw)
            try c.encodeIfPresent(lastExportedAssistantBaseline, forKey: .lastExportedAssistantBaseline)
        }
    }

    private struct ExportedOutcomeSnapshot: Codable, Equatable, Sendable {
        var stateRaw: String
        var summary: String
        var decisions: [String]
        var openQuestions: [String]
    }

    private struct SettingsFingerprint: Codable, Equatable, Sendable {
        var scopeKey: String
        var title: String
        var sameRoomTransition: String?
        var attentionMode: String?
        var urgency: String?
        var suggestReplies: Bool?
        var about: String?
        var matters: String?
        var never: String?
        var people: [String]?
        var autoJoin: Bool?
        var autoFacilitatorSkillID: String?
        var autoFacilitatorPresetID: String? = nil
        var autoEngagementMode: String? = nil
        var coreOutcomePolicyOverride: String? = nil
        var exportDestinationIDOverride: String? = nil
        var routeEntireMeetingOverride: Bool? = nil
        var jiraBoardURL: String?
        var jiraProjectKeys: [String]?
        var autoExportOverrides: MeetingAutoExportOverrides = .init()
        var guidanceTexts: [String]
    }

    init(
        storageRoot: URL,
        meetingLibrary: MeetingLibraryController,
        notes: MeetingNotesController,
        assistant: AssistantDataStore,
        attentionStore: AttentionStore?,
        journalProvider: @escaping (UUID) -> MeetingWorkspaceJournal?,
        obsidianExportNow: @escaping () async -> Void,
        calendar: CalendarMeetingStore?,
        syncPreferences: RoomSyncCoordinator,
        archiveStore: TranscriptArchiveStore? = nil,
        libraryTransport: AnyCloudZoneTransport<MeetingLibrarySyncRecord>? = nil,
        transcriptTransport: AnyCloudZoneTransport<MeetingTranscriptSyncRecord>? = nil,
        scheduleTransport: AnyCloudZoneTransport<MeetingScheduleSyncRecord>? = nil,
        backoffGate: CloudKitBackoffGate = CloudKitBackoffGate(),
        now: @escaping () -> Date = Date.init
    ) {
        self.backoffGate = backoffGate
        self.now = now
        self.deviceID = syncPreferences.deviceID
        self.meetingLibrary = meetingLibrary
        self.notes = notes
        self.assistant = assistant
        self.attentionStore = attentionStore
        self.journalProvider = journalProvider
        self.obsidianExportNow = obsidianExportNow
        self.calendar = calendar
        self.syncPreferences = syncPreferences
        self.archiveStore = archiveStore ?? TranscriptArchiveStore(preferences: .standard)
        self.libraryTransport = libraryTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingLibrarySyncRecord>(zoneName: "MeetingLibrary", subscriptionID: "MeetingLibraryChanges")
        )
        self.transcriptTransport = transcriptTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingTranscriptSyncRecord>(zoneName: "MeetingTranscripts", subscriptionID: "MeetingTranscriptsChanges")
        )
        self.scheduleTransport = scheduleTransport ?? AnyCloudZoneTransport(
            CloudEnvelopeTransport<MeetingScheduleSyncRecord>(zoneName: "MeetingSchedule", subscriptionID: "MeetingScheduleChanges")
        )
        let replicaURL = storageRoot.appendingPathComponent("workspace-sync-replica.json")
        let cursorsURL = storageRoot.appendingPathComponent("workspace-sync-cursors.json")
        let transcriptSidecarURL = storageRoot.appendingPathComponent("workspace-sync-transcripts")
        self.replicaURL = replicaURL
        self.cursorsURL = cursorsURL
        self.transcriptSidecarURL = transcriptSidecarURL
        self.replica = ReplicaState(
            workspaceDoc: MeetingWorkspaceSyncDocument(device: syncPreferences.deviceID),
            scheduleDoc: CalendarScheduleSyncDocument(device: syncPreferences.deviceID)
        )
        let diskState = OSAllocatedUnfairLock(initialState: ReplicaDiskState(
            metaDigest: nil,
            cursorsDigest: nil,
            chunkDigests: [:]
        ))
        self.replicaDiskState = diskState
        self.replicaWriter = MacWorkspaceReplicaWriter(persisted: nil, debounce: .seconds(2)) { snapshot in
            let cursors = WorkspaceSyncCursorState(
                libraryToken: snapshot.state.libraryToken,
                transcriptToken: snapshot.state.transcriptToken,
                scheduleToken: snapshot.state.scheduleToken,
                zoneGenerations: snapshot.state.zoneGenerations,
                acknowledgedLibraryDigests: snapshot.state.acknowledgedLibraryDigests,
                acknowledgedTranscriptDigests: snapshot.state.acknowledgedTranscriptDigests,
                acknowledgedScheduleDigests: snapshot.state.acknowledgedScheduleDigests,
                cloudTranscriptIndex: snapshot.state.workspaceDoc.cloudTranscriptIndex
            )
            var metadata = snapshot.state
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
                try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
                try metadataData.write(to: replicaURL, options: .atomic)
                state.metaDigest = metaDigest
            }
            try WorkspaceSyncCursorSidecar.sync(
                cursors,
                persistedDigest: &state.cursorsDigest,
                to: cursorsURL
            )
            try WorkspaceTranscriptChunkSidecar.sync(
                chunks: snapshot.state.workspaceDoc.transcriptChunks,
                persistedDigests: &state.chunkDigests,
                to: transcriptSidecarURL
            )
            diskState.withLock { $0 = state }
        }
    }

    deinit {
        pathMonitor?.cancel()
    }

    func start() {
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
        monitor.start(queue: DispatchQueue(label: "dev.vsmirn0v.mac.workspace.reachability"))
        pathMonitor = monitor
        installObservers()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadReplicaFromDiskIfNeeded()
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
            self.scheduleSync(delayMilliseconds: 2_000)
        }
    }

    /// Local edits are batched, while cloud-only requests respect the retry deadline.
    func scheduleSync(
        delayMilliseconds: Int = 2_000,
        localChanges: Bool = true,
        zones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases),
        userInitiated: Bool = false
    ) {
        requestedZones.formUnion(zones)
        if localChanges { localHistoryNeedsReconciliation = true }
        if userInitiated { isManualSyncing = true }
        if !userInitiated && hasActiveMeeting() {
            deferredForActiveMeeting = true
            return
        }
        if activeSyncTask != nil {
            needsAnotherPass = true
            return
        }
        let batchingDelay = delayMilliseconds == 0 ? 0 : max(2_000, delayMilliseconds)
        let effectiveBackoff = max(cloudBackoffUntil, backoffGate.backoffUntil(now: now()) ?? .distantPast)
        let retryDelay = max(0, Int(ceil(effectiveBackoff.timeIntervalSince(now()) * 1000)))
        let delay: Int
        if userInitiated {
            delay = 0
        } else if localChanges || localHistoryNeedsReconciliation {
            // Reconcile local changes promptly into the on-disk replica even while cloud sync is backed off.
            delay = batchingDelay
        } else {
            delay = max(batchingDelay, retryDelay)
        }
        let scheduledAt = now().addingTimeInterval(Double(delay) / 1000)
        // Keep the first deadline in a batch so continuous transcript updates still upload.
        if !userInitiated, let pendingSyncAt, pendingSyncTask != nil, pendingSyncAt <= scheduledAt { return }
        pendingSyncTask?.cancel()
        pendingSyncAt = scheduledAt
        pendingSyncTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard !Task.isCancelled, let self else { return }
            if !userInitiated && self.hasActiveMeeting() {
                self.deferredForActiveMeeting = true
                self.pendingSyncTask = nil
                self.pendingSyncAt = nil
                return
            }
            await self.synchronizeNow(localChanges: false, zones: self.requestedZones, userInitiated: userInitiated)
        }
    }

    func requestManualSync() {
        scheduleSync(
            delayMilliseconds: 0,
            localChanges: true,
            zones: Set(SyncZoneKind.allCases),
            userInitiated: true
        )
    }

    func noteActiveMeetingsChanged() {
        guard deferredForActiveMeeting, !hasActiveMeeting() else { return }
        deferredForActiveMeeting = false
        scheduleSync(
            delayMilliseconds: 1_500,
            localChanges: localHistoryNeedsReconciliation,
            zones: requestedZones.isEmpty ? Set(SyncZoneKind.allCases) : requestedZones
        )
    }

    func synchronizeNow(
        localChanges: Bool = true,
        zones: Set<SyncZoneKind> = Set(SyncZoneKind.allCases),
        userInitiated: Bool = false
    ) async {
        requestedZones.formUnion(zones)
        if localChanges { localHistoryNeedsReconciliation = true }
        if userInitiated { isManualSyncing = true }
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        pendingSyncAt = nil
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
        // The owner arms follow-up work only after releasing the active task.
        // A retry fired while the finishing pass was awaiting could otherwise be lost.
        let effectiveBackoff = max(cloudBackoffUntil, backoffGate.backoffUntil(now: now()) ?? .distantPast)
        if needsAnotherPass {
            scheduleSync(localChanges: localHistoryNeedsReconciliation, zones: requestedZones)
        } else if now() < effectiveBackoff {
            let delay = max(1, Int(ceil(effectiveBackoff.timeIntervalSince(now()) * 1000)))
            scheduleSync(delayMilliseconds: delay, localChanges: false, zones: requestedZones)
        }
    }

    func canonicalSessionID(_ id: UUID) -> UUID {
        replica.workspaceDoc.resolveCanonicalSessionID(for: id)
    }

    private func historyGroupLink(_ id: UUID) -> SyncValue<UUID?>? {
        let local = replica.historyGroups?[id]
        let synced = replica.workspaceDoc.sessions[id]?.historyGroupParent
        if let local, let synced { return local.merging(synced) }
        return local ?? synced
    }

    private func visibleCardIDs() -> Set<UUID> {
        let rev = meetingLibrary.cardsRevision
        if let cached = cachedVisibleCardIDs, cached.revision == rev {
            return cached.ids
        }
        let ids = Set(meetingLibrary.cards.map(\.sessionID))
        cachedVisibleCardIDs = (rev, ids)
        return ids
    }

    private func linkedHistoryMembersByRoot() -> [UUID: [UUID]] {
        let cardsRev = meetingLibrary.cardsRevision
        let repRev = replicaRevision
        if let cached = cachedHistoryMembers,
           cached.cardsRevision == cardsRev,
           cached.replicaRevision == repRev {
            return cached.byRoot
        }
        let visible = visibleCardIDs()
        var candidates: Set<UUID> = []
        for (id, session) in replica.workspaceDoc.sessions {
            if session.canonicalSessionID != nil || session.historyGroupParent != nil {
                candidates.insert(id)
            }
        }
        if let localGroups = replica.historyGroups {
            for (id, link) in localGroups where link.value != nil {
                candidates.insert(id)
            }
        }
        var byRoot: [UUID: [UUID]] = [:]
        for candidate in candidates {
            let resolved = replica.workspaceDoc.resolveHistorySessionID(for: candidate, visibleIDs: visible) {
                replica.historyGroups?[$0]
            }
            if resolved != candidate {
                byRoot[resolved, default: []].append(candidate)
            }
        }
        cachedHistoryMembers = (cardsRev, repRev, byRoot)
        return byRoot
    }

    func historySessionID(_ id: UUID) -> UUID {
        replica.workspaceDoc.resolveHistorySessionID(for: id, visibleIDs: visibleCardIDs()) {
            replica.historyGroups?[$0]
        }
    }

    private func relatedSnapshotIndex() -> (byCanonical: [UUID: [UUID]], byRoot: [UUID: [UUID]]) {
        let cardsRev = meetingLibrary.cardsRevision
        let repRev = replicaRevision
        if let cached = cachedRelatedSnapshotIndex,
           cached.cardsRevision == cardsRev,
           cached.replicaRevision == repRev {
            return (cached.byCanonical, cached.byRoot)
        }
        let visible = visibleCardIDs()
        var byCanonical: [UUID: [UUID]] = [:]
        var byRoot: [UUID: [UUID]] = [:]
        for sid in replica.workspaceDoc.sessions.keys {
            let sidCanonical = canonicalSessionID(sid)
            byCanonical[sidCanonical, default: []].append(sid)
            let sidRoot = replica.workspaceDoc.resolveHistorySessionID(for: sid, visibleIDs: visible) {
                replica.historyGroups?[$0]
            }
            byRoot[sidRoot, default: []].append(sid)
        }
        cachedRelatedSnapshotIndex = (cardsRev, repRev, byCanonical, byRoot)
        return (byCanonical, byRoot)
    }

    func relatedSnapshotSessionIDs(for id: UUID, includeHistoryGroup: Bool = true) -> [UUID] {
        let canonical = canonicalSessionID(id)
        let root = includeHistoryGroup ? historySessionID(canonical) : canonical
        let index = relatedSnapshotIndex()
        var ids: Set<UUID> = [id, canonical, root]
        if let canonicalMatches = index.byCanonical[canonical] {
            ids.formUnion(canonicalMatches)
        }
        if includeHistoryGroup {
            if let rootCanonicalMatches = index.byCanonical[root] {
                ids.formUnion(rootCanonicalMatches)
            }
            if let rootMatches = index.byRoot[root] {
                ids.formUnion(rootMatches)
            }
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    func setHistoryGroup(sessionID: UUID, parent: UUID?) {
        let source = canonicalSessionID(sessionID)
        let target = parent.map(historySessionID)
        guard source != target else { return }
        if let previous = historyGroupLink(source), previous.value == target { return }
        let link = SyncValue(target, version: replica.workspaceDoc.nextVersion())
        if replica.historyGroups == nil { replica.historyGroups = [:] }
        replica.historyGroups?[source] = link
        if var session = replica.workspaceDoc.sessions[source] {
            session.historyGroupParent = link
            replica.workspaceDoc.upsertSession(session)
        }
        historyTopologyRevision &+= 1
        objectWillChange.send()
        persistReplica()
        scheduleSync(delayMilliseconds: 100)
    }

    func historyConversation(for id: UUID, in journal: MeetingWorkspaceJournal) -> MeetingWorkspaceSession? {
        let root = historySessionID(id)
        let extraIDs = linkedHistoryMembersByRoot()[root] ?? []
        if extraIDs.isEmpty {
            return journal.session(id: root)
        }
        var related: [MeetingWorkspaceSession] = []
        if let primary = journal.session(id: root) {
            related.append(primary)
        }
        for memberID in extraIDs {
            if let member = journal.session(id: memberID) {
                related.append(member)
            }
        }
        guard !related.isEmpty else { return nil }
        if related.count == 1 {
            return related[0]
        }
        var session = related.first(where: { $0.id == root })
            ?? related.min(by: { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) })!
        var byID: [String: MeetingWorkspaceEvent] = [:]
        for item in related.flatMap(\.events) {
            let known = byID[item.id]
            var latest = known.map { $0.revisions.count > item.revisions.count ? $0 : item } ?? item
            latest.isBookmarked = item.isBookmarked || known?.isBookmarked == true
            byID[item.id] = latest
        }
        session.events = byID.values.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        session.endedAt = related.contains(where: { $0.endedAt == nil }) ? nil : related.compactMap(\.endedAt).max()
        return session
    }

    func syncedTranscriptEvents(for sessionIDs: [UUID]) -> [SyncedTranscriptEvent] {
        var seen = Set<UUID>()
        var byEventID: [String: SyncedTranscriptEvent] = [:]
        for rawID in sessionIDs {
            let canonical = canonicalSessionID(rawID)
            guard seen.insert(canonical).inserted else { continue }
            for event in replica.workspaceDoc.mergedTranscript(for: canonical) {
                byEventID[event.id] = event
            }
        }
        return byEventID.values.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
    }

    func syncedTranscriptEventsAsync(for sessionIDs: [UUID]) async -> [SyncedTranscriptEvent] {
        let canonicalIDs = Array(Set(sessionIDs.map { canonicalSessionID($0) }))
        guard !canonicalIDs.isEmpty else { return [] }
        let doc = replica.workspaceDoc
        return await Task.detached(priority: .userInitiated) {
            var byEventID: [String: SyncedTranscriptEvent] = [:]
            for canonical in canonicalIDs {
                for event in doc.mergedTranscript(for: canonical) {
                    byEventID[event.id] = event
                }
            }
            return byEventID.values.sorted { ($0.occurredAt, $0.id) < ($1.occurredAt, $1.id) }
        }.value
    }

    func association(for id: UUID) -> MeetingCalendarAssociation? {
        calendarLink(for: id)?.value
    }

    private func calendarLink(for id: UUID) -> SyncValue<MeetingCalendarAssociation?>? {
        let canonical = canonicalSessionID(id)
        let local = replica.calendarLinks?[canonical]
        let synced = replica.workspaceDoc.sessions[canonical]?.calendarAssociation
        if let local, let synced { return local.merging(synced) }
        return local ?? synced
    }

    func recordCalendarAssociation(_ value: MeetingCalendarAssociation?, sessionID: UUID) {
        let id = canonicalSessionID(sessionID)
        if let current = calendarLink(for: id), current.value == value { return }
        let change = SyncValue(value, version: replica.workspaceDoc.nextVersion())
        if replica.calendarLinks == nil { replica.calendarLinks = [:] }
        replica.calendarLinks?[id] = change
        if var session = replica.workspaceDoc.sessions[id] {
            session.calendarAssociation = change
            replica.workspaceDoc.upsertSession(session)
        }
        objectWillChange.send()
        persistReplica()
        scheduleSync(delayMilliseconds: 200)
    }

    func historySession(matching association: MeetingCalendarAssociation) -> UUID? {
        meetingLibrary.cards.filter { card in
            self.association(for: card.sessionID)?.matches(association) == true
        }.max { $0.updatedAt < $1.updatedAt }.map { canonicalSessionID($0.sessionID) }
    }

    func attendance(for sessionID: UUID) -> [DeviceParticipationLeg] {
        let id = canonicalSessionID(sessionID)
        var legs = replica.workspaceDoc.sessions[id]?.legs ?? [:]
        for (key, leg) in replica.localAttendance ?? [:] where canonicalSessionID(key) == id {
            legs[leg.deviceID] = legs[leg.deviceID]?.merging(leg) ?? leg
        }
        return legs.values.sorted { $0.joinedAt < $1.joinedAt }
    }

    func isHistoryRefreshWriter(for id: UUID, at date: Date) -> Bool {
        let legs = attendance(for: id)
        guard !legs.contains(where: {
            $0.leftAt == nil && date.timeIntervalSince($0.updatedAt) < OutcomeCoordinatorPolicy.activeLegStaleSeconds
        }) else { return false }
        let macWriters = legs.filter { $0.deviceKind == .mac && $0.hasOutcomeWriter }
        return macWriters.map(\.deviceID).min().map { $0 == deviceID } ?? (legs.isEmpty || !syncPreferences.enabled)
    }

    func transcriptReceipt(for id: UUID) -> (received: Bool, pending: Bool) {
        let id = canonicalSessionID(id)
        let remote = attendance(for: id).filter { $0.deviceID != deviceID }
        let devices = Set(remote.filter { $0.transcriptChunkCount > 0 }.map(\.deviceID))
        let delivered = Set(replica.workspaceDoc.transcriptChunks.values.filter {
            $0.sessionID == id && !$0.isDeleted && !$0.events.isEmpty
        }.map(\.deviceID))
        return (!delivered.subtracting([deviceID]).isEmpty, !devices.subtracting(delivered).isEmpty)
    }

    func noteLocalSessionJoined(sessionID: UUID, joinedAt: Date, hasOutcomeWriter: Bool) {
        let id = canonicalSessionID(sessionID)
        let active = activeLegsBySession[id] ?? activeLegsBySession[sessionID]
        if let active, active.leftAt == nil, active.hasOutcomeWriter == hasOutcomeWriter { return }
        var leg = active ?? replica.localAttendance?[id] ?? DeviceParticipationLeg(
            deviceID: deviceID, deviceKind: .mac, joinedAt: joinedAt, updatedAt: joinedAt
        )
        if active?.leftAt != nil || active == nil {
            // An app exit can leave an open interval. Close it at the last durable observation.
            leg.endInterval(at: leg.leftAt ?? leg.updatedAt)
            leg.beginInterval(at: joinedAt)
        }
        leg.leftAt = nil
        leg.hasOutcomeWriter = hasOutcomeWriter
        leg.updatedAt = max(joinedAt, Date())
        storeLocalAttendance(leg, sessionID: id)
    }

    func noteLocalSessionLeft(sessionID: UUID, leftAt: Date) {
        let id = canonicalSessionID(sessionID)
        closeMicIntervalIfNeeded(sessionID: id, at: leftAt)
        let previous = activeLegsBySession[id] ?? activeLegsBySession[sessionID] ??
            replica.localAttendance?[id] ?? replica.localAttendance?[sessionID]
        guard var leg = previous, leg.leftAt == nil else { return }
        leg.endInterval(at: leftAt)
        leg.leftAt = leftAt
        leg.updatedAt = max(leg.updatedAt, leftAt)
        storeLocalAttendance(leg, sessionID: id)
    }

    private func storeLocalAttendance(_ leg: DeviceParticipationLeg, sessionID: UUID) {
        activeLegsBySession[sessionID] = leg
        if replica.localAttendance == nil { replica.localAttendance = [:] }
        replica.localAttendance?[sessionID] = leg
        objectWillChange.send()
        persistReplica()
        scheduleSync(delayMilliseconds: 200)
    }

    func noteMicStateChanged(sessionID: UUID, active: Bool, at: Date = Date()) {
        if active {
            if micOpenStartBySession[sessionID] == nil {
                micOpenStartBySession[sessionID] = at
            }
        } else {
            closeMicIntervalIfNeeded(sessionID: sessionID, at: at)
        }
    }

    /// Pulls any transcript/chat chunks recorded on iPhone into the local journal so Mac outcome
    /// generation incorporates every participant across devices.
    func pullAndMergeTranscripts(for sessionID: UUID, timeoutSeconds: TimeInterval = 15) async {
        await loadReplicaFromDiskIfNeeded()
        guard syncPreferences.enabled, syncPreferences.syncWorkspace, syncPreferences.transcriptRetention != .off else { return }
        let effectiveBackoff = max(cloudBackoffUntil, backoffGate.backoffUntil(now: now()) ?? .distantPast)
        guard now() >= effectiveBackoff else { return }
        do {
            let changes = try await CloudOperationTimeout.run(seconds: timeoutSeconds) { [self] in
                let session = try await connectZone(name: "transcript", transport: transcriptTransport) {
                    self.replica.transcriptToken = nil
                    self.replica.acknowledgedTranscriptDigests.removeAll()
                }
                return try await transcriptTransport.fetch(session: session, after: replica.transcriptToken)
            }
            replica.transcriptToken = changes.token
            let changed = replica.workspaceDoc.mergeTranscriptRecords(changes.records)
            if changed.contains(replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)) || !changes.records.isEmpty {
                applyTranscriptsToJournal(for: [replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)])
            }
            persistReplica()
        } catch is CancellationError {
            return
        } catch {
            syncError = syncErrorDescription(error)
            let ns = error as NSError
            var fields: [String: Any] = ["pass": "transcripts", "domain": ns.domain, "code": ns.code]
            let ts = now()
            if let delay = backoffGate.recordRateLimit(for: error, now: ts)
                ?? CloudKitRateLimit.retryAfter(for: error, consecutiveFailures: consecutiveCloudBackoffs + 1) {
                consecutiveCloudBackoffs += 1
                cloudBackoffUntil = max(cloudBackoffUntil, ts.addingTimeInterval(delay))
                nextRetryAt = cloudBackoffUntil
                fields["retryAfter"] = Int(delay.rounded())
                scheduleSync(delayMilliseconds: 0, localChanges: false)
            }
            probeLog("workspace-sync-error", fields)
        }
    }

    func clearCloudData() async throws {
        await loadReplicaFromDiskIfNeeded()
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        pendingSyncAt = nil
        needsAnotherPass = false
        let inFlight = activeSyncTask
        inFlight?.cancel()
        _ = await inFlight?.value
        activeSyncTask = nil
        do {
            let libSession = try await libraryTransport.connect()
            try await libraryTransport.clear(session: libSession)
        } catch CloudZoneError.noAccount, CloudZoneError.restricted {
        }
        do {
            let trSession = try await transcriptTransport.connect()
            try await transcriptTransport.clear(session: trSession)
        } catch CloudZoneError.noAccount, CloudZoneError.restricted {
        }
        do {
            let calSession = try await scheduleTransport.connect()
            try await scheduleTransport.clear(session: calSession)
        } catch CloudZoneError.noAccount, CloudZoneError.restricted {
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

    // MARK: - Observers

    private func installObservers() {
        attentionStore?.onLocalOutcomeMutation = { [weak self] _ in
            guard let self else { return }
            self.scheduleSync(delayMilliseconds: 250)
        }

        meetingLibrary.$cards.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.scheduleSync(delayMilliseconds: 500)
        }.store(in: &cancellables)

        meetingLibrary.$noteStatus.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.scheduleSync(delayMilliseconds: 700)
        }.store(in: &cancellables)

        assistant.$taskProfile.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.scheduleSync(delayMilliseconds: 300)
        }.store(in: &cancellables)

        assistant.$taskArchiveDates.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.scheduleSync(delayMilliseconds: 300)
        }.store(in: &cancellables)

        if let attentionStore {
            attentionStore.$presets.removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.scheduleSync(delayMilliseconds: 400)
            }.store(in: &cancellables)

            attentionStore.$sameRoomTransitionDefault.removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.scheduleSync(delayMilliseconds: 400)
            }.store(in: &cancellables)

            attentionStore.$seriesTransitions.removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.scheduleSync(delayMilliseconds: 400)
            }.store(in: &cancellables)

            attentionStore.workspaceGuidance.$rules.removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.scheduleSync(delayMilliseconds: 400)
            }.store(in: &cancellables)

            func observeAssistantPref<V: Equatable>(_ publisher: Published<V>.Publisher) {
                publisher.removeDuplicates().dropFirst().sink { [weak self] _ in
                    guard let self, self.isApplyingRemoteAssistantSettings?() != true else { return }
                    self.exportAssistantStateNow()
                }.store(in: &cancellables)
            }
            observeAssistantPref(attentionStore.$selectedSkillIDs)
            observeAssistantPref(attentionStore.$autonomousMeetingVoiceEnabled)
            observeAssistantPref(attentionStore.$realtimeProvider)
            observeAssistantPref(attentionStore.$realtimeModel)
            observeAssistantPref(attentionStore.$realtimeVoice)
            observeAssistantPref(attentionStore.$realtimeEndpoint)
            observeAssistantPref(attentionStore.$realtimeFolderID)
            observeAssistantPref(attentionStore.$realtimeVoiceRole)
            observeAssistantPref(attentionStore.$lastBoardURL)
        }

        meetingLibrary.workspaceJournal.$sessions.removeDuplicates().dropFirst().sink { [weak self] sessions in
            guard let self, !self.applyingRemoteTranscript else { return }
            let hasLiveCall = sessions.contains { $0.endedAt == nil }
            self.scheduleSync(delayMilliseconds: hasLiveCall ? 5_000 : 2_000, zones: [.transcripts])
        }.store(in: &cancellables)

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
                    self.scheduleSync(delayMilliseconds: 400, localChanges: false, zones: [.schedule])
                }
            }
            calendar.onLocalOccurrenceStateChanged = { [weak self] occurrenceKey in
                guard let self else { return }
                if self.replicaDiskLoadCompleted {
                    self.updateSingleLocalOccurrenceState(occurrenceKey: occurrenceKey)
                }
                if self.syncPreferences.enabled && self.syncPreferences.shareCalendar {
                    self.scheduleSync(delayMilliseconds: 300, localChanges: false, zones: [.schedule])
                }
            }
        }
    }

    // MARK: - Sync loop

    private func runSyncLoop() async {
        isSyncing = true
        let recordInitialTiming = !loggedInitialSyncTiming
        let syncPassStartedAt = ProcessInfo.processInfo.systemUptime
        var reconcileMs: Int?
        defer {
            isSyncing = false
            isManualSyncing = false
            if recordInitialTiming && !loggedInitialSyncTiming {
                loggedInitialSyncTiming = true
                var fields: [String: Any] = [
                    "phase": "mac-sync-pass",
                    "ms": Int(((ProcessInfo.processInfo.systemUptime - syncPassStartedAt) * 1000).rounded())
                ]
                if let reconcileMs {
                    fields["reconcileMs"] = reconcileMs
                }
                probeLog("startup-timing", fields)
            }
        }
        await loadReplicaFromDiskIfNeeded()

        repeat {
            needsAnotherPass = false
            let zonesToRun = requestedZones.isEmpty ? Set(SyncZoneKind.allCases) : requestedZones
            requestedZones.removeAll()
            if localHistoryNeedsReconciliation {
                // Clear before awaiting so edits arriving during reconciliation retain a follow-up.
                localHistoryNeedsReconciliation = false
                let reconcileStartedAt = ProcessInfo.processInfo.systemUptime
                do {
                    try await reconcileLocalHistory()
                    let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - reconcileStartedAt) * 1000).rounded())
                    if reconcileMs == nil { reconcileMs = elapsedMs }
                    if recordInitialTiming && !loggedInitialSyncTiming {
                        probeLog("startup-timing", ["phase": "mac-sync-reconcile", "ms": elapsedMs])
                    }
                } catch DeferredHistoryMerge.unsavedNotes {
                    localHistoryNeedsReconciliation = true
                    requestedZones.formUnion(zonesToRun)
                    break
                } catch {
                    localHistoryNeedsReconciliation = true
                    requestedZones.formUnion(zonesToRun)
                    syncError = error.localizedDescription
                    break
                }
            }
            guard syncPreferences.enabled else {
                calendar?.applyRemoteSchedule([], localDeviceID: deviceID)
                break
            }
            let effectiveBackoff = max(cloudBackoffUntil, backoffGate.backoffUntil(now: now()) ?? .distantPast)
            if !isManualSyncing && now() < effectiveBackoff {
                cloudBackoffUntil = effectiveBackoff
                nextRetryAt = effectiveBackoff
                requestedZones.formUnion(zonesToRun)
                break
            }

            syncError = nil
            var hitRateLimit = false
            var anyPassSucceeded = false

            let runLibrary = zonesToRun.contains(.library)
            let runTranscripts = zonesToRun.contains(.transcripts) || runLibrary
            let runSchedule = zonesToRun.contains(.schedule)

            if syncPreferences.syncWorkspace && (runLibrary || runTranscripts) {
                do {
                    let prefetchedTranscripts = runLibrary ? try await syncWorkspacePass() : nil
                    if runLibrary { lastLibrarySyncAt = Date() }
                    if runTranscripts {
                        try await syncTranscriptsPass(prefetched: prefetchedTranscripts)
                    }
                    anyPassSucceeded = true
                } catch is CancellationError {
                    break
                } catch DeferredHistoryMerge.unsavedNotes {
                    requestedZones.formUnion(zonesToRun)
                    break
                } catch {
                    if runLibrary { requestedZones.insert(.library) }
                    if runTranscripts { requestedZones.insert(.transcripts) }
                    syncError = syncErrorDescription(error)
                    let ns = error as NSError
                    var fields: [String: Any] = ["pass": "library", "domain": ns.domain, "code": ns.code]
                    consecutiveUnresolvedFailures += 1
                    let ts = now()
                    if firstUnresolvedFailureAt == nil { firstUnresolvedFailureAt = ts }
                    hasProlongedSyncFailure = consecutiveUnresolvedFailures >= 5 || ts.timeIntervalSince(firstUnresolvedFailureAt!) >= 900
                    if let retryAfter = backoffGate.recordRateLimit(for: error, now: ts)
                        ?? CloudKitRateLimit.retryAfter(for: error, consecutiveFailures: consecutiveCloudBackoffs + 1) {
                        consecutiveCloudBackoffs += 1
                        cloudBackoffUntil = max(cloudBackoffUntil, ts.addingTimeInterval(retryAfter))
                        nextRetryAt = cloudBackoffUntil
                        hitRateLimit = true
                        fields["retryAfter"] = Int(retryAfter.rounded())
                    }
                    probeLog("workspace-sync-error", fields)
                }
            }

            if Task.isCancelled { break }
            if syncPreferences.shareCalendar && runSchedule {
                if !hitRateLimit {
                    do {
                        try await syncCalendarPass()
                        anyPassSucceeded = true
                    } catch is CancellationError {
                        break
                    } catch {
                        requestedZones.insert(.schedule)
                        syncError = syncErrorDescription(error)
                        let ns = error as NSError
                        var fields: [String: Any] = ["pass": "schedule", "domain": ns.domain, "code": ns.code]
                        consecutiveUnresolvedFailures += 1
                        let ts = now()
                        if firstUnresolvedFailureAt == nil { firstUnresolvedFailureAt = ts }
                        hasProlongedSyncFailure = consecutiveUnresolvedFailures >= 5 || ts.timeIntervalSince(firstUnresolvedFailureAt!) >= 900
                        if let retryAfter = backoffGate.recordRateLimit(for: error, now: ts)
                            ?? CloudKitRateLimit.retryAfter(for: error, consecutiveFailures: consecutiveCloudBackoffs + 1) {
                            consecutiveCloudBackoffs += 1
                            cloudBackoffUntil = max(cloudBackoffUntil, ts.addingTimeInterval(retryAfter))
                            nextRetryAt = cloudBackoffUntil
                            hitRateLimit = true
                            fields["retryAfter"] = Int(retryAfter.rounded())
                        }
                        probeLog("workspace-sync-error", fields)
                    }
                } else {
                    requestedZones.insert(.schedule)
                }
            } else if !syncPreferences.shareCalendar {
                calendar?.applyRemoteSchedule([], localDeviceID: deviceID)
            }

            if anyPassSucceeded && !hitRateLimit && syncError == nil {
                consecutiveCloudBackoffs = 0
                cloudBackoffUntil = .distantPast
                backoffGate.recordSuccess()
                firstUnresolvedFailureAt = nil
                consecutiveUnresolvedFailures = 0
                hasProlongedSyncFailure = false
                nextRetryAt = nil
                lastSyncedAt = Date()
                persistReplica()
            } else if anyPassSucceeded {
                lastSyncedAt = Date()
                persistReplica()
            }
            if hitRateLimit { break }
        } while needsAnotherPass && !Task.isCancelled
    }

    private func syncErrorDescription(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == CKError.errorDomain, ns.code == CKError.serviceUnavailable.rawValue {
            return L("iCloud is temporarily unavailable. Sync will retry automatically.")
        }
        return error.localizedDescription
    }

    private func reconcileLocalHistory() async throws {
        localReconciliationCount += 1
        await meetingLibrary.prepare()
        try await applyPendingCloudChanges()
        if let pending = replica.pendingHistoryApply, !pending.isEmpty {
            guard !pending.contains(where: { notes.draft(sessionID: $0)?.isDirty == true }) else {
                throw DeferredHistoryMerge.unsavedNotes
            }
            var recovery = MeetingWorkspaceSyncDocument.LibraryMergeOutcome()
            recovery.changedSessions = pending
            try await persistReplicaCheckpoint()
            guard !pending.contains(where: { notes.draft(sessionID: $0)?.isDirty == true }) else {
                throw DeferredHistoryMerge.unsavedNotes
            }
            try await applyRemoteLibraryReport(recovery)
            replica.pendingHistoryApply = nil
            persistReplica()
            for id in Set(pending.map(canonicalSessionID)) { onTranscriptChanged?(id) }
        }
        var snapshot = try await meetingLibrary.store.localSyncSnapshot(exporterDeviceID: deviceID)
        // Repair tasks consumed by older versions which required a summary record.
        // They are already in the replica, so a CloudKit delta will not resend them.
        var missingTasks = MeetingWorkspaceSyncDocument.LibraryMergeOutcome()
        missingTasks.changedSessions = Set(replica.workspaceDoc.tasks.values.compactMap { task in
            let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: task.sessionID)
            let localIDs = Set(snapshot.outcomesBySession[sid]?.outcome.tasks.map(\.id) ?? [])
            let wasExportedLocally = replica.lastExportedTaskIDs[sid]?.contains(task.id) == true
            return !task.isDeleted.value && !localIDs.contains(task.id) && !wasExportedLocally ? sid : nil
        })
        if !missingTasks.changedSessions.isEmpty {
            try await applyRemoteLibraryReport(missingTasks)
            snapshot = try await meetingLibrary.store.localSyncSnapshot(exporterDeviceID: deviceID)
        }
        ingestLocalSnapshotIntoDocument(snapshot)
        ingestLocalContextSettings()
        await pushAutoExportOverridesToLibrary()
        _ = await ingestLocalAssistantStateIntoDocument()
        await exportLocalTranscriptsAndArchive(snapshot: snapshot)
        let associations = (calendar?.meetings ?? []).compactMap { event -> MeetingCalendarAssociation? in
            guard !event.allDay, !event.tentative, let room = event.roomIdentity else { return nil }
            return MeetingCalendarAssociation(event, room: room)
        }
        let drafts = Set(snapshot.sessions.filter { notes.draft(sessionID: $0.id)?.isDirty == true }.map(\.id))
        let beforeRevision = replicaRevision
        let baseDoc = replica.workspaceDoc
        let inferred = await Task.detached(priority: .utility) { () -> (doc: MeetingWorkspaceSyncDocument, changedSessions: Set<UUID>, redirects: [(loser: UUID, winner: UUID)]) in
            var workingDoc = baseDoc
            var changed = workingDoc.inferCalendarAssociations(from: associations)
            let redirects = workingDoc.coalesceOverlappingSessions(excludingSessions: drafts)
            for redirect in redirects {
                changed.formUnion([redirect.winner, redirect.loser])
            }
            return (workingDoc, changed, redirects)
        }.value
        var report = MeetingWorkspaceSyncDocument.LibraryMergeOutcome()
        let redirects: [(loser: UUID, winner: UUID)]
        if replicaRevision == beforeRevision {
            if inferred.doc != replica.workspaceDoc {
                replica.workspaceDoc = inferred.doc
            }
            report.changedSessions = inferred.changedSessions
            redirects = inferred.redirects
        } else {
            report.changedSessions = replica.workspaceDoc.inferCalendarAssociations(from: associations)
            let currentDrafts = Set(snapshot.sessions.filter { notes.draft(sessionID: $0.id)?.isDirty == true }.map(\.id))
            redirects = replica.workspaceDoc.coalesceOverlappingSessions(excludingSessions: currentDrafts)
            for redirect in redirects {
                report.changedSessions.formUnion([redirect.winner, redirect.loser])
            }
        }
        guard !report.changedSessions.isEmpty else {
            replica.pendingHistoryApply = nil
            persistReplica()
            return
        }
        replica.pendingHistoryApply = report.changedSessions
        try await persistReplicaCheckpoint()
        guard !report.changedSessions.contains(where: { notes.draft(sessionID: $0)?.isDirty == true }) else {
            throw DeferredHistoryMerge.unsavedNotes
        }
        historyTopologyRevision &+= 1
        objectWillChange.send()
        try await applyRemoteLibraryReport(report)
        replica.pendingHistoryApply = nil
        persistReplica()
        for redirect in redirects { onTranscriptChanged?(redirect.winner) }
    }

    private func applyPendingCloudChanges(preMergeLocalNoteMarkdown: [UUID: String] = [:]) async throws {
        guard let sessions = replica.pendingCloudSessions else { return }
        var report = MeetingWorkspaceSyncDocument.LibraryMergeOutcome()
        report.changedSessions = sessions
        report.changedSettingsKeys = replica.pendingCloudSettings ?? []
        try await applyRemoteLibraryReport(report, preMergeLocalNoteMarkdown: preMergeLocalNoteMarkdown)
        replica.pendingCloudSessions = nil
        replica.pendingCloudSettings = nil
        try await persistReplicaCheckpoint()
    }

    private func syncWorkspacePass() async throws -> CloudZoneSession? {
        _ = await ingestLocalAssistantStateIntoDocument()
        let preMergeLocalNoteMarkdown = replica.workspaceDoc.notes.mapValues(\.markdown)
        let zoneSession = try await connectZone(name: "library", transport: libraryTransport) {
            self.replica.libraryToken = nil
            self.replica.acknowledgedLibraryDigests.removeAll()
        }
        let changes = try await libraryTransport.fetch(session: zoneSession, after: replica.libraryToken)

        var roomModes: [String: String] = [:]
        if let attentionStore {
            for preset in attentionStore.presets {
                for binding in preset.bindings {
                    if case .room(let room) = binding {
                        roomModes[room.workspaceFolded] = (preset.sameRoomTransition ?? attentionStore.sameRoomTransitionDefault).rawValue
                    }
                }
            }
        }
        let roomModesSnapshot = roomModes
        let revisionBeforeMerge = replicaRevision
        let baseDoc = replica.workspaceDoc
        let incomingRecords = changes.records
        let draftsBefore = Set(baseDoc.sessions.keys.filter { notes.draft(sessionID: $0)?.isDirty == true })
        let detachedMerge = await Task.detached(priority: .utility) { () -> (doc: MeetingWorkspaceSyncDocument, report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome, redirects: [(loser: UUID, winner: UUID)]) in
            var workingDoc = baseDoc
            var report = workingDoc.mergeLibraryRecords(incomingRecords)
            report.changedSessions.formUnion(workingDoc.inferCalendarAssociations())
            let redirects = workingDoc.coalesceOverlappingSessions(excludingSessions: draftsBefore) { roomIdentity in
                guard let roomIdentity else { return nil }
                return roomModesSnapshot[roomIdentity.workspaceFolded]
            }
            return (workingDoc, report, redirects)
        }.value

        let currentDrafts = Set(replica.workspaceDoc.sessions.keys.filter { notes.draft(sessionID: $0)?.isDirty == true })
        let doc: MeetingWorkspaceSyncDocument
        var report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome
        let redirects: [(loser: UUID, winner: UUID)]
        if replicaRevision == revisionBeforeMerge && currentDrafts == draftsBefore {
            doc = detachedMerge.doc
            report = detachedMerge.report
            redirects = detachedMerge.redirects
        } else {
            var workingDoc = replica.workspaceDoc
            report = workingDoc.mergeLibraryRecords(incomingRecords)
            report.changedSessions.formUnion(workingDoc.inferCalendarAssociations())
            redirects = workingDoc.coalesceOverlappingSessions(excludingSessions: currentDrafts) { roomIdentity in
                guard let roomIdentity else { return nil }
                return roomModesSnapshot[roomIdentity.workspaceFolded]
            }
            doc = workingDoc
        }
        // Cloud fetch can finish while a source note is being edited. Keep the old
        // token and document so the normal note-save notification can retry safely.
        guard !currentDrafts.contains(where: {
            doc.resolveCanonicalSessionID(for: $0) != replica.workspaceDoc.resolveCanonicalSessionID(for: $0)
        }) else { throw DeferredHistoryMerge.unsavedNotes }
        replica.libraryToken = changes.token
        replica.workspaceDoc = doc
        for redirect in redirects {
            report.changedSessions.insert(redirect.winner)
            report.changedSessions.insert(redirect.loser)
        }

        let requiresApply = !report.changedSessions.isEmpty || !report.changedTaskIDs.isEmpty ||
            !report.changedProfileIDs.isEmpty || !report.changedSettingsKeys.isEmpty
        if requiresApply {
            replica.pendingCloudSessions = report.changedSessions
            replica.pendingCloudSettings = report.changedSettingsKeys
            try await persistReplicaCheckpoint()
        }

        // Transcript records arrive in a different zone. Import them before creating
        // export jobs for the incoming meetings, including phone-initiated saves.
        await pushAutoExportOverridesToLibrary(in: doc)
        let globalHasTranscript = (try? await meetingLibrary.store.destination()?.layout.sections.contains(.transcript)) == true
        let overrideWantsTranscript = doc.contextSettings.values.contains(where: { $0.autoExportSettings?.includeTranscript?.value == true })
            || (attentionStore?.presets.contains(where: { $0.autoExportOverrides.includeTranscript == true }) ?? false)
        var prefetchedTranscripts: CloudZoneSession?
        if !report.changedSessions.isEmpty, syncPreferences.transcriptRetention != .off,
           globalHasTranscript || overrideWantsTranscript,
           let session = try? await connectTranscriptZone(),
           (try? await mergeIncomingTranscripts(session: session)) != nil {
            prefetchedTranscripts = session
        }

        if !report.changedSessions.isEmpty {
            historyTopologyRevision &+= 1
            objectWillChange.send()
        }
        if requiresApply {
            // A failed/partial SQLite apply is replayed before the next local export.
            try await applyPendingCloudChanges(preMergeLocalNoteMarkdown: preMergeLocalNoteMarkdown)
        }

        // Export Obsidian (both after incoming remote changes and after local changes), then push updated receipts.
        await obsidianExportNow()
        let postExportSnapshot = try await meetingLibrary.store.localSyncSnapshot(exporterDeviceID: deviceID)
        refreshObsidianReceipts(from: postExportSnapshot)

        let libDoc = replica.workspaceDoc
        let libAck = replica.acknowledgedLibraryDigests
        let pendingResult = await Task.detached(priority: .utility) {
            Self.filterPendingSyncRecords(libDoc.allLibraryRecords, acknowledged: libAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await libraryTransport.save(pendingResult.pending, session: zoneSession)
            if !saved.isEmpty { lastCloudSaveCompletedAt = now() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                let id = record.syncRecordID
                replica.acknowledgedLibraryDigests[id] = savedDigests[id]
                if case .note(let note) = record {
                    try? await meetingLibrary.store.saveNoteSyncBase(note.sessionID, markdown: note.markdown)
                }
            }
        }
        return prefetchedTranscripts
    }

    private func connectTranscriptZone() async throws -> CloudZoneSession {
        try await connectZone(name: "transcript", transport: transcriptTransport) {
            self.replica.transcriptToken = nil
            self.replica.acknowledgedTranscriptDigests.removeAll()
        }
    }

    @discardableResult
    private func mergeIncomingTranscripts(session: CloudZoneSession, requeueObsidian: Bool = false) async throws -> Set<UUID> {
        let changes = try await transcriptTransport.fetch(session: session, after: replica.transcriptToken)
        replica.transcriptToken = changes.token
        let changedSessions = replica.workspaceDoc.mergeTranscriptRecords(changes.records)

        if !changedSessions.isEmpty {
            applyTranscriptsToJournal(for: changedSessions)
            archiveUpdatedSessions(Array(changedSessions))
            for id in changedSessions { onTranscriptChanged?(id) }
            if requeueObsidian,
               (try? await meetingLibrary.store.requeueObsidianTranscriptsIfNeeded(sessionIDs: changedSessions)) == true {
                await obsidianExportNow()
                if let postExportSnapshot = try? await meetingLibrary.store.localSyncSnapshot(exporterDeviceID: deviceID) {
                    refreshObsidianReceipts(from: postExportSnapshot)
                }
            }
        }
        return changedSessions
    }

    private func syncTranscriptsPass(prefetched: CloudZoneSession?) async throws {
        let retention = syncPreferences.transcriptRetention
        if retention == .off && replica.workspaceDoc.expiredCloudTranscriptRecordIDs(retention: retention).isEmpty { return }
        let zoneSession: CloudZoneSession
        if let prefetched {
            zoneSession = prefetched
        } else {
            zoneSession = try await connectTranscriptZone()
            if retention != .off { try await mergeIncomingTranscripts(session: zoneSession, requeueObsidian: true) }
        }

        let txDoc = replica.workspaceDoc
        let txAck = replica.acknowledgedTranscriptDigests
        let pendingResult = await Task.detached(priority: .utility) {
            let eligible = txDoc.transcriptRecordsForCloud(retention: retention)
            return Self.filterPendingSyncRecords(eligible, acknowledged: txAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await transcriptTransport.save(pendingResult.pending, session: zoneSession)
            if !saved.isEmpty { lastCloudSaveCompletedAt = now() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                let id = record.syncRecordID
                replica.acknowledgedTranscriptDigests[id] = savedDigests[id]
                if case .chunk(let chunk) = record {
                    replica.workspaceDoc.markTranscriptUploaded(
                        recordID: id,
                        sessionStartedAt: chunk.sessionStartedAt
                    )
                }
            }
        }

        let expiredIDs = replica.workspaceDoc.expiredCloudTranscriptRecordIDs(retention: retention)
        if !expiredIDs.isEmpty {
            try await transcriptTransport.delete(syncRecordIDs: expiredIDs, session: zoneSession)
            for recordID in expiredIDs {
                replica.workspaceDoc.markTranscriptDeleted(recordID: recordID)
                replica.acknowledgedTranscriptDigests.removeValue(forKey: recordID)
            }
        }
    }

    private func syncCalendarPass() async throws {
        updateScheduleFromLocalCalendar()

        let zoneSession = try await connectZone(name: "schedule", transport: scheduleTransport) {
            self.replica.scheduleToken = nil
            self.replica.acknowledgedScheduleDigests.removeAll()
        }
        let changes = try await scheduleTransport.fetch(session: zoneSession, after: replica.scheduleToken)
        replica.scheduleToken = changes.token
        let tombstonesBefore = Set(
            replica.scheduleDoc.activeRemoteTombstones().map {
                "\($0.occurrenceKey)|\($0.isDeleted.version.counter)|\($0.isDeleted.version.device)"
            }
        )
        _ = replica.scheduleDoc.merge(changes.records)

        let expiredIDs = replica.scheduleDoc.pruneExpired()
        if !expiredIDs.isEmpty {
            try? await scheduleTransport.delete(syncRecordIDs: expiredIDs, session: zoneSession)
            for id in expiredIDs { replica.acknowledgedScheduleDigests.removeValue(forKey: id) }
        }

        let scheduleRecords = replica.scheduleDoc.records
        let scheduleAck = replica.acknowledgedScheduleDigests
        let pendingResult = await Task.detached(priority: .utility) {
            Self.filterPendingSyncRecords(scheduleRecords, acknowledged: scheduleAck)
        }.value
        if !pendingResult.pending.isEmpty {
            let saved = try await scheduleTransport.save(pendingResult.pending, session: zoneSession)
            if !saved.isEmpty { lastCloudSaveCompletedAt = now() }
            let savedDigests = await Self.computeSavedRecordDigests(saved)
            for record in saved {
                let id = record.syncRecordID
                replica.acknowledgedScheduleDigests[id] = savedDigests[id]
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

        let previousMeetings = calendar?.meetings
        applyProjectedScheduleToCalendar()
        if calendar?.meetings != previousMeetings { scheduleSync() }
    }

    // MARK: - Local -> Document Export

    private func ingestLocalSnapshotIntoDocument(_ snapshot: MeetingLibraryStore.LocalLibrarySyncSnapshot) {
        let localSessionIDs = Set(snapshot.sessions.map(\.id))

        for deletedID in replica.knownLocalSessions where !localSessionIDs.contains(deletedID) {
            if var existing = replica.workspaceDoc.sessions[deletedID], !existing.isDeleted.value {
                let v = replica.workspaceDoc.nextVersion()
                existing.isDeleted = SyncValue(true, version: v)
                existing.updatedAt = Date()
                replica.workspaceDoc.upsertSession(existing)
            }
        }
        replica.knownLocalSessions.formUnion(localSessionIDs)

        for session in snapshot.sessions {
            let sid = replica.workspaceDoc.resolveCanonicalSessionID(for: session.id)
            let hasTitleOverride = snapshot.titleOverrides.contains(session.id)
            let externalSeries = externalSeriesID(for: session)
            let existing = replica.workspaceDoc.sessions[sid]
            // A task may arrive before its parent session. Do not turn the local
            // foreign-key placeholder into an authoritative meeting record.
            if existing == nil, session.startProvenance == .unknown,
               replica.workspaceDoc.tasks.values.contains(where: { $0.sessionID == sid }) {
                continue
            }
            let receipt = snapshot.obsidianReceipts[session.id]
            var legs = existing?.legs ?? [:]
            if let localLeg = replica.localAttendance?[session.id] ?? replica.localAttendance?[sid] {
                legs[deviceID] = legs[deviceID]?.merging(localLeg) ?? localLeg
            }

            let calendarLink = calendarLink(for: sid)
            let groupLink = historyGroupLink(sid)
            if var existing {
                var changed = false
                if existing.historyGroupParent != groupLink {
                    existing.historyGroupParent = groupLink
                    changed = true
                }
                if existing.calendarAssociation != calendarLink {
                    existing.calendarAssociation = calendarLink
                    changed = true
                }
                if existing.title.value != session.title {
                    existing.title = SyncValue(session.title, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if existing.hasTitleOverride.value != hasTitleOverride {
                    existing.hasTitleOverride = SyncValue(hasTitleOverride, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if existing.invitation.value != session.invitation {
                    existing.invitation = SyncValue(session.invitation, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if existing.endedAt.value != session.endedAt {
                    existing.endedAt = SyncValue(session.endedAt, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if existing.state.value != session.state.rawValue {
                    existing.state = SyncValue(session.state.rawValue, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if existing.legs != legs {
                    existing.legs = legs
                    changed = true
                }
                if receipt != nil, (existing.obsidianReceipt?.value ?? nil) != receipt {
                    existing.obsidianReceipt = SyncValue(receipt, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if let dom = session.dominantRole, existing.dominantRole?.value != dom {
                    existing.dominantRole = SyncValue(dom, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if !session.roleSegments.isEmpty, existing.roleSegments?.value != session.roleSegments {
                    existing.roleSegments = SyncValue(session.roleSegments, version: replica.workspaceDoc.nextVersion())
                    changed = true
                }
                if changed {
                    existing.updatedAt = max(existing.updatedAt, session.updatedAt)
                    replica.workspaceDoc.upsertSession(existing)
                }
            } else {
                let v = replica.workspaceDoc.nextVersion()
                let occKey = MeetingWorkspaceSyncDocument.occurrenceKey(
                    calendarSeriesExternalID: externalSeries,
                    roomIdentity: session.roomIdentity,
                    startedAt: session.startedAt
                )
                let created = SyncedMeetingSession(
                    id: sid,
                    occurrenceKey: occKey,
                    calendarAssociation: calendarLink,
                    historyGroupParent: groupLink,
                    title: SyncValue(session.title, version: v),
                    hasTitleOverride: SyncValue(hasTitleOverride, version: v),
                    invitation: SyncValue(session.invitation, version: v),
                    roomIdentity: session.roomIdentity,
                    calendarSeriesID: session.calendarSeriesID,
                    externalSeriesID: externalSeries,
                    startedAt: session.startedAt,
                    endedAt: SyncValue(session.endedAt, version: v),
                    timeZoneID: session.timeZoneID,
                    state: SyncValue(session.state.rawValue, version: v),
                    startProvenance: session.startProvenance?.rawValue,
                    legs: legs,
                    obsidianReceipt: receipt.map { SyncValue($0, version: v) },
                    dominantRole: session.dominantRole.map { SyncValue($0, version: v) },
                    roleSegments: session.roleSegments.isEmpty ? nil : SyncValue(session.roleSegments, version: v),
                    isDeleted: SyncValue(false, version: v),
                    createdAt: session.createdAt,
                    updatedAt: session.updatedAt
                )
                replica.workspaceDoc.upsertSession(created)
            }
        }

        for (sid, note) in snapshot.notes {
            let canonicalID = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
            if replica.lastExportedNoteMarkdown[canonicalID] != note.markdown &&
                replica.workspaceDoc.notes[canonicalID]?.markdown != note.markdown {
                replica.workspaceDoc.saveNote(sessionID: canonicalID, noteID: note.id, markdown: note.markdown, now: note.updatedAt)
            }
            replica.lastExportedNoteMarkdown[canonicalID] = note.markdown
        }

        exportOutcomesAndTasks(snapshot: snapshot)

        let profileID = snapshot.taskProfile.id.isEmpty ? "default" : snapshot.taskProfile.id
        if replica.lastExportedProfile != snapshot.taskProfile {
            let existing = replica.workspaceDoc.taskProfiles[profileID]
            let lowPriorityAutoSeed = existing == nil && attentionStore?.taskProfileLastUpdatedByAutoSeedOnly == true
            let assigneeVal: SyncValue<String?>
            let aliasesVal: SyncValue<[String]>
            if lowPriorityAutoSeed {
                let lowVersion = SyncVersion(counter: 0, device: deviceID)
                assigneeVal = SyncValue(snapshot.taskProfile.assigneeID, version: lowVersion)
                aliasesVal = SyncValue(snapshot.taskProfile.aliases, version: lowVersion)
            } else {
                assigneeVal = syncValue(snapshot.taskProfile.assigneeID, reusing: existing?.assigneeID)
                aliasesVal = syncValue(snapshot.taskProfile.aliases, reusing: existing?.aliases)
            }
            let syncedProfile = SyncedTaskProfile(
                profileID: profileID,
                assigneeID: assigneeVal,
                aliases: aliasesVal
            )
            replica.workspaceDoc.upsertTaskProfile(syncedProfile)
            replica.lastExportedProfile = snapshot.taskProfile
        }

        if !snapshot.taskLinks.isEmpty {
            _ = replica.workspaceDoc.mergeLibraryRecords(snapshot.taskLinks.map { .taskLink($0) })
        }

        for block in snapshot.expertBlocks {
            let canonicalID = replica.workspaceDoc.resolveCanonicalSessionID(for: block.sessionID)
            var normalized = block
            normalized.sessionID = canonicalID
            replica.workspaceDoc.upsertExpertBlock(normalized)
        }
        for obs in snapshot.roleObservations {
            let canonicalID = replica.workspaceDoc.resolveCanonicalSessionID(for: obs.sessionID)
            var normalized = obs
            normalized.sessionID = canonicalID
            replica.workspaceDoc.upsertRoleObservations(normalized)
        }
    }

    private func exportOutcomesAndTasks(snapshot: MeetingLibraryStore.LocalLibrarySyncSnapshot) {
        let profileID = snapshot.taskProfile.id.isEmpty ? "default" : snapshot.taskProfile.id

        for (sid, entry) in snapshot.outcomesBySession {
            let canonicalID = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
            let snap = ExportedOutcomeSnapshot(
                stateRaw: entry.state.rawValue,
                summary: entry.outcome.summary,
                decisions: entry.outcome.decisions,
                openQuestions: entry.outcome.openQuestions
            )
            let prev = replica.lastExportedOutcomes[canonicalID]
            let existing = replica.workspaceDoc.outcomes[canonicalID]
            let wasHumanEdit = (prev?.stateRaw == MeetingOutcomePersistenceState.ready.rawValue && entry.state == .ready)

            let tasksOnly = existing == nil && entry.state == .notStarted
            if !tasksOnly && (existing == nil || prev != snap ||
                existing?.summary.value != entry.outcome.summary ||
                existing?.decisions.value != entry.outcome.decisions ||
                existing?.openQuestions.value != entry.outcome.openQuestions ||
                existing?.state.value != entry.state.rawValue) {
                let fallbackV = replica.workspaceDoc.nextVersion()
                let reviewSnaps = entry.outcome.taskReviewCandidates.map {
                    SyncedTaskSnapshot(
                        id: $0.id,
                        text: $0.text,
                        owner: $0.owner,
                        assigneeID: $0.assigneeID,
                        dueDay: $0.dueDay,
                        dueAt: $0.dueAt,
                        reminderAt: $0.reminderAt,
                        done: $0.done,
                        completedAt: $0.completedAt,
                        extended: $0.extended
                    )
                }
                let stateVal = syncValue(entry.state.rawValue, reusing: existing?.state)
                let summaryVal = syncValue(entry.outcome.summary, reusing: existing?.summary)
                let decisionsVal = syncValue(entry.outcome.decisions, reusing: existing?.decisions)
                let questionsVal = syncValue(entry.outcome.openQuestions, reusing: existing?.openQuestions)

                let synced = SyncedMeetingOutcome(
                    outcomeID: existing?.outcomeID ?? entry.outcome.id,
                    sessionID: canonicalID,
                    state: stateVal,
                    summary: summaryVal,
                    decisions: decisionsVal,
                    openQuestions: questionsVal,
                    summaryEdited: (existing?.summaryEdited ?? false) || (wasHumanEdit && prev?.summary != entry.outcome.summary),
                    decisionsEdited: (existing?.decisionsEdited ?? false) || (wasHumanEdit && prev?.decisions != entry.outcome.decisions),
                    questionsEdited: (existing?.questionsEdited ?? false) || (wasHumanEdit && prev?.openQuestions != entry.outcome.openQuestions),
                    coverageSeconds: max(existing?.coverageSeconds ?? 0, journalDurationSeconds(sessionID: canonicalID)),
                    writerTier: 2,
                    versions: entry.versions,
                    reviewCandidates: syncValue(reviewSnaps, reusing: existing?.reviewCandidates),
                    updatedAt: entry.updatedAt,
                    isDeleted: existing?.isDeleted ?? SyncValue(false, version: fallbackV)
                )
                replica.workspaceDoc.upsertOutcome(synced)
                replica.lastExportedOutcomes[canonicalID] = snap

                if entry.state == .pending || entry.state == .ready,
                   var syncedSession = replica.workspaceDoc.sessions[canonicalID] {
                    let claim = OutcomeGenerationClaim(
                        ownerDeviceID: deviceID,
                        deviceKind: .mac,
                        claimedAt: Date(),
                        leaseExpiresAt: Date().addingTimeInterval(60),
                        state: entry.state == .ready ? "ready" : "pending"
                    )
                    if syncedSession.outcomeClaim?.value?.state != claim.state ||
                        syncedSession.outcomeClaim?.value?.ownerDeviceID != deviceID {
                        syncedSession.outcomeClaim = SyncValue(claim, version: replica.workspaceDoc.nextVersion())
                        replica.workspaceDoc.upsertSession(syncedSession)
                    }
                }
            }

            let currentTaskIDs = Set(entry.outcome.tasks.map(\.id))
            let prevTaskIDs = replica.lastExportedTaskIDs[canonicalID] ?? []
            for removedID in prevTaskIDs where !currentTaskIDs.contains(removedID) {
                if var deleted = replica.workspaceDoc.tasks[removedID], !deleted.isDeleted.value {
                    deleted.isDeleted = SyncValue(true, version: replica.workspaceDoc.nextVersion())
                    deleted.updatedAt = Date()
                    replica.workspaceDoc.upsertTask(deleted)
                }
            }
            replica.lastExportedTaskIDs[canonicalID] = currentTaskIDs

            for (ordinal, task) in entry.outcome.tasks.enumerated() {
                let archiveEntries = snapshot.taskArchive[task.id] ?? []
                let archivedDate = archiveEntries.first(where: { $0.profileID == profileID })?.archivedAt
                upsertSyncedTask(
                    task,
                    ordinal: ordinal,
                    sessionID: canonicalID,
                    outcomeID: entry.outcome.id,
                    profileID: profileID,
                    archivedAt: archivedDate
                )
            }
        }
    }

    private func upsertSyncedTask(
        _ task: MeetingOutcomeTask,
        ordinal: Int,
        sessionID: UUID,
        outcomeID: UUID,
        profileID: String,
        archivedAt: Date?
    ) {
        let existing = replica.workspaceDoc.tasks[task.id]
        func pick<V: Equatable>(_ cur: V, _ old: SyncValue<V>?) -> SyncValue<V> {
            if let old, old.value == cur { return old }
            return SyncValue(cur, version: replica.workspaceDoc.nextVersion())
        }

        var archiveMap = existing?.archivedByProfile ?? [:]
        if archiveMap[profileID]?.value != archivedAt {
            archiveMap[profileID] = SyncValue(archivedAt, version: replica.workspaceDoc.nextVersion())
        }

        let updated = SyncedMeetingTask(
            id: task.id,
            sessionID: sessionID,
            outcomeID: outcomeID,
            ordinal: pick(ordinal, existing?.ordinal),
            text: pick(task.text, existing?.text),
            owner: pick(task.owner, existing?.owner),
            assigneeID: pick(task.assigneeID, existing?.assigneeID),
            dueDay: pick(task.dueDay, existing?.dueDay),
            dueAt: pick(task.dueAt, existing?.dueAt),
            reminderAt: pick(task.reminderAt, existing?.reminderAt),
            done: pick(task.done, existing?.done),
            completedAt: pick(task.completedAt, existing?.completedAt),
            archivedByProfile: archiveMap,
            extended: pick(task.extended, existing?.extended),
            isDeleted: pick(false, existing?.isDeleted),
            updatedAt: (existing.map { $0.isDeleted.value ? Date() : $0.updatedAt }) ?? Date()
        )
        if existing != updated {
            var stamped = updated
            stamped.updatedAt = Date()
            replica.workspaceDoc.upsertTask(stamped)
        }
    }

    private func refreshObsidianReceipts(from snapshot: MeetingLibraryStore.LocalLibrarySyncSnapshot) {
        for (sid, receipt) in snapshot.obsidianReceipts {
            let canonicalID = replica.workspaceDoc.resolveCanonicalSessionID(for: sid)
            guard var session = replica.workspaceDoc.sessions[canonicalID] else { continue }
            if session.obsidianReceipt?.value != receipt {
                session.obsidianReceipt = SyncValue(receipt, version: replica.workspaceDoc.nextVersion())
                session.updatedAt = max(session.updatedAt, receipt.updatedAt)
                replica.workspaceDoc.upsertSession(session)
            }
        }
    }

    private func ingestLocalContextSettings() {
        guard let attentionStore else { return }
        var localRaw: [String: SettingsFingerprint] = [:]

        func guidanceTexts(_ scope: MeetingWorkspaceGuidance.Scope) -> [String] {
            attentionStore.workspaceGuidance.rules.filter { $0.scope == scope }.map(\.text)
        }

        localRaw["all"] = SettingsFingerprint(
            scopeKey: "all",
            title: L("All my meetings"),
            sameRoomTransition: attentionStore.sameRoomTransitionDefault.rawValue,
            guidanceTexts: guidanceTexts(.allMeetings)
        )

        var allScopes: Set<String> = Set(attentionStore.seriesTransitions.keys.map { "series:" + $0 })
        for preset in attentionStore.presets {
            for binding in preset.bindings {
                switch binding {
                case .room(let room): allScopes.insert("room:" + room)
                case .calendarSeries(let id): allScopes.insert("series:" + id)
                }
            }
        }
        for rule in attentionStore.workspaceGuidance.rules {
            switch rule.scope {
            case .allMeetings: break
            case .calendarSeries(let id): allScopes.insert("series:" + id)
            case .room(let room): allScopes.insert("room:" + room)
            }
        }

        for scopeKey in allScopes {
            if scopeKey.hasPrefix("series:") {
                let seriesID = String(scopeKey.dropFirst("series:".count))
                let preset = attentionStore.presets.first { $0.bindings.contains(.calendarSeries(seriesID)) }
                localRaw[scopeKey] = SettingsFingerprint(
                    scopeKey: scopeKey,
                    title: preset?.title ?? seriesID,
                    sameRoomTransition: attentionStore.seriesTransitions[seriesID]?.rawValue,
                    attentionMode: preset?.mode?.rawValue,
                    urgency: preset?.urgency.rawValue,
                    suggestReplies: preset?.suggestReplies,
                    about: preset?.about,
                    matters: preset?.matters,
                    never: preset?.never,
                    people: preset?.people,
                    autoJoin: preset?.autoJoin,
                    autoFacilitatorSkillID: preset?.autoFacilitatorSkillID,
                    autoFacilitatorPresetID: preset?.autoFacilitatorPresetID,
                    autoEngagementMode: preset?.autoEngagementMode?.rawValue,
                    coreOutcomePolicyOverride: preset?.coreOutcomePolicyOverride?.rawValue ?? preset?.autoExportOverrides.coreOutcomePolicy?.rawValue,
                    exportDestinationIDOverride: preset?.exportDestinationIDOverride?.uuidString,
                    routeEntireMeetingOverride: preset?.routeEntireMeetingOverride,
                    jiraBoardURL: preset?.jiraBoardURL,
                    jiraProjectKeys: preset?.jiraProjectKeys,
                    autoExportOverrides: preset?.autoExportOverrides ?? .init(),
                    guidanceTexts: guidanceTexts(.calendarSeries(seriesID))
                )
            } else if scopeKey.hasPrefix("room:") {
                let room = String(scopeKey.dropFirst("room:".count))
                let preset = attentionStore.presets.first { $0.bindings.contains(.room(room)) }
                localRaw[scopeKey] = SettingsFingerprint(
                    scopeKey: scopeKey,
                    title: preset?.title ?? room,
                    sameRoomTransition: preset?.sameRoomTransition?.rawValue,
                    attentionMode: preset?.mode?.rawValue,
                    urgency: preset?.urgency.rawValue,
                    suggestReplies: preset?.suggestReplies,
                    about: preset?.about,
                    matters: preset?.matters,
                    never: preset?.never,
                    people: preset?.people,
                    autoJoin: preset?.autoJoin,
                    autoFacilitatorSkillID: preset?.autoFacilitatorSkillID,
                    autoFacilitatorPresetID: preset?.autoFacilitatorPresetID,
                    autoEngagementMode: preset?.autoEngagementMode?.rawValue,
                    coreOutcomePolicyOverride: preset?.coreOutcomePolicyOverride?.rawValue ?? preset?.autoExportOverrides.coreOutcomePolicy?.rawValue,
                    exportDestinationIDOverride: preset?.exportDestinationIDOverride?.uuidString,
                    routeEntireMeetingOverride: preset?.routeEntireMeetingOverride,
                    jiraBoardURL: preset?.jiraBoardURL,
                    jiraProjectKeys: preset?.jiraProjectKeys,
                    autoExportOverrides: preset?.autoExportOverrides ?? .init(),
                    guidanceTexts: guidanceTexts(.room(room))
                )
            }
        }

        for (key, fp) in localRaw where replica.lastExportedSettingsRaw[key] != fp {
            let existing = replica.workspaceDoc.contextSettings[key]
            let kind: SyncedMeetingContextSettings.ScopeKind =
                key == "all" ? .allMeetings : (key.hasPrefix("series:") ? .calendarSeries : .room)

            func syncScalar<V: Equatable>(_ val: V, old: SyncValue<V>?) -> SyncValue<V> {
                if let old, old.value == val { return old }
                return SyncValue(val, version: replica.workspaceDoc.nextVersion())
            }
            func syncNullable<V: Equatable>(_ val: V?, old: SyncValue<V?>?) -> SyncValue<V?>? {
                if val == nil && old == nil { return nil }
                return syncScalar(val, old: old)
            }
            func syncOpt(_ val: String?, old: SyncValue<String>?) -> SyncValue<String>? {
                if let val { return syncScalar(val, old: old) }
                guard old != nil else { return nil }
                return syncScalar("", old: old)
            }
            func syncOptArray<E: Equatable>(_ val: [E]?, old: SyncValue<[E]>?) -> SyncValue<[E]>? {
                if let val { return syncScalar(val, old: old) }
                guard old != nil else { return nil }
                return syncScalar([], old: old)
            }

            var updatedRules = existing?.guidanceRules ?? [:]
            let desiredSet = Set(fp.guidanceTexts)
            for (id, entry) in updatedRules where !entry.value.deleted && !desiredSet.contains(entry.value.text) {
                var tomb = entry.value
                tomb.deleted = true
                updatedRules[id] = SyncValue(tomb, version: replica.workspaceDoc.nextVersion())
            }
            for text in fp.guidanceTexts {
                let alreadyActive = updatedRules.values.contains { !$0.value.deleted && $0.value.text == text }
                if !alreadyActive {
                    let ruleID = UUID()
                    updatedRules[ruleID] = SyncValue(SyncedGuidanceRule(id: ruleID, text: text), version: replica.workspaceDoc.nextVersion())
                }
            }

            let oldExport = existing?.autoExportSettings
            let syncedAutoExport: SyncedMeetingAutoExportSettings?
            if fp.autoExportOverrides.isEmpty && oldExport == nil {
                syncedAutoExport = nil
            } else {
                syncedAutoExport = SyncedMeetingAutoExportSettings(
                    autoExport: syncNullable(fp.autoExportOverrides.autoExport, old: oldExport?.autoExport),
                    includeTranscript: syncNullable(fp.autoExportOverrides.includeTranscript, old: oldExport?.includeTranscript),
                    includeSummary: syncNullable(fp.autoExportOverrides.includeSummary, old: oldExport?.includeSummary),
                    includeNotes: syncNullable(fp.autoExportOverrides.includeNotes, old: oldExport?.includeNotes),
                    includeTasks: syncNullable(fp.autoExportOverrides.includeTasks, old: oldExport?.includeTasks),
                    includeDecisions: syncNullable(fp.autoExportOverrides.includeDecisions, old: oldExport?.includeDecisions),
                    includeQuestions: syncNullable(fp.autoExportOverrides.includeQuestions, old: oldExport?.includeQuestions),
                    autoGenerateSummary: syncNullable(fp.autoExportOverrides.autoGenerateSummary, old: oldExport?.autoGenerateSummary),
                    autoSyncTasks: syncNullable(fp.autoExportOverrides.autoSyncTasks, old: oldExport?.autoSyncTasks)
                )
            }
            let cleanBoardURL = fp.jiraBoardURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedBoardURL = (cleanBoardURL?.isEmpty == false) ? cleanBoardURL : nil
            let cleanProjectKeys = fp.jiraProjectKeys.map {
                SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: $0.joined(separator: ","))
            }
            let normalizedProjectKeys = (cleanProjectKeys?.isEmpty == false) ? cleanProjectKeys : nil

            let synced = SyncedMeetingContextSettings(
                scopeKey: key,
                scopeKind: kind,
                title: syncScalar(fp.title, old: existing?.title),
                sameRoomTransition: syncScalar(fp.sameRoomTransition, old: existing?.sameRoomTransition),
                attentionMode: syncScalar(fp.attentionMode, old: existing?.attentionMode),
                urgency: syncOpt(fp.urgency, old: existing?.urgency),
                suggestReplies: syncScalar(fp.suggestReplies, old: existing?.suggestReplies),
                about: syncOpt(fp.about, old: existing?.about),
                matters: syncOpt(fp.matters, old: existing?.matters),
                never: syncOpt(fp.never, old: existing?.never),
                people: syncOptArray(fp.people, old: existing?.people),
                defaultReminderOverride: existing?.defaultReminderOverride,
                autoJoin: syncNullable(fp.autoJoin, old: existing?.autoJoin),
                autoFacilitatorSkillID: syncNullable(fp.autoFacilitatorSkillID, old: existing?.autoFacilitatorSkillID),
                autoFacilitatorPresetID: syncNullable(fp.autoFacilitatorPresetID, old: existing?.autoFacilitatorPresetID),
                autoEngagementMode: syncNullable(fp.autoEngagementMode, old: existing?.autoEngagementMode),
                coreOutcomePolicy: syncNullable(fp.coreOutcomePolicyOverride, old: existing?.coreOutcomePolicy),
                exportDestinationID: syncNullable(fp.exportDestinationIDOverride, old: existing?.exportDestinationID),
                routeEntireMeeting: syncNullable(fp.routeEntireMeetingOverride, old: existing?.routeEntireMeeting),
                jiraBoardURL: syncNullable(normalizedBoardURL, old: existing?.jiraBoardURL),
                jiraProjectKeys: syncNullable(normalizedProjectKeys, old: existing?.jiraProjectKeys),
                autoExportSettings: syncedAutoExport,
                guidanceRules: updatedRules
            )
            replica.workspaceDoc.upsertContextSettings(synced)
            replica.lastExportedSettingsRaw[key] = fp
        }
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

    private struct TranscriptExportInput: Sendable {
        let sid: UUID
        let canonicalID: UUID
        let startedAt: Date
        let endedAt: Date?
        let updatedAt: Date
        let isEnded: Bool
        let events: [MeetingWorkspaceEvent]
        let remoteIDs: Set<String>
        let micIntervals: [DateInterval]
    }

    private func exportLocalTranscriptsAndArchive(snapshot: MeetingLibraryStore.LocalLibrarySyncSnapshot) async {
        var inputs: [TranscriptExportInput] = []
        inputs.reserveCapacity(snapshot.sessions.count)
        for session in snapshot.sessions {
            let sid = session.id
            guard let journal = journalProvider(sid),
                  let rawEvents = journal.session(id: sid)?.events,
                  !rawEvents.isEmpty else { continue }
            inputs.append(TranscriptExportInput(
                sid: sid,
                canonicalID: replica.workspaceDoc.resolveCanonicalSessionID(for: sid),
                startedAt: session.startedAt,
                endedAt: session.endedAt,
                updatedAt: session.updatedAt,
                isEnded: session.state == .ended,
                events: rawEvents,
                remoteIDs: remoteEventIDsBySession[sid] ?? [],
                micIntervals: micIntervalsBySession[sid] ?? []
            ))
        }
        guard !inputs.isEmpty else { return }
        let existingChunks = replica.workspaceDoc.transcriptChunks
        let localDeviceID = deviceID
        let exported = await Task.detached(priority: .utility) { () -> (changedChunks: [SyncedTranscriptChunk], endedCanonicalIDs: [UUID]) in
            var changedChunks: [SyncedTranscriptChunk] = []
            var endedCanonicalIDs: [UUID] = []
            let chunkSize = 200
            for item in inputs {
                let rawLocal = MeetingWorkspaceJournal.syncedTranscriptEvents(from: item.events, deviceID: localDeviceID)
                    .filter { !item.remoteIDs.contains($0.id) }
                guard !rawLocal.isEmpty else { continue }
                let chunks = stride(from: 0, to: rawLocal.count, by: chunkSize).enumerated().map { idx, start -> SyncedTranscriptChunk in
                    let slice = Array(rawLocal[start..<min(start + chunkSize, rawLocal.count)])
                    return SyncedTranscriptChunk(
                        sessionID: item.canonicalID,
                        deviceID: localDeviceID,
                        chunkIndex: idx,
                        sessionStartedAt: item.startedAt,
                        sessionEndedAt: item.endedAt,
                        micActiveIntervals: item.micIntervals,
                        events: slice,
                        updatedAt: item.updatedAt
                    )
                }
                for chunk in chunks {
                    let existing = existingChunks[chunk.id]
                    if existing?.events != chunk.events || existing?.sessionEndedAt != chunk.sessionEndedAt ||
                        existing?.micActiveIntervals != chunk.micActiveIntervals {
                        changedChunks.append(chunk)
                    }
                }
                if item.isEnded {
                    endedCanonicalIDs.append(item.canonicalID)
                }
            }
            return (changedChunks, endedCanonicalIDs)
        }.value

        for chunk in exported.changedChunks {
            let existing = replica.workspaceDoc.transcriptChunks[chunk.id]
            if existing?.events != chunk.events || existing?.sessionEndedAt != chunk.sessionEndedAt ||
                existing?.micActiveIntervals != chunk.micActiveIntervals {
                replica.workspaceDoc.upsertTranscriptChunk(chunk)
            }
        }
        if !exported.endedCanonicalIDs.isEmpty {
            archiveUpdatedSessions(exported.endedCanonicalIDs)
        }
    }

    // MARK: - Remote -> Local Application

    private func applyRemoteLibraryReport(
        _ report: MeetingWorkspaceSyncDocument.LibraryMergeOutcome,
        preMergeLocalNoteMarkdown: [UUID: String] = [:]
    ) async throws {
        let store = meetingLibrary.store
        for sessionID in report.changedSessions {
            let canonical = replica.workspaceDoc.resolveCanonicalSessionID(for: sessionID)
            if canonical != sessionID {
                try await store.preserveRedirectedHistory(from: sessionID, to: canonical)
                try? await MeetingSnapshotStore.shared.migrate(from: sessionID, to: canonical)
            }
        }
        // Preserve source versions above, then release their unique task IDs before
        // the canonical outcome claims them. pendingHistoryApply makes retries durable.
        let orderedSessions = report.changedSessions.sorted {
            let leftRedirect = replica.workspaceDoc.resolveCanonicalSessionID(for: $0) != $0
            let rightRedirect = replica.workspaceDoc.resolveCanonicalSessionID(for: $1) != $1
            return leftRedirect == rightRedirect ? $0.uuidString < $1.uuidString : leftRedirect
        }
        for sessionID in orderedSessions {
            let remoteSession = replica.workspaceDoc.sessions[sessionID]
            let remoteNote = replica.workspaceDoc.notes[sessionID]
            let sessionOutcome = replica.workspaceDoc.outcomes[sessionID]
            let sessionTasks = replica.workspaceDoc.tasks.values.filter {
                replica.workspaceDoc.resolveCanonicalSessionID(for: $0.sessionID) == sessionID
            }
            let sessionLinks = replica.workspaceDoc.taskLinks.values.filter {
                replica.workspaceDoc.resolveCanonicalSessionID(for: $0.sessionID) == sessionID
            }
            let sessionExpertBlocks = replica.workspaceDoc.expertBlocks(for: sessionID, includeDeleted: true)
            let sessionRoleObs = replica.workspaceDoc.roleObservations[sessionID]

            let bundleResult = try await store.applyRemoteSessionBundle(
                sessionID: sessionID,
                session: remoteSession,
                note: remoteNote,
                outcome: sessionOutcome,
                tasks: Array(sessionTasks),
                links: Array(sessionLinks),
                expertBlocks: sessionExpertBlocks,
                roleObservations: sessionRoleObs,
                localDeviceID: deviceID,
                alreadyMergedFromLocalMarkdown: preMergeLocalNoteMarkdown[sessionID],
                syncBaseMarkdown: replica.workspaceDoc.noteBases[sessionID]?.markdown
            )

            if bundleResult.sessionBecameActiveLocal {
                replica.knownLocalSessions.insert(sessionID)
            } else if remoteSession != nil {
                replica.knownLocalSessions.remove(sessionID)
            }

            if let finalMarkdown = bundleResult.finalMarkdown {
                if let remoteNote, finalMarkdown != remoteNote.markdown && !remoteNote.isDeleted.value {
                    replica.workspaceDoc.saveNote(sessionID: sessionID, noteID: remoteNote.noteID, markdown: finalMarkdown)
                }
                replica.lastExportedNoteMarkdown[sessionID] = finalMarkdown
                await notes.reloadIfClean(sessionID: sessionID)
            }

            if let sessionOutcome {
                replica.lastExportedOutcomes[sessionID] = ExportedOutcomeSnapshot(
                    stateRaw: sessionOutcome.state.value,
                    summary: sessionOutcome.summary.value,
                    decisions: sessionOutcome.decisions.value,
                    openQuestions: sessionOutcome.openQuestions.value
                )
                replica.lastExportedTaskIDs[sessionID] = Set(sessionTasks.filter { !$0.isDeleted.value }.map(\.id))
            }
        }

        if let canonical = replica.workspaceDoc.canonicalTaskProfile {
            _ = try await store.applyRemoteTaskProfile(canonical)
            attentionStore?.markTaskProfileManuallyEdited()
        }

        let refreshedProfile = try await store.taskProfile()
        assistant.taskProfile = refreshedProfile
        replica.lastExportedProfile = refreshedProfile
        assistant.taskArchiveDates = try await store.taskArchiveDates(profileID: refreshedProfile.id)
        assistant.restorePersistedOutcomes(try await store.outcomes())

        if !report.changedSettingsKeys.isEmpty {
            applyRemoteContextSettings(report.changedSettingsKeys)
            await pushAutoExportOverridesToLibrary()
            if report.changedSettingsKeys.contains(where: { AssistantCloudSync.isAssistantScopeKey($0) }) {
                await applySyncedAssistantSettingsIfAvailable()
            }
        } else if !report.changedSessions.isEmpty {
            await pushAutoExportOverridesToLibrary()
        }

        await meetingLibrary.refresh()
    }

    func exportAssistantStateNow(schedule: Bool = true) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if await self.ingestLocalAssistantStateIntoDocument() {
                self.persistReplica()
                if schedule {
                    self.scheduleSync(delayMilliseconds: 300)
                }
            }
        }
    }

    @discardableResult
    func ingestLocalAssistantStateIntoDocument() async -> Bool {
        await loadReplicaFromDiskIfNeeded()
        guard let assistantSyncInputProvider else { return false }
        let input = await assistantSyncInputProvider()
        var workspaceDoc = replica.workspaceDoc
        var baseline = replica.lastExportedAssistantBaseline
        let changed = AssistantCloudSync.exportLocalState(
            input,
            into: &workspaceDoc,
            baseline: &baseline
        )
        replica.workspaceDoc = workspaceDoc
        replica.lastExportedAssistantBaseline = baseline
        if !changed.isEmpty {
            persistReplica()
        }
        return !changed.isEmpty
    }

    func applySyncedAssistantSettingsIfAvailable() async {
        await loadReplicaFromDiskIfNeeded()
        guard let onAssistantSettingsSynced else { return }
        let assistantSettings = replica.workspaceDoc.contextSettings.filter {
            AssistantCloudSync.isAssistantScopeKey($0.key)
        }
        guard !assistantSettings.isEmpty else { return }
        if let updated = await onAssistantSettingsSynced(assistantSettings, replica.lastExportedAssistantBaseline),
           updated != replica.lastExportedAssistantBaseline {
            replica.lastExportedAssistantBaseline = updated
            persistReplica()
        }
    }

    func currentSyncedTaskSyncPreferences() -> TaskSyncPreferences? {
        guard let json = replica.workspaceDoc.contextSettings[TaskSyncPreferences.syncScopeKey]?.about?.value else {
            return nil
        }
        return TaskSyncPreferences.decodeSyncJSON(json)
    }

    func saveTaskSyncPreferences(_ preferences: TaskSyncPreferences) {
        let json = preferences.encodeSyncJSON()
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
        persistReplica()
        scheduleSync()
    }

    func currentJiraHandoverPackets() -> [MacJiraHandoverPacket] {
        replica.workspaceDoc.contextSettings
            .compactMap { key, settings -> MacJiraHandoverPacket? in
                guard key.hasPrefix(MacJiraHandoverPacket.scopeKeyPrefix),
                      let raw = settings.about?.value else { return nil }
                return MacJiraHandoverPacket.decodeSyncJSON(raw)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func saveJiraHandoverPacket(_ packet: MacJiraHandoverPacket) {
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

        // Prune completed/failed handovers older than 7 days to keep sync doc compact.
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
        scheduleSync()
    }

    private func applyRemoteContextSettings(_ changedKeys: Set<String>) {
        var sawHandoverChange = false
        for key in changedKeys {
            guard let settings = replica.workspaceDoc.contextSettings[key] else { continue }
            if key == TaskSyncPreferences.syncScopeKey {
                if let json = settings.about?.value,
                   let remotePrefs = TaskSyncPreferences.decodeSyncJSON(json) {
                    onTaskSyncPreferencesChanged?(remotePrefs)
                }
                continue
            }
            if key.hasPrefix(MacJiraHandoverPacket.scopeKeyPrefix) {
                sawHandoverChange = true
                continue
            }
            if AssistantCloudSync.isAssistantScopeKey(key) {
                continue
            }
            guard let attentionStore else { continue }
            switch settings.scopeKind {
            case .allMeetings:
                if let rawMode = settings.sameRoomTransition?.value,
                   let mode = SameRoomMeetingTransitionMode(rawValue: rawMode),
                   attentionStore.sameRoomTransitionDefault != mode {
                    attentionStore.sameRoomTransitionDefault = mode
                }
                applyGuidanceRules(settings.guidanceRules, scope: .allMeetings, store: attentionStore.workspaceGuidance)

            case .calendarSeries:
                let seriesID = String(key.dropFirst("series:".count))
                if let rawTransition = settings.sameRoomTransition?.value,
                   let transition = SameRoomMeetingTransitionMode(rawValue: rawTransition) {
                    if attentionStore.seriesTransitions[seriesID] != transition {
                        attentionStore.applyRemoteSeriesTransition(transition, seriesID: seriesID)
                    }
                } else if settings.sameRoomTransition != nil && attentionStore.seriesTransitions[seriesID] != nil {
                    attentionStore.applyRemoteSeriesTransition(nil, seriesID: seriesID)
                }
                applyPresetFields(settings, binding: .calendarSeries(seriesID), store: attentionStore)
                applyGuidanceRules(settings.guidanceRules, scope: .calendarSeries(seriesID), store: attentionStore.workspaceGuidance)

            case .room:
                let room = String(key.dropFirst("room:".count))
                applyPresetFields(settings, binding: .room(room), store: attentionStore)
                applyGuidanceRules(settings.guidanceRules, scope: .room(room), store: attentionStore.workspaceGuidance)
            }
        }
        if sawHandoverChange {
            onJiraHandoverPacketsChanged?()
        }
        calendar?.refreshAutoJoinSchedule()
    }

    private func applyPresetFields(
        _ settings: SyncedMeetingContextSettings,
        binding: MeetingPreset.Binding,
        store: AttentionStore
    ) {
        let existing = store.presets.first { $0.bindings.contains(binding) }
        let hasPresetData = existing != nil ||
            !(settings.about?.value ?? "").isEmpty ||
            !(settings.matters?.value ?? "").isEmpty ||
            !(settings.never?.value ?? "").isEmpty ||
            !(settings.people?.value ?? []).isEmpty ||
            settings.attentionMode?.value != nil ||
            settings.suggestReplies?.value != nil ||
            settings.autoJoin?.value != nil ||
            (settings.autoFacilitatorSkillID?.value.map { !$0.isEmpty } ?? false) ||
            (settings.autoFacilitatorPresetID?.value.map { !$0.isEmpty } ?? false) ||
            (settings.autoEngagementMode?.value.map { !$0.isEmpty } ?? false) ||
            (settings.coreOutcomePolicy?.value.map { !$0.isEmpty } ?? false) ||
            (settings.exportDestinationID?.value.map { !$0.isEmpty } ?? false) ||
            settings.routeEntireMeeting?.value != nil ||
            (settings.jiraBoardURL?.value.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false) ||
            (settings.jiraProjectKeys?.value.map { !$0.isEmpty } ?? false) ||
            (settings.autoExportSettings?.hasAnyExplicitOverride ?? false)
        guard hasPresetData else { return }

        var preset = existing ?? MeetingPreset(title: settings.title.value, bindings: [binding])
        if !settings.title.value.isEmpty { preset.title = settings.title.value }
        if let about = settings.about?.value { preset.about = about }
        if let matters = settings.matters?.value { preset.matters = matters }
        if let never = settings.never?.value { preset.never = never }
        if let people = settings.people?.value { preset.people = people }
        if let modeBox = settings.attentionMode {
            preset.mode = modeBox.value.flatMap(AttentionMode.init(rawValue:))
        }
        if let urgencyRaw = settings.urgency?.value, let urgency = AttentionUrgency(rawValue: urgencyRaw) {
            preset.urgency = urgency
        }
        if let repliesBox = settings.suggestReplies {
            preset.suggestReplies = repliesBox.value
        }
        if let autoJoinBox = settings.autoJoin {
            preset.autoJoin = autoJoinBox.value
        }
        if let skillBox = settings.autoFacilitatorSkillID {
            let trimmed = skillBox.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            preset.autoFacilitatorSkillID = trimmed.isEmpty ? nil : trimmed
        }
        if let presetBox = settings.autoFacilitatorPresetID {
            let trimmed = presetBox.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            preset.autoFacilitatorPresetID = trimmed.isEmpty ? nil : trimmed
        }
        if let modeBox = settings.autoEngagementMode {
            preset.autoEngagementMode = modeBox.value.flatMap(AssistantEngagementMode.init(rawValue:))
        }
        if let policyBox = settings.coreOutcomePolicy {
            preset.coreOutcomePolicyOverride = policyBox.value.flatMap(CoreOutcomePolicy.init(rawValue:))
            preset.autoExportOverrides.coreOutcomePolicy = preset.coreOutcomePolicyOverride
        }
        if let destBox = settings.exportDestinationID {
            preset.exportDestinationIDOverride = destBox.value.flatMap(UUID.init(uuidString:))
        }
        if let routeBox = settings.routeEntireMeeting {
            preset.routeEntireMeetingOverride = routeBox.value
        }
        if let boardBox = settings.jiraBoardURL {
            let trimmed = boardBox.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            preset.jiraBoardURL = trimmed.isEmpty ? nil : trimmed
        }
        if let projBox = settings.jiraProjectKeys {
            let normalized = projBox.value.map {
                SyncedMeetingContextSettings.normalizedJiraProjectKeys(from: $0.joined(separator: ","))
            }
            preset.jiraProjectKeys = (normalized?.isEmpty == false) ? normalized : nil
        }
        if let exportSettings = settings.autoExportSettings {
            var next = preset.autoExportOverrides
            if let v = exportSettings.autoExport { next.autoExport = v.value }
            if let v = exportSettings.includeTranscript { next.includeTranscript = v.value }
            if let v = exportSettings.includeSummary { next.includeSummary = v.value }
            if let v = exportSettings.includeNotes { next.includeNotes = v.value }
            if let v = exportSettings.includeTasks { next.includeTasks = v.value }
            if let v = exportSettings.includeDecisions { next.includeDecisions = v.value }
            if let v = exportSettings.includeQuestions { next.includeQuestions = v.value }
            if let v = exportSettings.autoGenerateSummary { next.autoGenerateSummary = v.value }
            if let v = exportSettings.autoSyncTasks { next.autoSyncTasks = v.value }
            preset.autoExportOverrides = next
        }
        if case .room = binding, let trBox = settings.sameRoomTransition {
            preset.sameRoomTransition = trBox.value.flatMap(SameRoomMeetingTransitionMode.init(rawValue:))
        }
        if existing != preset {
            store.save(preset)
        }
    }

    private func pushAutoExportOverridesToLibrary(in doc: MeetingWorkspaceSyncDocument? = nil) async {
        let sourceDoc = doc ?? replica.workspaceDoc
        var mergedMap = attentionStore?.autoExportOverridesByScopeMap() ?? [:]
        for (key, settings) in sourceDoc.contextSettings
        where settings.scopeKind == .room || settings.scopeKind == .calendarSeries {
            guard let export = settings.autoExportSettings else { continue }
            if export.hasAnyExplicitOverride {
                mergedMap[key] = export.overrides
            } else {
                mergedMap.removeValue(forKey: key)
            }
        }
        var externalSeriesBySession: [UUID: String] = [:]
        for session in sourceDoc.sessions.values {
            if let ext = session.externalSeriesID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ext.isEmpty {
                let canonical = sourceDoc.resolveCanonicalSessionID(for: session.id)
                externalSeriesBySession[canonical] = ext
                externalSeriesBySession[session.id] = ext
            }
        }
        try? await meetingLibrary.store.setAutoExportOverrides(
            mergedMap,
            externalSeriesBySessionID: externalSeriesBySession.isEmpty ? nil : externalSeriesBySession
        )
    }

    private func applyGuidanceRules(
        _ syncedRules: [UUID: SyncValue<SyncedGuidanceRule>],
        scope: MeetingWorkspaceGuidance.Scope,
        store guidance: MeetingWorkspaceGuidance
    ) {
        let desired = syncedRules.values
            .filter { !$0.value.deleted }
            .map(\.value.text)
        let currentForScope = guidance.rules.filter { $0.scope == scope }
        for existingRule in currentForScope where !desired.contains(existingRule.text) {
            try? guidance.remove(existingRule)
        }
        let remainingTexts = Set(guidance.rules.filter { $0.scope == scope }.map(\.text))
        for text in desired where !remainingTexts.contains(text) {
            _ = try? guidance.append(text, to: scope)
        }
    }

    private func applyTranscriptsToJournal(for sessionIDs: Set<UUID>) {
        applyingRemoteTranscript = true
        defer { applyingRemoteTranscript = false }
        for canonicalID in sessionIDs {
            guard let syncedSession = replica.workspaceDoc.sessions[canonicalID],
                  let journal = journalProvider(canonicalID) else { continue }
            let merged = replica.workspaceDoc.mergedTranscript(for: canonicalID)
            let remoteOnly = merged.filter { $0.deviceID != deviceID }
            if !remoteOnly.isEmpty {
                var knownRemote = remoteEventIDsBySession[canonicalID] ?? []
                for event in remoteOnly { knownRemote.insert(event.id) }
                remoteEventIDsBySession[canonicalID] = knownRemote
                journal.mergeRemoteEvents(
                    sessionID: canonicalID,
                    title: syncedSession.title.value,
                    startedAt: syncedSession.startedAt,
                    endedAt: syncedSession.endedAt.value,
                    calendarSeriesID: syncedSession.calendarSeriesID,
                    roomIdentity: syncedSession.roomIdentity,
                    events: remoteOnly
                )
            }
        }
    }

    private func archiveUpdatedSessions(_ sessionIDs: [UUID]) {
        let uniqueIDs = Array(Set(sessionIDs))
        guard !uniqueIDs.isEmpty else { return }
        let store = archiveStore
        let previous = archiveTask
        archiveTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let doc = self?.replica.workspaceDoc,
                  let baselineFingerprints = self?.archivedFingerprints else { return }
            let completed = await Task.detached(priority: .utility) { () -> [(canonicalID: UUID, fingerprint: Int)] in
                var updated: [(canonicalID: UUID, fingerprint: Int)] = []
                for canonicalID in uniqueIDs {
                    guard let session = doc.sessions[canonicalID], !session.isDeleted.value else { continue }
                    let merged = doc.mergedTranscript(for: canonicalID)
                    guard !merged.isEmpty else { continue }
                    var hasher = Hasher()
                    hasher.combine(merged.count)
                    hasher.combine(merged.last?.id)
                    hasher.combine(merged.last?.text)
                    let fingerprint = hasher.finalize()
                    guard baselineFingerprints[canonicalID] != fingerprint else { continue }
                    if (try? await store.archive(session: session, events: merged)) != nil {
                        updated.append((canonicalID, fingerprint))
                    }
                }
                return updated
            }.value
            guard let self else { return }
            for entry in completed {
                self.archivedFingerprints[entry.canonicalID] = entry.fingerprint
            }
        }
    }

    // MARK: - Calendar Helpers

    private func applyProjectedScheduleToCalendar() {
        calendar?.applyRemoteSchedule(
            replica.scheduleDoc.projectedOccurrences(),
            deletedOccurrences: replica.scheduleDoc.activeRemoteTombstones(),
            localDeviceID: deviceID
        )
    }

    private func updateScheduleFromLocalCalendar() {
        guard let calendar, let snapshot = lastLocalSchedule else { return }
        let reminderStates = calendar.reminders.syncedStatesByOccurrenceKey(for: snapshot.meetings.filter { !$0.isRemoteSynced })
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

    // MARK: - Transport & Utilities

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

    private func externalSeriesID(for session: MeetingSessionRecord) -> String? {
        guard let sid = session.calendarSeriesID else { return nil }
        return calendar?.meetings.first(where: { $0.seriesID == sid || $0.id == sid })?.externalSeriesID
    }

    private func journalDurationSeconds(sessionID: UUID) -> Double {
        guard let session = journalProvider(sessionID)?.session(id: sessionID) else { return 0 }
        let end = session.endedAt ?? session.events.last?.occurredAt ?? session.startedAt
        return max(0, end.timeIntervalSince(session.startedAt))
    }

    private func closeMicIntervalIfNeeded(sessionID: UUID, at end: Date) {
        guard let start = micOpenStartBySession.removeValue(forKey: sessionID), end > start else { return }
        micIntervalsBySession[sessionID, default: []].append(DateInterval(start: start, end: end))
        scheduleSync()
    }

    private func syncValue<V: Equatable>(_ value: V, reusing existing: SyncValue<V>?) -> SyncValue<V> {
        if let existing, existing.value == value { return existing }
        return SyncValue(value, version: replica.workspaceDoc.nextVersion())
    }

    func loadReplicaFromDiskIfNeeded() async {
        if replicaDiskLoadCompleted { return }
        if let existing = replicaLoadTask {
            await existing.value
            return
        }
        replicaLoaded = true
        let replicaURL = self.replicaURL
        let cursorsURL = self.cursorsURL
        let sidecarURL = self.transcriptSidecarURL
        let task = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                () -> (
                    stored: ReplicaState?,
                    cursorState: WorkspaceSyncCursorState?,
                    cursorDigest: String?,
                    sidecarChunks: [String: SyncedTranscriptChunk],
                    sidecarDigests: [String: String],
                    initialMetaDigest: String?
                ) in
                let stored = (try? Data(contentsOf: replicaURL)).flatMap {
                    try? JSONDecoder().decode(ReplicaState.self, from: $0)
                }
                let cursors = WorkspaceSyncCursorSidecar.loadWithDigest(from: cursorsURL)
                let sidecar = WorkspaceTranscriptChunkSidecar.loadChunksWithDigests(from: sidecarURL)
                let hasInlineCursors = stored.map {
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
                if let stored, !stored.migratedFromLegacyFormat, stored.workspaceDoc.transcriptChunks.isEmpty, !hasInlineCursors {
                    initialMetaDigest = SyncRecordDigest.sha256(stored)
                } else {
                    initialMetaDigest = nil
                }
                return (stored, cursors.state, cursors.digest, sidecar.chunks, sidecar.digests, initialMetaDigest)
            }.value
            guard let self else { return }

            self.replicaDiskState.withLock { state in
                if state.metaDigest == nil { state.metaDigest = result.initialMetaDigest }
                if state.cursorsDigest == nil { state.cursorsDigest = result.cursorDigest }
                for (id, digest) in result.sidecarDigests where state.chunkDigests[id] == nil {
                    state.chunkDigests[id] = digest
                }
            }

            if let stored = result.stored {
                if self.replica.workspaceDoc.sessions.isEmpty &&
                    self.replica.workspaceDoc.notes.isEmpty &&
                    self.replica.workspaceDoc.outcomes.isEmpty &&
                    self.replica.workspaceDoc.tasks.isEmpty &&
                    self.replica.workspaceDoc.taskLinks.isEmpty &&
                    self.replica.workspaceDoc.taskProfiles.isEmpty &&
                    self.replica.workspaceDoc.contextSettings.isEmpty &&
                    self.replica.workspaceDoc.transcriptChunks.isEmpty {
                    self.replica.workspaceDoc = stored.workspaceDoc
                } else {
                    _ = self.replica.workspaceDoc.mergeLibraryRecords(stored.workspaceDoc.allLibraryRecords)
                    _ = self.replica.workspaceDoc.mergeTranscriptRecords(stored.workspaceDoc.transcriptChunks.values.map { .chunk($0) })
                }
                if self.replica.scheduleDoc.occurrences.isEmpty {
                    self.replica.scheduleDoc = stored.scheduleDoc
                } else {
                    _ = self.replica.scheduleDoc.merge(stored.scheduleDoc.records)
                }
                if self.replica.libraryToken == nil { self.replica.libraryToken = stored.libraryToken }
                if self.replica.transcriptToken == nil { self.replica.transcriptToken = stored.transcriptToken }
                if self.replica.scheduleToken == nil { self.replica.scheduleToken = stored.scheduleToken }
                for (k, v) in stored.zoneGenerations where self.replica.zoneGenerations[k] == nil {
                    self.replica.zoneGenerations[k] = v
                }
                for (k, v) in stored.acknowledgedLibraryDigests where self.replica.acknowledgedLibraryDigests[k] == nil {
                    self.replica.acknowledgedLibraryDigests[k] = v
                }
                for (k, v) in stored.acknowledgedTranscriptDigests where self.replica.acknowledgedTranscriptDigests[k] == nil {
                    self.replica.acknowledgedTranscriptDigests[k] = v
                }
                for (k, v) in stored.acknowledgedScheduleDigests where self.replica.acknowledgedScheduleDigests[k] == nil {
                    self.replica.acknowledgedScheduleDigests[k] = v
                }
                self.replica.knownLocalSessions.formUnion(stored.knownLocalSessions)
                if let storedAttendance = stored.localAttendance {
                    var merged = storedAttendance
                    for (k, v) in self.replica.localAttendance ?? [:] { merged[k] = v }
                    self.replica.localAttendance = merged
                }
                if let storedLinks = stored.calendarLinks {
                    var merged = self.replica.calendarLinks ?? [:]
                    for (k, v) in storedLinks {
                        merged[k] = merged[k]?.merging(v) ?? v
                    }
                    self.replica.calendarLinks = merged
                }
                if let storedGroups = stored.historyGroups {
                    var merged = self.replica.historyGroups ?? [:]
                    for (k, v) in storedGroups {
                        merged[k] = merged[k]?.merging(v) ?? v
                    }
                    self.replica.historyGroups = merged
                }
                if let storedPendingApply = stored.pendingHistoryApply {
                    self.replica.pendingHistoryApply = (self.replica.pendingHistoryApply ?? []).union(storedPendingApply)
                }
                if let storedPendingSessions = stored.pendingCloudSessions {
                    self.replica.pendingCloudSessions = (self.replica.pendingCloudSessions ?? []).union(storedPendingSessions)
                }
                if let storedPendingSettings = stored.pendingCloudSettings {
                    self.replica.pendingCloudSettings = (self.replica.pendingCloudSettings ?? []).union(storedPendingSettings)
                }
                for (k, v) in stored.lastExportedNoteMarkdown where self.replica.lastExportedNoteMarkdown[k] == nil {
                    self.replica.lastExportedNoteMarkdown[k] = v
                }
                for (k, v) in stored.lastExportedOutcomes where self.replica.lastExportedOutcomes[k] == nil {
                    self.replica.lastExportedOutcomes[k] = v
                }
                for (k, v) in stored.lastExportedTaskIDs where self.replica.lastExportedTaskIDs[k] == nil {
                    self.replica.lastExportedTaskIDs[k] = v
                }
                if self.replica.lastExportedProfile == nil {
                    self.replica.lastExportedProfile = stored.lastExportedProfile
                }
                for (k, v) in stored.lastExportedSettingsRaw where self.replica.lastExportedSettingsRaw[k] == nil {
                    self.replica.lastExportedSettingsRaw[k] = v
                }
                for (k, v) in stored.lastRemoteSettingsRaw where self.replica.lastRemoteSettingsRaw[k] == nil {
                    self.replica.lastRemoteSettingsRaw[k] = v
                }
                if self.replica.lastExportedAssistantBaseline == nil {
                    self.replica.lastExportedAssistantBaseline = stored.lastExportedAssistantBaseline
                }
                self.replica.migratedFromLegacyFormat = self.replica.migratedFromLegacyFormat || stored.migratedFromLegacyFormat
            }
            if let cs = result.cursorState {
                if result.stored?.migratedFromLegacyFormat == true {
                    for (k, v) in cs.acknowledgedLibraryDigests where self.replica.acknowledgedLibraryDigests[k] == nil {
                        self.replica.acknowledgedLibraryDigests[k] = v
                    }
                    for (k, v) in cs.acknowledgedTranscriptDigests where self.replica.acknowledgedTranscriptDigests[k] == nil {
                        self.replica.acknowledgedTranscriptDigests[k] = v
                    }
                    for (k, v) in cs.acknowledgedScheduleDigests where self.replica.acknowledgedScheduleDigests[k] == nil {
                        self.replica.acknowledgedScheduleDigests[k] = v
                    }
                } else {
                    for (k, v) in cs.acknowledgedLibraryDigests { self.replica.acknowledgedLibraryDigests[k] = v }
                    for (k, v) in cs.acknowledgedTranscriptDigests { self.replica.acknowledgedTranscriptDigests[k] = v }
                    for (k, v) in cs.acknowledgedScheduleDigests { self.replica.acknowledgedScheduleDigests[k] = v }
                }
                if let token = cs.libraryToken { self.replica.libraryToken = token }
                if let token = cs.transcriptToken { self.replica.transcriptToken = token }
                if let token = cs.scheduleToken { self.replica.scheduleToken = token }
                for (k, v) in cs.zoneGenerations { self.replica.zoneGenerations[k] = v }
                self.replica.workspaceDoc.restoreCloudTranscriptIndex(cs.cloudTranscriptIndex)
            }
            if !result.sidecarChunks.isEmpty {
                self.replica.workspaceDoc.restoreTranscriptChunks(result.sidecarChunks)
            }

            self.replicaDiskLoadCompleted = true
            if result.stored != nil || !result.sidecarChunks.isEmpty {
                self.historyTopologyRevision &+= 1
                self.objectWillChange.send()
            }
            if self.needsPersistAfterReplicaLoad {
                self.needsPersistAfterReplicaLoad = false
                self.persistReplica()
            }
        }
        replicaLoadTask = task
        await task.value
        replicaLoadTask = nil
    }

    private func persistReplica() {
        guard replicaDiskLoadCompleted else {
            needsPersistAfterReplicaLoad = true
            return
        }
        replicaWriter.schedule(ReplicaWriteSnapshot(revision: replicaRevision, state: replica))
    }

    func persistReplicaCheckpoint() async throws {
        await loadReplicaFromDiskIfNeeded()
        try await replicaWriter.checkpoint(ReplicaWriteSnapshot(revision: replicaRevision, state: replica))
    }
}

@MainActor
final class MacWorkspaceReplicaWriter<State: Equatable & Sendable> {
    private struct Request {
        let snapshot: State
        let checkpoint: CheckedContinuation<Void, Error>?
    }

    private let write: @Sendable (State) throws -> Void
    private let debounce: Duration
    private var persisted: State?
    private var pending: [Request] = []
    private var writing = false
    private var debounceSleepTask: Task<Void, Never>?

    init(persisted: State?, debounce: Duration = .zero, write: @escaping @Sendable (State) throws -> Void) {
        self.persisted = persisted
        self.debounce = debounce
        self.write = write
    }

    func schedule(_ snapshot: State) {
        enqueue(Request(snapshot: snapshot, checkpoint: nil))
    }

    func checkpoint(_ snapshot: State) async throws {
        try await withCheckedThrowingContinuation { continuation in
            enqueue(Request(snapshot: snapshot, checkpoint: continuation))
        }
    }

    private func enqueue(_ request: Request) {
        // Later snapshots include all earlier changes. A checkpoint must reach disk
        // before its caller applies the pending merge to the local library.
        if let last = pending.last, last.checkpoint == nil { pending.removeLast() }
        pending.append(request)
        if request.checkpoint != nil {
            debounceSleepTask?.cancel()
        }
        guard !writing else { return }
        writing = true
        Task {
            while !pending.isEmpty {
                if pending.first?.checkpoint == nil, debounce > .zero {
                    let sleepTask = Task<Void, Never> { try? await Task.sleep(for: debounce) }
                    debounceSleepTask = sleepTask
                    await sleepTask.value
                    debounceSleepTask = nil
                }
                guard !pending.isEmpty else { break }
                let next = pending.removeFirst()
                let snapshot = next.snapshot
                let result = await Task.detached(priority: .utility) { [write, persisted] in
                    if snapshot != persisted { try write(snapshot) }
                }.result
                switch result {
                case .success:
                    persisted = snapshot
                case .failure(let error):
                    let ns = error as NSError
                    probeLog("workspace-replica-write-failed", ["domain": ns.domain, "code": ns.code])
                }
                next.checkpoint?.resume(with: result)
            }
            writing = false
        }
    }
}
