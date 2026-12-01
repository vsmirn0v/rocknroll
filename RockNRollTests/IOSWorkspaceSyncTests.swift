import CloudKit
import ConferenceCore
import Foundation
import XCTest
@testable import RockNRoll

@MainActor
final class IOSWorkspaceSyncTests: XCTestCase {
    private var temp: URL!
    private var stores: [IOSWorkspaceStore] = []
    private var coordinator: IOSWorkspaceCoordinator?

    override func setUp() {
        super.setUp()
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ios-workspace-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        coordinator = nil
        for store in stores { await store.close() }
        stores.removeAll()
        try? FileManager.default.removeItem(at: temp)
        try await super.tearDown()
    }

    // MARK: - Mocks

    @MainActor
    private final class MockZoneTransport<Record: SyncZoneRecord>: CloudZoneTransporting {
        var records: [String: Record] = [:]
        var savedRecordIDs: [String] = []
        var deletedIDs: [String] = []
        var generation = "zone-gen-1"
        var connectError: Error?
        var connectCalls = 0
        var fetchCalls = 0
        var onConnect: (() async throws -> Void)?

        func connect() async throws -> CloudZoneSession {
            connectCalls += 1
            if let onConnect { try await onConnect() }
            if let connectError { throw connectError }
            return CloudZoneSession(account: "acc-1", generation: generation)
        }

        func fetch(session: CloudZoneSession, after token: Data?) async throws -> CloudZoneChanges<Record> {
            fetchCalls += 1
            return CloudZoneChanges(records: Array(records.values), token: Data([1]))
        }

        func save(_ values: [Record], session: CloudZoneSession) async throws -> [Record] {
            values.map { record in
                let id = record.syncRecordID
                savedRecordIDs.append(id)
                let merged = records[id]?.merging(record) ?? record
                records[id] = merged
                return merged
            }
        }

        func delete(syncRecordIDs: [String], session: CloudZoneSession) async throws {
            for id in syncRecordIDs {
                records.removeValue(forKey: id)
                deletedIDs.append(id)
            }
        }

        func clear(session: CloudZoneSession) async throws {
            records.removeAll()
            deletedIDs.removeAll()
        }
    }

    private actor MockOutcomeWriter: PortableOutcomeWriting {
        var callCount = 0
        private var failure: PortableOutcomeError?
        private var recordedLanguages: [String] = []
        var nextResult = PortableOutcomeResult(
            summary: "Generated on iPhone",
            decisions: ["Proceed offline"],
            tasks: [
                SyncedTaskSnapshot(
                    id: UUID(),
                    text: "Send follow-up notes",
                    owner: "Vlad",
                    reminderAt: Date().addingTimeInterval(3600)
                )
            ],
            openQuestions: ["Any blockers?"]
        )

        func calls() -> Int { callCount }
        func fail(with error: PortableOutcomeError?) { failure = error }
        func languages() -> [String] { recordedLanguages }
        func setNextResult(_ result: PortableOutcomeResult) { nextResult = result }

        func generateOutcome(
            title: String,
            endedAt: Date,
            events: [SyncedTranscriptEvent],
            notes: String,
            language: String,
            configuration: PortableOutcomeConfiguration
        ) async throws -> PortableOutcomeResult {
            try await generateOutcome(
                title: title,
                endedAt: endedAt,
                events: events,
                notes: notes,
                language: language,
                configuration: configuration,
                customInstructions: nil
            )
        }

        func generateOutcome(
            title: String,
            endedAt: Date,
            events: [SyncedTranscriptEvent],
            notes: String,
            language: String,
            configuration: PortableOutcomeConfiguration,
            customInstructions: String?
        ) async throws -> PortableOutcomeResult {
            callCount += 1
            recordedLanguages.append(language)
            if let failure { throw failure }
            return nextResult
        }
    }

    private actor DisabledCalendarReader: CalendarReading {
        func access() -> CalendarAccess { .denied }
        func requestAccess() -> Bool { false }
        func read(selected: Set<String>, now: Date, knownOrigins: Set<String>, aliases: [String: URL]) -> CalendarSnapshot {
            .init(calendars: [], meetings: [])
        }
    }

    // MARK: - Helpers

    private func makeCoordinator(
        isOnline: @escaping () -> Bool = { true },
        graceOverride: TimeInterval? = 0.05
    ) async throws -> (
        workspace: IOSWorkspaceCoordinator,
        store: IOSWorkspaceStore,
        calendar: CalendarMeetingStore,
        roomSync: RoomSyncCoordinator,
        writer: MockOutcomeWriter,
        libraryCloud: MockZoneTransport<MeetingLibrarySyncRecord>,
        transcriptCloud: MockZoneTransport<MeetingTranscriptSyncRecord>,
        scheduleCloud: MockZoneTransport<MeetingScheduleSyncRecord>,
        scheduledNotificationIDs: Box<[UUID]>,
        reopenWorkspace: @MainActor () -> IOSWorkspaceCoordinator,
        preferences: UserDefaults
    ) {
        let suiteName = "IOSWorkspaceSyncTests.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suiteName)!
        prefs.set(true, forKey: "iCloudSync.workspace")
        prefs.set(true, forKey: "iCloudSync.shareCalendar")
        prefs.set(TranscriptSyncRetention.days30.rawValue, forKey: "iCloudSync.transcriptRetention")

        let history = RoomHistoryStore(storage: RoomSyncCoordinatorTests.Storage())
        let roomSync = RoomSyncCoordinator(
            history: history,
            name: "Vlad",
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            transport: RoomSyncCoordinatorTests.Cloud()
        )
        roomSync.setEnabled(true)
        roomSync.setSyncWorkspace(true)
        roomSync.setShareCalendar(true)

        let detector = MeetingEngineDetector(serviceName: "fixture", session: URLSession(configuration: .ephemeral))
        let reminders = CalendarReminderCoordinator(
            preferences: prefs,
            storage: CalendarReminderTests.Storage(),
            notifications: CalendarReminderTests.Notifications()
        )
        let calendar = CalendarMeetingStore(
            reader: DisabledCalendarReader(),
            detector: detector,
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            reminders: reminders
        )

        let store = IOSWorkspaceStore(root: temp.appendingPathComponent("DB", isDirectory: true))
        try await store.prepare()
        stores.append(store)

        let writer = MockOutcomeWriter()
        let libraryCloud = MockZoneTransport<MeetingLibrarySyncRecord>()
        let transcriptCloud = MockZoneTransport<MeetingTranscriptSyncRecord>()
        let scheduleCloud = MockZoneTransport<MeetingScheduleSyncRecord>()
        let archiveStore = TranscriptArchiveStore(root: temp.appendingPathComponent("Archive", isDirectory: true), preferences: prefs)
        let scheduledIDs = Box<[UUID]>([])

        @MainActor func openWorkspace() -> IOSWorkspaceCoordinator { IOSWorkspaceCoordinator(
            store: store,
            calendar: calendar,
            syncPreferences: roomSync,
            preferences: prefs,
            outcomeWriter: writer,
            archiveStore: archiveStore,
            libraryTransport: AnyCloudZoneTransport(libraryCloud),
            transcriptTransport: AnyCloudZoneTransport(transcriptCloud),
            scheduleTransport: AnyCloudZoneTransport(scheduleCloud),
            isNetworkOnline: isOnline,
            macGraceOverrideSeconds: graceOverride,
            scheduleTaskNotification: { task in scheduledIDs.value.append(task.id) },
            cancelTaskNotification: { _ in }
        ) }
        let ws = openWorkspace()
        self.coordinator = ws
        ws.start()
        try await Task.sleep(for: .milliseconds(50))
        return (ws, store, calendar, roomSync, writer, libraryCloud, transcriptCloud, scheduleCloud, scheduledIDs, openWorkspace, prefs)
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    // MARK: - Tests

    func testStorePersistenceSearchThreeWayNoteMergeAndLocalTranscripts() async throws {
        let dbRoot = temp.appendingPathComponent("StoreUnit", isDirectory: true)
        let store = IOSWorkspaceStore(root: dbRoot)
        try await store.prepare()
        stores.append(store)

        let sid = UUID()
        let now = Date()
        let session = IOSMeetingSessionItem(
            id: sid,
            occurrenceKey: "room:ios-unit-1",
            title: "Quartet Rehearsal Notes",
            hasTitleOverride: false,
            invitation: URL(string: "https://meet.example.com/quartet"),
            roomIdentity: "https://meet.example.com/quartet",
            calendarSeriesID: nil,
            externalSeriesID: nil,
            startedAt: now,
            endedAt: now.addingTimeInterval(600),
            timeZoneID: "UTC",
            state: "ended",
            legs: [:],
            createdAt: now,
            updatedAt: now
        )
        try await store.upsertSession(session)

        let base = "Agenda:\n- Tempo\n\nNotes:\nOriginal line\n\nClosing:"
        _ = try await store.saveNote(sessionID: sid, markdown: base + "\n- Local phone point")
        try await store.saveNoteSyncBase(sid, markdown: base)

        let remoteNote = SyncedMeetingNote(
            sessionID: sid,
            noteID: UUID(),
            markdown: "Agenda:\n- Tempo\n- Mac remote point\n\nNotes:\nOriginal line\n\nClosing:",
            version: SyncVersion(counter: 3, device: "mac-1"),
            parentSHA256: SyncedMeetingNote.sha256(base),
            updatedAt: now.addingTimeInterval(30),
            isDeleted: SyncValue(false, version: SyncVersion(counter: 3, device: "mac-1"))
        )
        let merged = try await store.applyRemoteNote(remoteNote, localDeviceID: "iphone-1")
        XCTAssertTrue(merged.changed)
        XCTAssertTrue(merged.markdown.contains("Mac remote point"))
        XCTAssertTrue(merged.markdown.contains("Local phone point"))

        try await store.appendTranscriptEvents(sessionID: sid, events: [
            SyncedTranscriptEvent(id: "e1", kind: "transcript", occurredAt: now, speaker: "Vlad", isOwn: true, text: "Let us tune to A440", deviceID: "iphone-1")
        ])
        let loadedEvents = try await store.loadTranscriptEvents(sessionID: sid)
        XCTAssertEqual(loadedEvents.map(\.text), ["Let us tune to A440"])

        let hits = try await store.search(query: "Quartet")
        XCTAssertEqual(hits.map(\.sessionID), [sid])
    }

    func testOnlineMacPreferenceAdoptsMacOutcomeWithoutDuplicateGeneration() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.08)
        f.workspace.outcomeConfig = PortableOutcomeConfiguration(
            autoGenerateOnLeave: true,
            providerKind: .openAI,
            model: "gpt-4.1-mini"
        )
        f.workspace.setRemoteAIConsent(true)
        f.workspace.saveAPIKey("sk-test-token", for: .openAI)

        let controllerID = UUID()
        let url = URL(string: "https://meet.example.com/mac-first")!
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "Design Sync",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        try await Task.sleep(for: .milliseconds(50))

        // Mac is in the same call with an outcome writer enabled.
        let macVersion = SyncVersion(counter: 10, device: "mac-1")
        let now = Date()
        let macSession = SyncedMeetingSession(
            id: sid,
            occurrenceKey: MeetingWorkspaceSyncDocument.occurrenceKey(calendarSeriesExternalID: nil, roomIdentity: url.absoluteString, startedAt: now),
            title: SyncValue("Design Sync", version: macVersion),
            hasTitleOverride: SyncValue(false, version: macVersion),
            invitation: SyncValue(url, version: macVersion),
            roomIdentity: url.absoluteString,
            startedAt: now,
            endedAt: SyncValue(nil, version: macVersion),
            timeZoneID: "UTC",
            state: SyncValue("active", version: macVersion),
            legs: ["mac-1": DeviceParticipationLeg(deviceID: "mac-1", deviceKind: .mac, joinedAt: now, leftAt: nil, hasOutcomeWriter: true, updatedAt: now)],
            isDeleted: SyncValue(false, version: macVersion),
            createdAt: now,
            updatedAt: now
        )
        f.libraryCloud.records["session:" + sid.uuidString] = .session(macSession)
        await f.workspace.synchronizeNow()

        f.workspace.recordLiveEvents(controllerID: controllerID, events: [
            SyncedTranscriptEvent(id: "t1", kind: "transcript", occurredAt: now, speaker: "Vlad", text: "Let Mac summarize this", deviceID: f.roomSync.deviceID)
        ], micIntervals: [])

        // Inject Mac's generated ready outcome right as the call ends so iPhone adopts it within the grace window.
        let readyVersion = SyncVersion(counter: 11, device: "mac-1")
        let macOutcome = SyncedMeetingOutcome(
            outcomeID: UUID(),
            sessionID: sid,
            state: SyncValue("ready", version: readyVersion),
            summary: SyncValue("Mac generated this authoritative summary.", version: readyVersion),
            decisions: SyncValue(["Use Mac summary"], version: readyVersion),
            openQuestions: SyncValue([], version: readyVersion),
            writerTier: 2,
            reviewCandidates: SyncValue([], version: readyVersion),
            updatedAt: Date(),
            isDeleted: SyncValue(false, version: readyVersion)
        )
        f.libraryCloud.records["outcome:" + sid.uuidString] = .outcome(macOutcome)

        f.workspace.finishSession(controllerID: controllerID, endedAt: Date())
        try await Task.sleep(for: .milliseconds(250))

        let calls = await f.writer.calls()
        XCTAssertEqual(calls, 0, "iPhone should adopt Mac's outcome rather than invoking local outcome writer")
        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.summary, "Mac generated this authoritative summary.")
    }

    func testSoloPhoneGeneratesOutcomeLocallyAndSchedulesOwnedReminder() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.05)
        f.workspace.outcomeConfig = PortableOutcomeConfiguration(
            autoGenerateOnLeave: true,
            providerKind: .openAI,
            model: "gpt-4.1-mini"
        )
        f.workspace.setRemoteAIConsent(true)
        f.workspace.saveAPIKey("sk-test-token", for: .openAI)
        await f.workspace.saveTaskProfile(IOSTaskProfile(profileID: "default", assigneeID: "Vlad", aliases: ["Vlad"]))

        let controllerID = UUID()
        let url = URL(string: "https://meet.example.com/solo-ios")!
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "Solo Planning",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        try await Task.sleep(for: .milliseconds(50))

        f.workspace.recordLiveEvents(controllerID: controllerID, events: [
            SyncedTranscriptEvent(id: "t-ios", kind: "transcript", occurredAt: Date(), speaker: "Vlad", isOwn: true, text: "I will send follow-up notes.", deviceID: f.roomSync.deviceID)
        ], micIntervals: [])

        f.workspace.finishSession(controllerID: controllerID, endedAt: Date())
        try await Task.sleep(for: .milliseconds(250))

        let calls = await f.writer.calls()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.summary, "Generated on iPhone")
        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.writerTier, 1)
        XCTAssertEqual(f.workspace.tasks.count, 1)
        XCTAssertFalse(f.scheduledNotificationIDs.value.isEmpty)
        XCTAssertNotNil(f.libraryCloud.records["outcome:" + sid.uuidString])
    }

    func testRemoteConsentBlocksManualAndAutomaticSummariesAndFollowsTheExactRecipient() async throws {
        let f = try await makeCoordinator()
        let workspace = f.workspace
        workspace.outcomeConfig = .init(providerKind: .custom, baseURL: "https://ai.example.test/team-a/v1", model: "fixture")
        let id = UUID()
        XCTAssertFalse(workspace.hasPermittedOutcomeWriter)
        XCTAssertThrowsError(try workspace.permittedAIConfiguration())
        await workspace.generateOutcomeNow(sessionID: id)
        await workspace.generateOutcomeNow(sessionID: id, automatic: true)
        let calls = await f.writer.calls()
        XCTAssertEqual(calls, 0)
        XCTAssertNotNil(workspace.outcomeErrors[id])

        workspace.setRemoteAIConsent(true)
        XCTAssertEqual(try workspace.permittedAIConfiguration().endpoint, workspace.outcomeConfig.endpoint)
        XCTAssertTrue(f.reopenWorkspace().remoteAISharingAllowed)
        workspace.outcomeConfig.model = "another-model"
        XCTAssertTrue(workspace.remoteAISharingAllowed)
        workspace.outcomeConfig.baseURL = "https://ai.example.test/team-b/v1"
        XCTAssertFalse(workspace.remoteAISharingAllowed)
        XCTAssertFalse(f.reopenWorkspace().remoteAISharingAllowed)
        workspace.outcomeConfig.baseURL = "https://ai.example.test/team-a/v1"
        XCTAssertFalse(workspace.remoteAISharingAllowed)
        workspace.setRemoteAIConsent(true)
        workspace.setRemoteAIConsent(false)
        XCTAssertThrowsError(try workspace.permittedAIConfiguration())
        workspace.outcomeConfig = .init(providerKind: .appleOnDevice)
        XCTAssertEqual(try workspace.permittedAIConfiguration().providerKind, .appleOnDevice)
    }

    func testSummaryHTTPFailureIsIncludedInExportDiagnostics() async throws {
        let f = try await makeCoordinator()
        f.workspace.outcomeConfig = .init(providerKind: .openAI, model: "gpt-5.4-mini")
        f.workspace.setRemoteAIConsent(true)
        await f.writer.fail(with: .http(status: 400, code: "unsupported_parameter", parameter: "max_tokens"))
        let url = URL(string: "https://meet.example.com/diagnostics-fixture")!
        let sid = f.workspace.beginSession(
            controllerID: UUID(), requestedWorkspaceID: nil, title: "Private diagnostics fixture title",
            invitation: url, roomIdentity: url.absoluteString, calendarMeeting: nil
        )
        f.workspace.updateNoteDraft("Private diagnostics fixture note", for: sid)
        await f.workspace.generateOutcomeNow(sessionID: sid)

        let line = try XCTUnwrap(AppDiagnostics.report().split(separator: "\n").last {
            $0.contains("\"event\":\"meeting-summary-error\"") && $0.contains("\"model\":\"gpt-5.4-mini\"")
        })
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(event["provider"] as? String, "openAI")
        XCTAssertEqual(event["httpStatus"] as? Int, 400)
        XCTAssertEqual(event["providerCode"] as? String, "unsupported_parameter")
        XCTAssertEqual(event["parameter"] as? String, "max_tokens")
        XCTAssertEqual(event["hasNotes"] as? Bool, true)
        XCTAssertFalse(line.contains("Private diagnostics fixture"))
        XCTAssertFalse(line.contains("meet.example.com"))

        let failedSession = try await f.store.session(sid)
        XCTAssertEqual(failedSession?.outcomeClaim?.state, "failed")

        await f.writer.fail(with: nil)
        await f.workspace.generateOutcomeNow(sessionID: sid)
        let recoveredSession = try await f.store.session(sid)
        XCTAssertEqual(recoveredSession?.outcomeClaim?.state, "ready")
        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.summary, "Generated on iPhone")
    }

    func testRemoteMacCalendarProjectsIntoPhoneAgendaWhenLocalCalendarOff() async throws {
        let f = try await makeCoordinator()
        XCTAssertTrue(f.calendar.meetings.isEmpty)

        let now = Date()
        let v1 = SyncVersion(counter: 1, device: "mac-1")
        let joinURL = URL(string: "https://meet.example.com/mac-cal")!
        let occ = SyncedCalendarOccurrence(
            occurrenceKey: "cal:series-1:\(Int(now.timeIntervalSince1970))",
            seriesKey: "series-1",
            title: "Mac Synced Weekly",
            calendarTitle: "Work (Mac)",
            start: now.addingTimeInterval(600),
            end: now.addingTimeInterval(2400),
            invitation: joinURL,
            engine: .guest,
            sourceDevices: ["mac-1": now],
            isDeleted: SyncValue(false, version: v1),
            updatedAt: now
        )
        f.scheduleCloud.records["cal:" + occ.occurrenceKey] = .occurrence(occ)

        await f.workspace.synchronizeNow()

        XCTAssertEqual(f.calendar.syncedRemoteMeetings.count, 1)
        XCTAssertEqual(f.calendar.syncedRemoteMeetings.first?.title, "Mac Synced Weekly")
        XCTAssertEqual(f.calendar.syncedRemoteMeetings.first?.isRemoteSynced, true)
        XCTAssertEqual(f.calendar.meetings.first?.title, "Mac Synced Weekly")
    }

    func testTranscriptRetentionPrunesOldCloudChunksAndObsidianSaveRoundtrip() async throws {
        let f = try await makeCoordinator()
        f.roomSync.setTranscriptRetention(.days7)

        let oldID = UUID()
        let oldStart = Date().addingTimeInterval(-10 * 86_400)
        let v1 = SyncVersion(counter: 1, device: "mac-1")
        let oldSession = SyncedMeetingSession(
            id: oldID,
            occurrenceKey: "room:aged-ios",
            title: SyncValue("Aged Call", version: v1),
            hasTitleOverride: SyncValue(false, version: v1),
            invitation: SyncValue(nil, version: v1),
            roomIdentity: "https://meet.example.com/aged",
            startedAt: oldStart,
            endedAt: SyncValue(oldStart.addingTimeInterval(600), version: v1),
            timeZoneID: "UTC",
            state: SyncValue("ended", version: v1),
            isDeleted: SyncValue(false, version: v1),
            createdAt: oldStart,
            updatedAt: oldStart
        )
        let oldChunk = SyncedTranscriptChunk(
            sessionID: oldID,
            deviceID: "mac-1",
            chunkIndex: 0,
            sessionStartedAt: oldStart,
            sessionEndedAt: oldStart.addingTimeInterval(600),
            events: [
                SyncedTranscriptEvent(id: "old-1", kind: "transcript", occurredAt: oldStart, speaker: "Host", text: "Preserved locally", deviceID: "mac-1")
            ]
        )

        f.libraryCloud.records["session:" + oldID.uuidString] = .session(oldSession)
        f.transcriptCloud.records["transcript:" + oldChunk.id] = .chunk(oldChunk)

        await f.workspace.synchronizeNow()

        XCTAssertTrue(f.transcriptCloud.deletedIDs.contains("transcript:" + oldChunk.id))
        XCTAssertNil(f.transcriptCloud.records["transcript:" + oldChunk.id])

        let display = await f.workspace.transcriptForDisplay(sessionID: oldID)
        XCTAssertEqual(display.events.map(\.text), ["Preserved locally"])
        XCTAssertTrue(display.isLocalArchiveOnly)

        // Manual save in Obsidian request + receipt roundtrip
        await f.workspace.requestSaveInObsidian(sessionID: oldID)
        guard case .session(let uploaded)? = f.libraryCloud.records["session:" + oldID.uuidString] else {
            return XCTFail("Expected session uploaded to CloudKit")
        }
        XCTAssertNotNil(uploaded.manualObsidianSaveAt?.value ?? nil)

        var withReceipt = uploaded
        let vRec = SyncVersion(counter: 9, device: "mac-1")
        withReceipt.obsidianReceipt = SyncValue(
            ObsidianSyncReceipt(exporterDeviceID: "mac-1", state: "exported", relativePath: "Meetings/Aged Call.md", exportedRevision: 3),
            version: vRec
        )
        f.libraryCloud.records["session:" + oldID.uuidString] = .session(withReceipt)
        await f.workspace.synchronizeNow()

        XCTAssertEqual(f.workspace.sessions.first(where: { $0.id == oldID })?.obsidianReceipt?.state, "exported")
        XCTAssertEqual(f.workspace.sessions.first(where: { $0.id == oldID })?.obsidianReceipt?.relativePath, "Meetings/Aged Call.md")
    }

    func testSyncFromMacWithMultipleSameRoomSessionsAndTaskMutationsDoesNotCrash() async throws {
        let f = try await makeCoordinator()
        let now = Date()
        let vMac = SyncVersion(counter: 1, device: "mac-1")
        let vOther = SyncVersion(counter: 2, device: "ios-other")

        // 1. Two historical Mac sessions in the exact same room (reproduces build 127 exclusivity crash path).
        let hist1 = UUID()
        let hist2 = UUID()
        for (idx, sid) in [hist1, hist2].enumerated() {
            let start = now.addingTimeInterval(Double(-(2 - idx) * 86_400))
            let sess = SyncedMeetingSession(
                id: sid,
                occurrenceKey: "room:daily-\(idx)",
                title: SyncValue("Daily Sync #\(idx + 1)", version: vMac),
                hasTitleOverride: SyncValue(false, version: vMac),
                invitation: SyncValue(URL(string: "https://rock.glowsoft.ru/daily"), version: vMac),
                roomIdentity: "rock.glowsoft.ru · daily",
                startedAt: start,
                endedAt: SyncValue(start.addingTimeInterval(1800), version: vMac),
                timeZoneID: "UTC",
                state: SyncValue("ended", version: vMac),
                legs: ["mac-1": .init(deviceID: "mac-1", deviceKind: .mac, joinedAt: start)],
                isDeleted: SyncValue(false, version: vMac),
                createdAt: start,
                updatedAt: start
            )
            f.libraryCloud.records["session:" + sid.uuidString] = .session(sess)
        }

        // 2. Overlapping cross-device pair in "rock.glowsoft.ru · standup" that SHOULD coalesce.
        let winID = UUID()
        let loseID = UUID()
        let winSess = SyncedMeetingSession(
            id: winID,
            occurrenceKey: "room:standup-1",
            title: SyncValue("Standup", version: vMac),
            hasTitleOverride: SyncValue(false, version: vMac),
            invitation: SyncValue(nil, version: vMac),
            roomIdentity: "rock.glowsoft.ru · standup",
            startedAt: now.addingTimeInterval(-300),
            endedAt: SyncValue(nil, version: vMac),
            timeZoneID: "UTC",
            state: SyncValue("active", version: vMac),
            legs: ["mac-1": .init(deviceID: "mac-1", deviceKind: .mac, joinedAt: now.addingTimeInterval(-300))],
            isDeleted: SyncValue(false, version: vMac),
            createdAt: now.addingTimeInterval(-300),
            updatedAt: now.addingTimeInterval(-300)
        )
        let loseSess = SyncedMeetingSession(
            id: loseID,
            occurrenceKey: "room:standup-2",
            title: SyncValue("Standup Mobile", version: vOther),
            hasTitleOverride: SyncValue(false, version: vOther),
            invitation: SyncValue(nil, version: vOther),
            roomIdentity: "rock.glowsoft.ru · standup",
            startedAt: now.addingTimeInterval(-240),
            endedAt: SyncValue(nil, version: vOther),
            timeZoneID: "UTC",
            state: SyncValue("active", version: vOther),
            legs: ["ios-other": .init(deviceID: "ios-other", deviceKind: .ios, joinedAt: now.addingTimeInterval(-240))],
            isDeleted: SyncValue(false, version: vOther),
            createdAt: now.addingTimeInterval(-240),
            updatedAt: now.addingTimeInterval(-240)
        )
        f.libraryCloud.records["session:" + winID.uuidString] = .session(winSess)
        f.libraryCloud.records["session:" + loseID.uuidString] = .session(loseSess)

        // 3. Deleted session + deleted note (must not resurrect).
        let deadID = UUID()
        let deadSess = SyncedMeetingSession(
            id: deadID,
            occurrenceKey: "room:dead",
            title: SyncValue("Deleted Call", version: vMac),
            hasTitleOverride: SyncValue(false, version: vMac),
            invitation: SyncValue(nil, version: vMac),
            roomIdentity: "rock.glowsoft.ru · dead",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: SyncValue(now.addingTimeInterval(-6000), version: vMac),
            timeZoneID: "UTC",
            state: SyncValue("ended", version: vMac),
            legs: ["mac-1": .init(deviceID: "mac-1", deviceKind: .mac, joinedAt: now.addingTimeInterval(-7200))],
            isDeleted: SyncValue(true, version: vMac),
            createdAt: now.addingTimeInterval(-7200),
            updatedAt: now.addingTimeInterval(-6000)
        )
        let deadNote = SyncedMeetingNote(
            sessionID: deadID,
            noteID: UUID(),
            markdown: "Should stay gone",
            version: vMac,
            updatedAt: now.addingTimeInterval(-6000),
            isDeleted: SyncValue(true, version: vMac)
        )
        f.libraryCloud.records["session:" + deadID.uuidString] = .session(deadSess)
        f.libraryCloud.records["note:" + deadID.uuidString] = .note(deadNote)

        // 4. Manual task on a session without an outcome.
        let manualTaskID = UUID()
        let manualTask = SyncedMeetingTask(
            id: manualTaskID,
            sessionID: hist1,
            outcomeID: UUID(),
            ordinal: SyncValue(0, version: vMac),
            text: SyncValue("Follow up without outcome", version: vMac),
            owner: SyncValue("Vlad", version: vMac),
            assigneeID: SyncValue(nil, version: vMac),
            dueDay: SyncValue(nil, version: vMac),
            dueAt: SyncValue(nil, version: vMac),
            reminderAt: SyncValue(nil, version: vMac),
            done: SyncValue(false, version: vMac),
            completedAt: SyncValue(nil, version: vMac),
            isDeleted: SyncValue(false, version: vMac),
            updatedAt: now
        )
        f.libraryCloud.records["task:" + manualTaskID.uuidString] = .task(manualTask)

        // 5. Remote contextSettings["all"] and room-specific setting.
        f.libraryCloud.records["settings:all"] = .contextSettings(SyncedMeetingContextSettings(
            scopeKey: "all",
            scopeKind: .allMeetings,
            title: SyncValue("All", version: vMac),
            sameRoomTransition: SyncValue("separateSessions", version: vMac)
        ))
        f.libraryCloud.records["settings:room:rock.glowsoft.ru · daily"] = .contextSettings(SyncedMeetingContextSettings(
            scopeKey: "room:rock.glowsoft.ru · daily",
            scopeKind: .room,
            title: SyncValue("Daily", version: vMac),
            sameRoomTransition: SyncValue("continuousSession", version: vMac)
        ))

        await f.workspace.synchronizeNow()

        XCTAssertTrue(f.workspace.sessions.contains { $0.id == hist1 })
        XCTAssertTrue(f.workspace.sessions.contains { $0.id == hist2 })
        XCTAssertTrue(f.workspace.sessions.contains { $0.id == winID })
        XCTAssertFalse(f.workspace.sessions.contains { $0.id == loseID })
        XCTAssertFalse(f.workspace.sessions.contains { $0.id == deadID })
        XCTAssertEqual(f.workspace.tasks.first(where: { $0.id == manualTaskID })?.text, "Follow up without outcome")

        // Exercise task add/toggle/update paths (formerly latent exclusivity traps on replica).
        await f.workspace.addTask(sessionID: hist2, text: "New phone task", owner: "Vlad", dueDay: nil, reminderAt: nil)
        guard let added = f.workspace.tasks.first(where: { $0.text == "New phone task" }) else {
            return XCTFail("Expected added task")
        }
        await f.workspace.toggleTaskDone(added.id)
        if var updated = f.workspace.tasks.first(where: { $0.id == added.id }) {
            XCTAssertTrue(updated.done)
            updated.text = "Edited phone task"
            await f.workspace.updateTask(updated)
        }
        await f.workspace.synchronizeNow()

        guard case .task(let cloudTask)? = f.libraryCloud.records["task:" + added.id.uuidString] else {
            return XCTFail("Expected uploaded task in CloudKit mock")
        }
        XCTAssertEqual(cloudTask.text.value, "Edited phone task")
        XCTAssertTrue(cloudTask.done.value)
    }

    func testWorkspaceSyncBacksOffOnCloudKitRateLimitWithoutHammeringSchedulePass() async throws {
        let f = try await makeCoordinator()
        f.libraryCloud.connectError = NSError(
            domain: CKError.errorDomain,
            code: CKError.Code.requestRateLimited.rawValue,
            userInfo: [CKErrorRetryAfterKey: 25.0]
        )
        let libBefore = f.libraryCloud.connectCalls
        let schedBefore = f.scheduleCloud.connectCalls

        await f.workspace.synchronizeNow()

        XCTAssertEqual(f.libraryCloud.connectCalls, libBefore + 1)
        XCTAssertEqual(f.scheduleCloud.connectCalls, schedBefore, "Rate-limited library pass must short-circuit schedule pass")
        XCTAssertGreaterThan(f.workspace.cloudBackoffUntilForTesting.timeIntervalSinceNow, 15.0)

        // Immediate second call within backoff window must not hammer CloudKit again
        await f.workspace.synchronizeNow()
        XCTAssertEqual(f.libraryCloud.connectCalls, libBefore + 1)
        XCTAssertEqual(f.scheduleCloud.connectCalls, schedBefore)
    }

    private actor StaticCalendarReader: CalendarReading {
        let meetingsToReturn: [CalendarMeeting]
        init(meetings: [CalendarMeeting]) { self.meetingsToReturn = meetings }
        func access() -> CalendarAccess { .allowed }
        func requestAccess() -> Bool { true }
        func read(selected: Set<String>, now: Date, knownOrigins: Set<String>, aliases: [String: URL]) -> CalendarSnapshot {
            CalendarSnapshot(
                calendars: [MeetingCalendar(id: "cal-1", name: "Work", source: "iCloud")],
                meetings: meetingsToReturn
            )
        }
    }

    func testCalendarStoreDeduplicatesLocalAndRemoteOccurrencesWithDifferentExternalIDs() async throws {
        let now = Date()
        let start = now.addingTimeInterval(1800)
        let end = now.addingTimeInterval(3600)
        // Local discovery returns 404 so the synced binding supplies the invitation and engine.
        let urlA = URL(string: "https://unsupported.example.test/j1ds87")!
        let urlAWithPwd = URL(string: "https://unsupported.example.test/j1ds87?pwd=secret")!
        let urlB = URL(string: "https://unsupported.example.test/q01xx4")!

        let localMeeting = CalendarMeeting(
            id: "ios-ev-1",
            seriesID: "ios-series",
            calendarID: "cal-1",
            calendarTitle: "Work",
            title: "FW: рг.5 Утр. синк",
            start: start,
            end: end,
            links: [urlA],
            externalSeriesID: "ios-external-series-1"
        )

        let suite = "IOSWorkspaceSyncTests.CalendarDedup.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarMeetingStoreTests.Response.self]
        let detector = MeetingEngineDetector(serviceName: "fixture", session: URLSession(configuration: config))
        let reminders = CalendarReminderCoordinator(
            preferences: prefs,
            storage: CalendarReminderTests.Storage(),
            notifications: CalendarReminderTests.Notifications()
        )
        let calendar = CalendarMeetingStore(
            reader: StaticCalendarReader(meetings: [localMeeting]),
            detector: detector,
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            reminders: reminders,
            isMac: false
        )
        calendar.setEnabled(true)
        calendar.select("cal-1", included: true)
        calendar.refresh()
        for _ in 0..<40 where calendar.loading || calendar.meetings.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(calendar.meetings.count, 1)

        let vMac = SyncVersion(counter: 1, device: "mac-1")
        let matchingRemote = SyncedCalendarOccurrence(
            occurrenceKey: "mac-external-series-1|\(Int64(start.timeIntervalSince1970.rounded()))",
            seriesKey: "mac-external-series-1",
            title: "FW: рг.5 Утр. синк",
            calendarTitle: "Календарь",
            start: start,
            end: end,
            links: [urlA],
            invitation: urlAWithPwd,
            engine: .community,
            sourceDevices: ["mac-1": now],
            boundInvitation: SyncValue(urlAWithPwd, version: vMac),
            skipped: SyncValue(true, version: vMac),
            isDeleted: SyncValue(false, version: vMac),
            updatedAt: now
        )
        let distinctRemoteOnly = SyncedCalendarOccurrence(
            occurrenceKey: "mac-external-series-2|\(Int64(start.timeIntervalSince1970.rounded()))",
            seriesKey: "mac-external-series-2",
            title: "Infra daily [Cloud]",
            calendarTitle: "Календарь",
            start: start,
            end: end,
            links: [urlB],
            invitation: urlB,
            engine: .community,
            sourceDevices: ["mac-1": now],
            isDeleted: SyncValue(false, version: vMac),
            updatedAt: now
        )

        // Pass duplicate remote records as well as a cross-ID duplicate of the local event
        calendar.applyRemoteSchedule([matchingRemote, distinctRemoteOnly], localDeviceID: "ios-1")

        let syncedItems = calendar.meetings.filter { $0.title == "FW: рг.5 Утр. синк" }
        XCTAssertEqual(syncedItems.count, 1, "Same calendar meeting from Mac and iPhone must not duplicate")
        XCTAssertFalse(syncedItems[0].isRemoteSynced)
        XCTAssertEqual(syncedItems[0].invitation, urlAWithPwd)
        XCTAssertEqual(syncedItems[0].engine, .community)

        let remoteOnlyItems = calendar.meetings.filter { $0.title == "Infra daily [Cloud]" }
        XCTAssertEqual(remoteOnlyItems.count, 1)
        XCTAssertTrue(remoteOnlyItems[0].isRemoteSynced)
    }

    func testAutoSeedMeetingContactNameAndCanonicalProfileMerge() async throws {
        let suiteName = "IOSWorkspaceSyncTests.AutoSeedProfile.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs.set(true, forKey: "iCloudSync.workspace")
        prefs.set(true, forKey: "iCloudSync.shareCalendar")
        prefs.set("  Vitalii   Smirnov ", forKey: "savedDisplayName")

        let history = RoomHistoryStore(storage: RoomSyncCoordinatorTests.Storage())
        let roomSync = RoomSyncCoordinator(
            history: history,
            name: "Vitalii Smirnov",
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            transport: RoomSyncCoordinatorTests.Cloud()
        )
        roomSync.setEnabled(true)
        roomSync.setSyncWorkspace(true)

        let detector = MeetingEngineDetector(serviceName: "fixture", session: URLSession(configuration: .ephemeral))
        let reminders = CalendarReminderCoordinator(
            preferences: prefs,
            storage: CalendarReminderTests.Storage(),
            notifications: CalendarReminderTests.Notifications()
        )
        let calendar = CalendarMeetingStore(
            reader: DisabledCalendarReader(),
            detector: detector,
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            reminders: reminders
        )
        let store = IOSWorkspaceStore(root: temp.appendingPathComponent("AutoSeedDB", isDirectory: true))
        try await store.prepare()
        stores.append(store)

        let libraryCloud = MockZoneTransport<MeetingLibrarySyncRecord>()
        let transcriptCloud = MockZoneTransport<MeetingTranscriptSyncRecord>()
        let scheduleCloud = MockZoneTransport<MeetingScheduleSyncRecord>()
        let archiveStore = TranscriptArchiveStore(root: temp.appendingPathComponent("AutoSeedArchive", isDirectory: true), preferences: prefs)
        let ws = IOSWorkspaceCoordinator(
            store: store,
            calendar: calendar,
            syncPreferences: roomSync,
            preferences: prefs,
            outcomeWriter: MockOutcomeWriter(),
            archiveStore: archiveStore,
            libraryTransport: AnyCloudZoneTransport(libraryCloud),
            transcriptTransport: AnyCloudZoneTransport(transcriptCloud),
            scheduleTransport: AnyCloudZoneTransport(scheduleCloud),
            isNetworkOnline: { true },
            macGraceOverrideSeconds: 0.05,
            scheduleTaskNotification: { _ in },
            cancelTaskNotification: { _ in }
        )
        self.coordinator = ws
        ws.start()
        for _ in 0..<40 where ws.taskProfile.aliases.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(ws.taskProfile.profileID, "default")
        XCTAssertEqual(ws.taskProfile.aliases, ["Vitalii Smirnov"])

        // Remote user-configured Mac profile (non-default UUID, counter = 1) wins cleanly over iOS counter-0 seed.
        let macProfileID = UUID().uuidString
        let vMac = SyncVersion(counter: 1, device: "mac-1")
        let macProfile = SyncedTaskProfile(
            profileID: macProfileID,
            assigneeID: SyncValue("Vitalii", version: vMac),
            aliases: SyncValue(["Виталий Смирнов"], version: vMac)
        )
        libraryCloud.records["task-profile:" + macProfileID] = .taskProfile(macProfile)
        await ws.synchronizeNow()

        XCTAssertEqual(ws.taskProfile.profileID, macProfileID)
        XCTAssertEqual(ws.taskProfile.assigneeID, "Vitalii")
        XCTAssertEqual(ws.taskProfile.aliases, ["Виталий Смирнов"])
        let persisted = try await store.taskProfile()
        XCTAssertEqual(persisted.profileID, macProfileID)

        // Previously auto-seeded "Vitalii Smirnov" must not be re-added after remote/manual profile took effect.
        let reseededRemoved = await ws.seedTaskProfileWithMeetingName("VITALII SMIRNOV")
        XCTAssertFalse(reseededRemoved)
        XCTAssertEqual(ws.taskProfile.aliases, ["Виталий Смирнов"])

        // A brand new contact name appends without overwriting existing aliases.
        let seededNew = await ws.seedTaskProfileWithMeetingName("V. Smirnov")
        XCTAssertTrue(seededNew)
        XCTAssertEqual(ws.taskProfile.aliases, ["Виталий Смирнов", "V. Smirnov"])
    }

    private func localTask(sessionID: UUID, text: String = "Offline action") -> IOSMeetingTaskItem {
        IOSMeetingTaskItem(id: UUID(), sessionID: sessionID, outcomeID: UUID(), ordinal: 0,
            text: text, owner: "Vlad", assigneeID: nil, dueDay: nil, dueAt: nil,
            reminderAt: nil, done: false, completedAt: nil, updatedAt: Date())
    }

    func testLegacySQLiteOnlyTaskUploadsAfterRelaunch() async throws {
        let f = try await makeCoordinator()
        f.roomSync.setEnabled(false)
        await f.workspace.synchronizeNow() // Cancel/drain the old startup sync before relaunch.
        let task = localTask(sessionID: UUID())
        try await f.store.upsertTask(task)
        // Older versions left this task only in SQLite after an offline app exit.
        let reopened = f.reopenWorkspace()
        f.roomSync.setEnabled(true)
        await reopened.synchronizeNow()
        guard case .task(let uploaded)? = f.libraryCloud.records["task:" + task.id.uuidString] else {
            return XCTFail("SQLite-only task was never uploaded")
        }
        XCTAssertEqual(uploaded.text.value, task.text)
        XCTAssertNotNil(f.libraryCloud.records["session:" + task.sessionID.uuidString])
    }

    func testOfflineTaskEditsAndDeletionRemainDurableAcrossRelaunch() async throws {
        let f = try await makeCoordinator()
        f.roomSync.setEnabled(false)
        await f.workspace.synchronizeNow() // Cancel/drain the old startup sync before relaunch.
        let sid = UUID()
        await f.workspace.addTask(sessionID: sid, text: "Created offline", owner: "Vlad", dueDay: nil, reminderAt: nil)
        var task = try XCTUnwrap(f.workspace.tasks.first)
        task.text = "Edited offline"
        task.assigneeID = "confirmed-id"
        task.updatedAt = Date()
        let updated = await f.workspace.updateTask(task)
        XCTAssertTrue(updated)
        let reopened = f.reopenWorkspace()
        f.roomSync.setEnabled(true)
        await reopened.synchronizeNow()
        guard case .task(let uploaded)? = f.libraryCloud.records["task:" + task.id.uuidString] else {
            return XCTFail("Missing offline task")
        }
        XCTAssertEqual(uploaded.text.value, "Edited offline")
        XCTAssertEqual(uploaded.assigneeID.value, "confirmed-id")
        XCTAssertNotNil(f.libraryCloud.records["session:" + sid.uuidString], "Locally created tasks must publish their legacy parent session")
        f.roomSync.setEnabled(false)
        await reopened.synchronizeNow()
        await reopened.reloadFromStore()
        let deleted = await reopened.deleteTask(task.id)
        XCTAssertTrue(deleted)
        let afterDelete = f.reopenWorkspace()
        f.roomSync.setEnabled(true)
        await afterDelete.synchronizeNow()
        guard case .task(let tombstone)? = f.libraryCloud.records["task:" + task.id.uuidString] else {
            return XCTFail("Missing durable deletion")
        }
        XCTAssertTrue(tombstone.isDeleted.value)
        let remaining = try await f.store.allTasks()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testTaskOwnershipMatchesExplicitIdentityAndExactConfirmedAlias() {
        var task = localTask(sessionID: UUID())
        let profile = IOSTaskProfile(assigneeID: "me", aliases: ["Vlad Smirnov"])
        task.owner = "  VLAD   Smirnov "
        XCTAssertTrue(profile.owns(task))
        task.owner = "Vlad Smirnov Jr"
        XCTAssertFalse(profile.owns(task))
        task.owner = "Vlad Smirnov"
        task.assigneeID = "someone-else"
        XCTAssertFalse(profile.owns(task))
        task.assigneeID = "me"
        XCTAssertTrue(profile.owns(task))
    }


    func testLegacyPhoneProfileNameBecomesAliasButMacIdentityDoesNot() async throws {
        let f = try await makeCoordinator()
        f.roomSync.setEnabled(false)
        await f.workspace.synchronizeNow()
        await f.workspace.saveTaskProfile(IOSTaskProfile(assigneeID: "Vlad Primary", aliases: ["Vlad"]))
        try await f.workspace.persistReplicaCheckpoint()
        f.preferences.removeObject(forKey: "ios.workspace.taskProfileNameAliasMigrated")
        let reopened = f.reopenWorkspace()
        reopened.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while !f.preferences.bool(forKey: "ios.workspace.taskProfileNameAliasMigrated"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(reopened.taskProfile.aliases.contains("Vlad Primary"))
        XCTAssertEqual(reopened.taskProfile.assigneeID, "Vlad Primary")
        await reopened.synchronizeNow()

        f.roomSync.setEnabled(true)
        let v = SyncVersion(counter: 500, device: "mac")
        let remote = SyncedTaskProfile(profileID: reopened.taskProfile.profileID, assigneeID: SyncValue("opaque-identity", version: v),
            aliases: SyncValue(["Confirmed Mac Name"], version: v))
        f.libraryCloud.records[MeetingLibrarySyncRecord.taskProfile(remote).syncRecordID] = .taskProfile(remote)
        await reopened.synchronizeNow()
        try await reopened.persistReplicaCheckpoint()
        f.roomSync.setEnabled(false)
        await reopened.synchronizeNow()
        f.preferences.removeObject(forKey: "ios.workspace.taskProfileNameAliasMigrated")
        let imported = f.reopenWorkspace()
        imported.start()
        let remoteDeadline = ContinuousClock.now + .seconds(2)
        while !f.preferences.bool(forKey: "ios.workspace.taskProfileNameAliasMigrated"), ContinuousClock.now < remoteDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(imported.taskProfile.assigneeID, "opaque-identity")
        XCTAssertEqual(imported.taskProfile.aliases, ["Confirmed Mac Name"])
        await imported.synchronizeNow()
    }


    func testReceivedTaskBeforeParentDoesNotUploadPlaceholderSession() async throws {
        let f = try await makeCoordinator()
        let sid = UUID()
        let id = UUID()
        let v = SyncVersion(counter: 100, device: "mac")
        let task = SyncedMeetingTask(id: id, sessionID: sid, outcomeID: UUID(),
            ordinal: SyncValue(0, version: v), text: SyncValue("Mac action", version: v),
            owner: SyncValue("Vlad", version: v), assigneeID: SyncValue(nil, version: v),
            dueDay: SyncValue(nil, version: v), dueAt: SyncValue(nil, version: v),
            reminderAt: SyncValue(nil, version: v), done: SyncValue(false, version: v),
            completedAt: SyncValue(nil, version: v), isDeleted: SyncValue(false, version: v), updatedAt: Date())
        f.libraryCloud.records["task:" + id.uuidString] = .task(task)
        await f.workspace.synchronizeNow()
        await f.workspace.synchronizeNow()
        XCTAssertEqual(f.workspace.tasks.first?.id, id)
        XCTAssertNil(f.libraryCloud.records["session:" + sid.uuidString])
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        let parent = SyncedMeetingSession(id: sid, occurrenceKey: "mac-late-parent", title: SyncValue("Ongoing", version: v),
            hasTitleOverride: SyncValue(false, version: v), invitation: SyncValue(nil, version: v), roomIdentity: "",
            startedAt: start, endedAt: SyncValue(nil, version: v), timeZoneID: "UTC", state: SyncValue("active", version: v),
            isDeleted: SyncValue(false, version: v), createdAt: start, updatedAt: start)
        f.libraryCloud.records["session:" + sid.uuidString] = .session(parent)
        await f.workspace.synchronizeNow()
        let imported = try await f.store.session(sid)
        XCTAssertEqual(imported?.startedAt, start)
        XCTAssertEqual(imported?.state, "active")
        XCTAssertNil(imported?.endedAt)
        XCTAssertEqual(f.workspace.tasks.first?.id, id)
    }

    func testConflictingNoteMergeDoesNotDuplicateQuoteAndFinishPreservesRemoteActiveLeg() async throws {
        let f = try await makeCoordinator()
        let controllerID = UUID()
        let joinURL = try XCTUnwrap(URL(string: "https://meet.example.com/handoff-sync"))
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "Cross-Device Review",
            invitation: joinURL,
            roomIdentity: "meet.example.com · handoff-sync",
            calendarMeeting: nil
        )
        for _ in 0..<20 where f.workspace.sessions.first(where: { $0.id == sid }) == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        // Seed shared base note, then create concurrent conflicting edits on iOS and Mac.
        let baseNote = SyncedMeetingNote(
            sessionID: sid,
            noteID: UUID(),
            markdown: "Shared heading",
            version: SyncVersion(counter: 1, device: "mac-1"),
            updatedAt: Date(),
            isDeleted: SyncValue(false, version: SyncVersion(counter: 1, device: "mac-1"))
        )
        f.libraryCloud.records["note:" + sid.uuidString] = .note(baseNote)
        await f.workspace.synchronizeNow()

        f.workspace.updateNoteDraft("iOS conflicting line", for: sid)
        await f.workspace.flushNotesNow()

        let remoteConflict = SyncedMeetingNote(
            sessionID: sid,
            noteID: baseNote.noteID,
            markdown: "Mac conflicting line",
            version: SyncVersion(counter: 50, device: "mac-1"),
            parentSHA256: baseNote.sha256,
            updatedAt: Date().addingTimeInterval(5),
            isDeleted: SyncValue(false, version: SyncVersion(counter: 50, device: "mac-1"))
        )
        f.libraryCloud.records["note:" + sid.uuidString] = .note(remoteConflict)
        await f.workspace.synchronizeNow()

        let mergedMarkdown = try XCTUnwrap(f.workspace.notesBySession[sid]?.markdown)
        let quoteOccurrences = mergedMarkdown.components(separatedBy: "> Note from another device:").count - 1
        XCTAssertEqual(quoteOccurrences, 1, "Conflicting note merge must emit at most one remote quote block, got:\n\(mergedMarkdown)")

        // Context settings optional fields can be cleared cleanly back to empty.
        await f.workspace.saveContextSettings(
            scopeKey: "room:meet.example.com · handoff-sync",
            scopeKind: .room,
            title: "Cross-Device Review",
            sameRoomTransition: nil,
            about: "Initial context",
            matters: "Latency",
            never: "Fluff",
            people: ["Alice"]
        )
        await f.workspace.saveContextSettings(
            scopeKey: "room:meet.example.com · handoff-sync",
            scopeKind: .room,
            title: "Cross-Device Review",
            sameRoomTransition: nil,
            about: nil,
            matters: nil,
            never: nil,
            people: nil
        )
        let clearedSettings = f.workspace.contextSettings["room:meet.example.com · handoff-sync"]
        XCTAssertEqual(clearedSettings?.about?.value, "")
        XCTAssertEqual(clearedSettings?.matters?.value, "")
        XCTAssertEqual(clearedSettings?.never?.value, "")
        XCTAssertEqual(clearedSettings?.people?.value, [])

        // Simulate an active remote Mac leg and 205 live transcript events (2 chunks of 200).
        if var remoteActive = try await f.store.session(sid) {
            remoteActive.legs["mac-1"] = DeviceParticipationLeg(
                deviceID: "mac-1",
                deviceKind: .mac,
                joinedAt: remoteActive.startedAt,
                leftAt: nil,
                hasOutcomeWriter: true,
                updatedAt: Date()
            )
            try await f.store.upsertSession(remoteActive)
        }
        let events = (0..<205).map { idx in
            SyncedTranscriptEvent(
                id: "ev-\(idx)",
                kind: "transcript",
                occurredAt: Date().addingTimeInterval(Double(idx)),
                speaker: "Speaker",
                text: "Line \(idx)",
                deviceID: f.roomSync.deviceID
            )
        }
        f.workspace.recordLiveEvents(controllerID: controllerID, events: events, micIntervals: [])
        f.workspace.finishSession(controllerID: controllerID, endedAt: Date())
        for _ in 0..<40 where f.workspace.sessions.first(where: { $0.id == sid })?.legs[f.roomSync.deviceID]?.leftAt == nil {
            try await Task.sleep(for: .milliseconds(25))
        }

        let finished = try XCTUnwrap(f.workspace.sessions.first(where: { $0.id == sid }))
        XCTAssertEqual(finished.state, "active")
        XCTAssertNil(finished.endedAt, "Session endedAt must remain nil while another device leg is still active")
        XCTAssertEqual(finished.legs[f.roomSync.deviceID]?.transcriptChunkCount, 2)
    }

    func testVisibleHistorySessionsHidesEmptyAndNonMeaningfulMeetingsByDefault() async throws {
        let f = try await makeCoordinator(isOnline: { true })
        let now = Date()

        func makeSession(title: String, offset: TimeInterval) -> IOSMeetingSessionItem {
            let start = now.addingTimeInterval(offset)
            return IOSMeetingSessionItem(
                id: UUID(),
                occurrenceKey: "room:\(UUID().uuidString)",
                title: title,
                hasTitleOverride: false,
                invitation: URL(string: "https://meet.example.com/test-\(UUID().uuidString)"),
                roomIdentity: "https://meet.example.com/test",
                calendarSeriesID: nil,
                externalSeriesID: nil,
                startedAt: start,
                endedAt: start.addingTimeInterval(120),
                timeZoneID: "UTC",
                state: "ended",
                legs: [:],
                createdAt: start,
                updatedAt: start
            )
        }

        let emptySession = makeSession(title: "Empty test join", offset: -700)
        let trivialOutcomeSession = makeSession(title: "Mic check call", offset: -600)
        let testTranscriptSession = makeSession(title: "Audio check 1 2 3", offset: -500)
        let realSummarySession = makeSession(title: "Release sync", offset: -400)
        let notesOnlySession = makeSession(title: "1:1 notes", offset: -300)
        let tasksOnlySession = makeSession(title: "Task review", offset: -200)
        let substantiveTranscriptSession = makeSession(title: "Architecture chat", offset: -100)

        for session in [
            emptySession,
            trivialOutcomeSession,
            testTranscriptSession,
            realSummarySession,
            notesOnlySession,
            tasksOnlySession,
            substantiveTranscriptSession,
        ] {
            try await f.store.upsertSession(session)
        }

        try await f.store.saveOutcome(
            IOSMeetingOutcomeItem(
                outcomeID: UUID(),
                sessionID: trivialOutcomeSession.id,
                state: "ready",
                summary: "No meaningful discussion took place during this call.",
                decisions: [],
                openQuestions: [],
                summaryEdited: false,
                decisionsEdited: false,
                questionsEdited: false,
                coverageSeconds: 0,
                writerTier: 1,
                versions: [],
                reviewCandidates: [],
                updatedAt: now
            )
        )
        try await f.store.saveOutcome(
            IOSMeetingOutcomeItem(
                outcomeID: UUID(),
                sessionID: realSummarySession.id,
                state: "ready",
                summary: "Approved Q4 deployment rollout.",
                decisions: [],
                openQuestions: [],
                summaryEdited: false,
                decisionsEdited: false,
                questionsEdited: false,
                coverageSeconds: 60,
                writerTier: 1,
                versions: [],
                reviewCandidates: [],
                updatedAt: now
            )
        )
        _ = try await f.store.saveNote(sessionID: notesOnlySession.id, markdown: "- Follow up with QA")
        let taskOutcomeID = UUID()
        try await f.store.saveOutcome(
            IOSMeetingOutcomeItem(
                outcomeID: taskOutcomeID,
                sessionID: tasksOnlySession.id,
                state: "ready",
                summary: "",
                decisions: [],
                openQuestions: [],
                summaryEdited: false,
                decisionsEdited: false,
                questionsEdited: false,
                coverageSeconds: 30,
                writerTier: 1,
                versions: [],
                reviewCandidates: [],
                updatedAt: now
            )
        )
        try await f.store.upsertTask(
            IOSMeetingTaskItem(
                id: UUID(),
                sessionID: tasksOnlySession.id,
                outcomeID: taskOutcomeID,
                ordinal: 0,
                text: "Verify deployment checklist",
                owner: "Vlad",
                assigneeID: nil,
                dueDay: nil,
                dueAt: nil,
                reminderAt: nil,
                done: false,
                completedAt: nil,
                updatedAt: now
            )
        )

        let testChunk = SyncedTranscriptChunk(
            sessionID: testTranscriptSession.id,
            deviceID: "mac-1",
            chunkIndex: 0,
            sessionStartedAt: testTranscriptSession.startedAt,
            events: [
                SyncedTranscriptEvent(
                    id: "t-1",
                    kind: "transcript",
                    occurredAt: testTranscriptSession.startedAt,
                    speaker: "Vlad",
                    isOwn: true,
                    text: "test 1 2 3 hello mic",
                    deviceID: "mac-1"
                )
            ]
        )
        let realChunk = SyncedTranscriptChunk(
            sessionID: substantiveTranscriptSession.id,
            deviceID: "mac-1",
            chunkIndex: 0,
            sessionStartedAt: substantiveTranscriptSession.startedAt,
            events: [
                SyncedTranscriptEvent(
                    id: "t-2",
                    kind: "transcript",
                    occurredAt: substantiveTranscriptSession.startedAt,
                    speaker: "Vlad",
                    isOwn: true,
                    text: "Let's finalize the database migration schedule before Friday.",
                    deviceID: "mac-1"
                )
            ]
        )
        f.transcriptCloud.records[testChunk.id] = .chunk(testChunk)
        f.transcriptCloud.records[realChunk.id] = .chunk(realChunk)
        await f.workspace.reloadFromStore()
        await f.workspace.synchronizeNow()

        let filteredIDs = Set(f.workspace.visibleHistorySessions(includeEmpty: false).map(\.id))
        XCTAssertFalse(filteredIDs.contains(emptySession.id))
        XCTAssertFalse(filteredIDs.contains(trivialOutcomeSession.id))
        XCTAssertFalse(filteredIDs.contains(testTranscriptSession.id))
        XCTAssertTrue(filteredIDs.contains(realSummarySession.id))
        XCTAssertTrue(filteredIDs.contains(notesOnlySession.id))
        XCTAssertTrue(filteredIDs.contains(tasksOnlySession.id))
        XCTAssertTrue(filteredIDs.contains(substantiveTranscriptSession.id))

        let allIDs = Set(f.workspace.visibleHistorySessions(includeEmpty: true).map(\.id))
        XCTAssertEqual(allIDs.count, 7)
    }

    func testRussianMeetingResolvesRussianAndManualRegenerateReplacesEditedSummary() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.05)
        f.workspace.outcomeConfig = PortableOutcomeConfiguration(
            autoGenerateOnLeave: false,
            providerKind: .openAI,
            model: "gpt-4.1-mini"
        )
        f.workspace.setRemoteAIConsent(true)
        f.workspace.saveAPIKey("sk-test-token", for: .openAI)

        let controllerID = UUID()
        let url = URL(string: "https://meet.example.com/ru-regen")!
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "Weekly Sync",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.recordLiveEvents(
            controllerID: controllerID,
            events: [
                SyncedTranscriptEvent(
                    id: "ru-1",
                    kind: "transcript",
                    occurredAt: Date(),
                    speaker: "Виталий",
                    isOwn: true,
                    text: "Давайте перенесём релиз новой версии на следующую неделю и проверим сертификаты.",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        f.workspace.finishSession(controllerID: controllerID, endedAt: Date())

        await f.workspace.generateOutcomeNow(sessionID: sid)
        let recorded = await f.writer.languages()
        XCTAssertEqual(recorded, ["ru"])
        XCTAssertEqual(f.workspace.tasks.filter { $0.sessionID == sid }.map(\.text), ["Send follow-up notes"])

        await f.writer.setNextResult(
            PortableOutcomeResult(
                summary: "Intermediate English summary",
                decisions: ["Intermediate decision"],
                tasks: [
                    SyncedTaskSnapshot(
                        id: UUID(),
                        text: "Stale English review task",
                        owner: "Bob"
                    )
                ],
                openQuestions: []
            )
        )
        await f.workspace.generateOutcomeNow(sessionID: sid)
        XCTAssertEqual(
            f.workspace.outcomesBySession[sid]?.reviewCandidates.map(\.text),
            ["Stale English review task"]
        )

        await f.workspace.saveEditedOutcome(
            sessionID: sid,
            summary: "Manually edited English summary",
            decisions: ["Old English decision"],
            openQuestions: ["Old English question?"]
        )
        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.summaryEdited, true)

        await f.writer.setNextResult(
            PortableOutcomeResult(
                summary: "Обновлённый русский итог",
                decisions: ["Перенести релиз"],
                tasks: [
                    SyncedTaskSnapshot(
                        id: UUID(),
                        text: "Проверить сертификаты",
                        owner: "Виталий"
                    )
                ],
                openQuestions: ["Нужен ли хотфикс?"]
            )
        )
        await f.workspace.generateOutcomeNow(sessionID: sid)

        let regenerated = try XCTUnwrap(f.workspace.outcomesBySession[sid])
        XCTAssertEqual(regenerated.summary, "Обновлённый русский итог")
        XCTAssertEqual(regenerated.decisions, ["Перенести релиз"])
        XCTAssertEqual(regenerated.openQuestions, ["Нужен ли хотфикс?"])
        XCTAssertTrue(regenerated.summaryEdited)
        XCTAssertTrue(regenerated.versions.contains { $0.summary == "Manually edited English summary" })
        XCTAssertEqual(f.workspace.tasks.filter { $0.sessionID == sid }.map(\.text), ["Send follow-up notes"])
        XCTAssertEqual(regenerated.reviewCandidates.map(\.text), ["Проверить сертификаты"])

        await f.workspace.synchronizeNow()
        guard case .outcome(let synced)? = f.libraryCloud.records["outcome:" + sid.uuidString] else {
            return XCTFail("Expected synced outcome record in CloudKit zone")
        }
        XCTAssertEqual(synced.summary.value, "Обновлённый русский итог")
        XCTAssertTrue(synced.summaryEdited)
        XCTAssertTrue(synced.decisionsEdited)
        XCTAssertTrue(synced.questionsEdited)
    }

    func testLegacyReplicaMigratesToDigestsAndSidecarWithoutReuploadOrIdleRewrite() async throws {
        var f = try await makeCoordinator()
        f.workspace.outcomeConfig.autoGenerateOnLeave = false
        let url = try XCTUnwrap(URL(string: "https://rock.glowsoft.ru/jams/legacy-ios"))
        let controllerID = UUID()
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "iOS Legacy Sync",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.recordLiveEvents(
            controllerID: controllerID,
            events: [
                SyncedTranscriptEvent(
                    id: "ios-ev-1",
                    kind: "transcript",
                    occurredAt: Date(),
                    speaker: "Vlad",
                    isOwn: true,
                    text: "Testing iOS incremental sidecar persistence",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        f.workspace.finishSession(controllerID: controllerID, endedAt: Date())
        await f.workspace.synchronizeNow()
        try await f.workspace.persistReplicaCheckpoint()

        let replicaURL = temp.appendingPathComponent("DB/ios-workspace-sync-replica.json")
        let sidecarDir = temp.appendingPathComponent("DB/ios-workspace-sync-transcripts")
        let sidecarChunks = WorkspaceTranscriptChunkSidecar.loadChunks(from: sidecarDir)
        XCTAssertEqual(sidecarChunks.count, 1)

        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: replicaURL)) as? [String: Any])
        var docDict = try XCTUnwrap(raw["workspaceDoc"] as? [String: Any])
        docDict["transcriptChunks"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sidecarChunks))
        raw["workspaceDoc"] = docDict
        raw.removeValue(forKey: "acknowledgedLibraryDigests")
        raw.removeValue(forKey: "acknowledgedTranscriptDigests")
        raw.removeValue(forKey: "acknowledgedScheduleDigests")
        raw["acknowledgedLibrary"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.libraryCloud.records))
        raw["acknowledgedTranscripts"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.transcriptCloud.records))
        raw["acknowledgedSchedule"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.scheduleCloud.records))
        try JSONSerialization.data(withJSONObject: raw).write(to: replicaURL, options: .atomic)
        try? FileManager.default.removeItem(at: sidecarDir)

        f.libraryCloud.savedRecordIDs.removeAll()
        f.transcriptCloud.savedRecordIDs.removeAll()
        f.scheduleCloud.savedRecordIDs.removeAll()

        f.workspace = f.reopenWorkspace()
        await f.workspace.synchronizeNow()
        try await f.workspace.persistReplicaCheckpoint()

        XCTAssertTrue(f.libraryCloud.savedRecordIDs.isEmpty, "Migrated iOS library records must not re-upload")
        XCTAssertTrue(f.transcriptCloud.savedRecordIDs.isEmpty, "Migrated iOS transcript chunks must not re-upload")

        let migratedRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: replicaURL)) as? [String: Any])
        XCTAssertNil(migratedRaw["acknowledgedLibrary"])
        XCTAssertNil(migratedRaw["acknowledgedTranscripts"])
        let migratedDoc = try XCTUnwrap(migratedRaw["workspaceDoc"] as? [String: Any])
        XCTAssertEqual((migratedDoc["transcriptChunks"] as? [String: Any])?.isEmpty, true)
        XCTAssertEqual(WorkspaceTranscriptChunkSidecar.loadChunks(from: sidecarDir).count, 1)

        f.roomSync.setEnabled(false)
        let replicaInode = try FileManager.default.attributesOfItem(atPath: replicaURL.path)[.systemFileNumber] as? NSNumber
        let chunkID = try XCTUnwrap(sidecarChunks.keys.first)
        let chunkURL = WorkspaceTranscriptChunkSidecar.fileURL(for: chunkID, in: sidecarDir)
        let chunkInode = try FileManager.default.attributesOfItem(atPath: chunkURL.path)[.systemFileNumber] as? NSNumber

        await f.workspace.synchronizeNow()
        try await f.workspace.persistReplicaCheckpoint()

        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: replicaURL.path)[.systemFileNumber] as? NSNumber, replicaInode)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: chunkURL.path)[.systemFileNumber] as? NSNumber, chunkInode)
        XCTAssertEqual(f.workspace.sessions.first?.id, sid)
    }

    func testIOSTokenAndTranscriptUpdatesDoNotRewriteFullReplicaFile() async throws {
        let f = try await makeCoordinator()
        let cid = UUID()
        let url = try XCTUnwrap(URL(string: "https://meet.example.com/live"))
        _ = f.workspace.beginSession(
            controllerID: cid,
            requestedWorkspaceID: nil,
            title: "iOS Live Sync",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        await f.workspace.synchronizeNow()
        try await f.workspace.persistReplicaCheckpoint()

        let replicaURL = temp.appendingPathComponent("DB/ios-workspace-sync-replica.json")
        let cursorsURL = temp.appendingPathComponent("DB/ios-workspace-sync-cursors.json")
        let initialReplicaInode = try FileManager.default.attributesOfItem(atPath: replicaURL.path)[.systemFileNumber] as? NSNumber
        let initialCursorsInode = try FileManager.default.attributesOfItem(atPath: cursorsURL.path)[.systemFileNumber] as? NSNumber

        f.workspace.recordLiveEvents(
            controllerID: cid,
            events: [
                SyncedTranscriptEvent(
                    id: "ios-live-1",
                    kind: "transcript",
                    occurredAt: Date(),
                    speaker: "Vlad",
                    isOwn: true,
                    text: "Live line one",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        await f.workspace.synchronizeNow()
        try await f.workspace.persistReplicaCheckpoint()

        let replicaInodeAfterLine1 = try FileManager.default.attributesOfItem(atPath: replicaURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(replicaInodeAfterLine1, initialReplicaInode, "Live transcript chunk uploads must not rewrite ios-workspace-sync-replica.json")
        XCTAssertNotEqual(
            try FileManager.default.attributesOfItem(atPath: cursorsURL.path)[.systemFileNumber] as? NSNumber,
            initialCursorsInode
        )
    }

    func testIOSBackgroundSyncDefersDuringActiveMeetingAndFlushesAfterLeave() async throws {
        let f = try await makeCoordinator()
        await f.workspace.synchronizeNow()
        let baselineConnects = f.libraryCloud.connectCalls

        var inMeeting = true
        f.workspace.hasActiveMeeting = { inMeeting }
        f.workspace.scheduleSync(zones: [.library], delayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(
            f.libraryCloud.connectCalls,
            baselineConnects,
            "Background workspace sync must defer while in an active iOS meeting"
        )

        inMeeting = false
        f.workspace.noteActiveMeetingsChanged()
        let deadline = ContinuousClock.now + .seconds(3)
        while f.libraryCloud.connectCalls == baselineConnects && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(
            f.libraryCloud.connectCalls,
            baselineConnects,
            "Deferred iOS workspace sync should flush after leaving the meeting"
        )
    }

    func testFinishSessionDefersAutomaticSummaryAndSyncWhileAnotherMeetingIsActive() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.05)
        f.workspace.outcomeConfig = PortableOutcomeConfiguration(
            autoGenerateOnLeave: true,
            providerKind: .openAI,
            model: "gpt-4.1-mini"
        )
        f.workspace.setRemoteAIConsent(true)
        f.workspace.saveAPIKey("sk-test-token", for: .openAI)
        await f.workspace.synchronizeNow()

        var inMeeting = true
        f.workspace.hasActiveMeeting = { inMeeting }

        let cid = UUID()
        let url = try XCTUnwrap(URL(string: "https://meet.example.com/deferred-summary"))
        let sid = f.workspace.beginSession(
            controllerID: cid,
            requestedWorkspaceID: nil,
            title: "First Call",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.recordLiveEvents(
            controllerID: cid,
            events: [
                SyncedTranscriptEvent(
                    id: "ev-1",
                    kind: "transcript",
                    occurredAt: Date(),
                    speaker: "Alice",
                    isOwn: false,
                    text: "Let's ship the reconnect fix today",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )

        let baselineConnects = f.libraryCloud.connectCalls
        f.workspace.finishSession(controllerID: cid, endedAt: Date())
        try await Task.sleep(for: .milliseconds(350))

        XCTAssertNil(f.workspace.outcomesBySession[sid], "Automatic post-leave summary must defer while another meeting is active")
        XCTAssertEqual(f.libraryCloud.connectCalls, baselineConnects, "Post-leave CloudKit sync must defer while another meeting is active")

        inMeeting = false
        f.workspace.noteActiveMeetingsChanged()
        let deadline = ContinuousClock.now + .seconds(4)
        while (f.workspace.outcomesBySession[sid]?.state != "ready" || f.libraryCloud.connectCalls <= baselineConnects)
            && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(f.workspace.outcomesBySession[sid]?.state, "ready", "Deferred automatic summary should run once active meetings end")
        XCTAssertGreaterThan(f.libraryCloud.connectCalls, baselineConnects)
    }

    func testClearCloudDataCancelsInFlightSyncTaskWithoutDeadlock() async throws {
        let f = try await makeCoordinator()
        let connectStarted = expectation(description: "sync entered connect")
        let connectCancelled = expectation(description: "in-flight sync cancelled by clearCloudData")
        var didSignalStart = false
        f.libraryCloud.onConnect = {
            if !didSignalStart {
                didSignalStart = true
                connectStarted.fulfill()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    connectCancelled.fulfill()
                    throw CancellationError()
                }
            }
        }

        let syncTask = Task { @MainActor in
            await f.workspace.synchronizeNow(userInitiated: true)
        }
        await fulfillment(of: [connectStarted], timeout: 2.0)

        let started = ContinuousClock.now
        try await f.workspace.clearCloudData()
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        await fulfillment(of: [connectCancelled], timeout: 2.0)
        await syncTask.value
        XCTAssertNil(f.workspace.syncError)
        XCTAssertEqual(f.scheduleCloud.fetchCalls, 0)
    }

    func testLocalCalendarCancellationRemovesSyncedMeetingImmediatelyOffline() async throws {
        let suiteName = "IOSWorkspaceSyncTests.LocalCancel.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs.set(true, forKey: "iCloudSync.workspace")
        prefs.set(true, forKey: "iCloudSync.shareCalendar")
        prefs.set(true, forKey: "calendarMeetings.enabled")
        prefs.set(["work"], forKey: "calendarMeetings.selected")

        let now = Date()
        let start = now.addingTimeInterval(600)
        let end = now.addingTimeInterval(3600)
        let roomURL = try XCTUnwrap(URL(string: "https://salutejazz.ru/calls/v93hki?psw=secret"))
        let meeting = CalendarMeeting(
            id: "ev-local-cancel",
            seriesID: "ser-local-cancel",
            calendarID: "work",
            calendarTitle: "Work",
            title: "Синк ТБ и РМО",
            start: start,
            end: end,
            links: [roomURL],
            externalSeriesID: "ext-ios-cancel"
        )

        final actor MutableCalendarReader: CalendarReading {
            var events: [CalendarMeeting]
            init(events: [CalendarMeeting]) { self.events = events }
            func setEvents(_ next: [CalendarMeeting]) { events = next }
            func access() -> CalendarAccess { .allowed }
            func requestAccess() -> Bool { true }
            func read(selected: Set<String>, now: Date, knownOrigins: Set<String>, aliases: [String: URL]) -> CalendarSnapshot {
                .init(calendars: [MeetingCalendar(id: "work", name: "Work", source: "Exchange")], meetings: events)
            }
        }

        let reader = MutableCalendarReader(events: [meeting])
        let history = RoomHistoryStore(storage: RoomSyncCoordinatorTests.Storage())
        let roomSync = RoomSyncCoordinator(
            history: history,
            name: "Vlad",
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            transport: RoomSyncCoordinatorTests.Cloud()
        )
        roomSync.setEnabled(true)
        roomSync.setSyncWorkspace(true)
        roomSync.setShareCalendar(true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CalendarMeetingStoreTests.Response.self]
        let detector = MeetingEngineDetector(serviceName: "fixture", session: URLSession(configuration: config))
        let reminders = CalendarReminderCoordinator(
            preferences: prefs,
            storage: CalendarReminderTests.Storage(),
            notifications: CalendarReminderTests.Notifications()
        )
        let calendar = CalendarMeetingStore(
            reader: reader,
            detector: detector,
            preferences: prefs,
            storage: RoomSyncCoordinatorTests.Storage(),
            reminders: reminders
        )
        calendar.knownEngine = { _ in .guest }

        let store = IOSWorkspaceStore(root: temp.appendingPathComponent("LocalCancelDB", isDirectory: true))
        try await store.prepare()
        stores.append(store)

        let scheduleCloud = MockZoneTransport<MeetingScheduleSyncRecord>()
        let ws = IOSWorkspaceCoordinator(
            store: store,
            calendar: calendar,
            syncPreferences: roomSync,
            preferences: prefs,
            outcomeWriter: MockOutcomeWriter(),
            archiveStore: TranscriptArchiveStore(root: temp.appendingPathComponent("LocalCancelArchive", isDirectory: true), preferences: prefs),
            libraryTransport: AnyCloudZoneTransport(MockZoneTransport<MeetingLibrarySyncRecord>()),
            transcriptTransport: AnyCloudZoneTransport(MockZoneTransport<MeetingTranscriptSyncRecord>()),
            scheduleTransport: AnyCloudZoneTransport(scheduleCloud),
            isNetworkOnline: { true },
            macGraceOverrideSeconds: 0.05,
            scheduleTaskNotification: { _ in },
            cancelTaskNotification: { _ in }
        )
        self.coordinator = ws
        ws.start()
        try await Task.sleep(for: .milliseconds(60))

        // Seed Mac as another sourceDevice in CloudKit and sync initial state.
        let macOcc = SyncedCalendarOccurrence(
            occurrenceKey: meeting.occurrenceSyncKey,
            seriesKey: "ext-ios-cancel",
            title: meeting.title,
            calendarTitle: "Work",
            start: start,
            end: end,
            links: [roomURL],
            invitation: roomURL,
            engine: .guest,
            sourceDevices: ["mac-peer": now],
            sourceDeviceStates: ["mac-peer": SyncValue(true, version: SyncVersion(counter: 1, device: "mac-peer"))],
            isDeleted: SyncValue(false, version: SyncVersion(counter: 1, device: "mac-peer")),
            updatedAt: now
        )
        scheduleCloud.records["cal:" + meeting.occurrenceSyncKey] = .occurrence(macOcc)

        calendar.refresh()
        for _ in 0..<100 where calendar.loading { try await Task.sleep(for: .milliseconds(10)) }
        await ws.synchronizeNow()
        XCTAssertEqual(calendar.meetings.map(\.title), ["Синк ТБ и РМО"])

        // Now cancel locally while CloudKit sync is blocked / offline (active meeting).
        ws.hasActiveMeeting = { true }
        await reader.setEvents([])
        calendar.refresh()
        for _ in 0..<100 where calendar.loading { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertTrue(calendar.meetings.isEmpty, "Cancelled local meeting must vanish immediately without being resurrected as isRemoteSynced")
        XCTAssertTrue(calendar.syncedRemoteMeetings.isEmpty)
    }

    func testInitialSyncOffloadsDigestsAndSkipsRedundantReuploadOnSecondPass() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.05)
        f.workspace.outcomeConfig.autoGenerateOnLeave = false
        let controllerID = UUID()
        let now = Date()
        let url = URL(string: "https://meet.example.com/offload-digest")!
        let sid = f.workspace.beginSession(
            controllerID: controllerID,
            requestedWorkspaceID: nil,
            title: "Digest Offload Check",
            invitation: url,
            roomIdentity: url.absoluteString,
            calendarMeeting: nil
        )
        _ = try await f.store.saveNote(sessionID: sid, markdown: "Prepared agenda notes")
        f.workspace.recordLiveEvents(
            controllerID: controllerID,
            events: [
                SyncedTranscriptEvent(
                    id: "evt-offload-1",
                    kind: "transcript",
                    occurredAt: now,
                    speaker: "Vlad",
                    isOwn: true,
                    text: "Verified non-blocking sync digest computation.",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        f.workspace.finishSession(controllerID: controllerID, endedAt: now.addingTimeInterval(60))
        try await Task.sleep(for: .milliseconds(80))

        await f.workspace.synchronizeNow()
        XCTAssertTrue(f.workspace.hasCompletedInitialStartup)
        let firstLibrarySaves = f.libraryCloud.savedRecordIDs.count
        let firstTranscriptSaves = f.transcriptCloud.savedRecordIDs.count
        XCTAssertGreaterThan(firstLibrarySaves, 0)
        XCTAssertGreaterThan(firstTranscriptSaves, 0)
        XCTAssertEqual(f.workspace.archiveStats.archivedCount, 1)

        f.libraryCloud.savedRecordIDs.removeAll()
        f.transcriptCloud.savedRecordIDs.removeAll()
        await f.workspace.synchronizeNow()
        XCTAssertTrue(f.libraryCloud.savedRecordIDs.isEmpty, "Unchanged library records must not re-upload after off-main digest computation")
        XCTAssertTrue(f.transcriptCloud.savedRecordIDs.isEmpty, "Unchanged transcript chunks must not re-upload after off-main digest computation")
    }

    func testVisibleHistorySessionsUsesLazyMeaningfulnessAndCachesAcrossCalls() async throws {
        let f = try await makeCoordinator(isOnline: { true }, graceOverride: 0.05)
        f.workspace.outcomeConfig.autoGenerateOnLeave = false
        let now = Date()

        // 1. Empty session: hidden by default, shown with includeEmpty: true.
        let emptyCID = UUID()
        let emptyURL = URL(string: "https://meet.example.com/empty-room")!
        let emptySID = f.workspace.beginSession(
            controllerID: emptyCID,
            requestedWorkspaceID: nil,
            title: "Empty Session",
            invitation: emptyURL,
            roomIdentity: emptyURL.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.finishSession(controllerID: emptyCID, endedAt: now.addingTimeInterval(15))
        try await Task.sleep(for: .milliseconds(60))

        // 2. Filler-only session ("test hello 1 2 3"): hidden by default.
        let fillerCID = UUID()
        let fillerURL = URL(string: "https://meet.example.com/filler-room")!
        let fillerSID = f.workspace.beginSession(
            controllerID: fillerCID,
            requestedWorkspaceID: nil,
            title: "Mic Check",
            invitation: fillerURL,
            roomIdentity: fillerURL.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.recordLiveEvents(
            controllerID: fillerCID,
            events: [
                SyncedTranscriptEvent(
                    id: "filler-1",
                    kind: "transcript",
                    occurredAt: now,
                    speaker: "Vlad",
                    isOwn: true,
                    text: "test hello 1 2 3",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        f.workspace.finishSession(controllerID: fillerCID, endedAt: now.addingTimeInterval(20))
        try await Task.sleep(for: .milliseconds(60))

        // 3. Substantive transcript session: visible by default.
        let liveCID = UUID()
        let liveURL = URL(string: "https://meet.example.com/substantive-room")!
        let liveSID = f.workspace.beginSession(
            controllerID: liveCID,
            requestedWorkspaceID: nil,
            title: "Architecture Review",
            invitation: liveURL,
            roomIdentity: liveURL.absoluteString,
            calendarMeeting: nil
        )
        f.workspace.recordLiveEvents(
            controllerID: liveCID,
            events: [
                SyncedTranscriptEvent(
                    id: "sub-1",
                    kind: "transcript",
                    occurredAt: now,
                    speaker: "Vlad",
                    isOwn: true,
                    text: "Let us cache derived history sessions and remove synchronous Markdown parsing.",
                    deviceID: f.roomSync.deviceID
                )
            ],
            micIntervals: []
        )
        f.workspace.finishSession(controllerID: liveCID, endedAt: now.addingTimeInterval(40))
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(Set(f.workspace.visibleHistorySessions(includeEmpty: true).map(\.id)), [emptySID, fillerSID, liveSID])
        XCTAssertEqual(f.workspace.visibleHistorySessions(includeEmpty: false).map(\.id), [liveSID])
        // Repeated read hits cache cleanly with identical results.
        XCTAssertEqual(f.workspace.visibleHistorySessions(includeEmpty: false).map(\.id), [liveSID])

        // Adding a task to emptySID immediately invalidates DerivedHistoryCache and updates openTaskCountsBySession.
        let added = await f.workspace.addTask(sessionID: emptySID, text: "Follow up on agenda", owner: "Vlad", dueDay: nil, reminderAt: nil)
        let createdTask = try XCTUnwrap(added?.item)
        XCTAssertEqual(Set(f.workspace.visibleHistorySessions(includeEmpty: false).map(\.id)), [emptySID, liveSID])
        XCTAssertEqual(f.workspace.openTaskCountsBySession[emptySID], 1)

        await f.workspace.toggleTaskDone(createdTask.id)
        XCTAssertNil(f.workspace.openTaskCountsBySession[emptySID])

        // Retained 30-day cloud sync + chunk present => not aged out / local-only; retention off => local-only.
        let retainedLocalOnly = await f.workspace.hasLocalOnlyTranscript(sessionID: liveSID)
        XCTAssertFalse(retainedLocalOnly)
        f.roomSync.setTranscriptRetention(.off)
        let offLocalOnly = await f.workspace.hasLocalOnlyTranscript(sessionID: liveSID)
        XCTAssertTrue(offLocalOnly)
    }
}
