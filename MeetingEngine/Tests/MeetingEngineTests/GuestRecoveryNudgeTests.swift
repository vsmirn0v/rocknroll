import ConferenceCore
import Foundation
import LiveKitWebRTC
import XCTest
@testable import MeetingEngine

@MainActor
private final class MockRecoverySessionEngine: GuestSessionEngine {
    var sessionID: String?
    var discoveredServerURL: URL?
    var onFailure: ((Error) -> Void)?
    var onForcedMute: ((Bool) -> Void)?
    var lobbyState = GuestLobbyState()
    var onLobbyChange: ((GuestLobbyState) -> Void)?

    private let onJoin: @MainActor (Int, Bool, URL?) async throws -> (sessionID: String?, serverURL: URL?)
    private let attemptIndex: Int

    init(
        attemptIndex: Int,
        onJoin: @escaping @MainActor (Int, Bool, URL?) async throws -> (sessionID: String?, serverURL: URL?)
    ) {
        self.attemptIndex = attemptIndex
        self.onJoin = onJoin
    }

    func join(_ invitation: GuestInvitation, sessionID: String?) async throws {
        try await join(invitation, sessionID: sessionID, isRecovery: false, cachedServerURL: nil)
    }

    func join(_ invitation: GuestInvitation, sessionID: String?, isRecovery: Bool, cachedServerURL: URL?) async throws {
        let result = try await onJoin(attemptIndex, isRecovery, cachedServerURL)
        self.sessionID = result.sessionID ?? sessionID
        self.discoveredServerURL = result.serverURL
    }

    func publishPattern(codec: String, camera: Bool, audioMuted: Bool, videoMuted: Bool) async throws {}
    func mute(_ muted: Bool, video: Bool) async throws {}
    func setLocalMuteIntent(_ muted: Bool, video: Bool) {}
    func suppressOutgoingMedia() {}
    func leave(sendLeave: Bool) async -> Bool { true }
    func interruptTransportForTesting() async {}
}

@MainActor
private final class MockNudgeAdapter: MeetingProviderAdapter {
    let kind: MeetingEngineKind = .guest
    let recoveryExecutor: RecoveryExecutorKind = .guestSession
    let capabilities = MeetingSessionCapabilities(
        supportsChatRead: false,
        supportsChatSend: false,
        supportsChatHistory: false,
        supportsApprovedChatCorrelation: false,
        supportsReactions: false,
        supportsProviderTranscript: false,
        supportsLocalTranscription: false,
        supportsVoiceReply: false,
        supportsAutonomousParticipation: false,
        supportsParticipantVolume: false,
        supportsScreenOnlyVideo: false,
        supportsIndependentCameraAndShare: false,
        supportsScreenShareVP9: false
    )
    var connectionIdentity: MeetingConnectionIdentity?
    var snapshot = NativeDesktopExternalSnapshot()
    var sessionSnapshot = MeetingSessionSnapshot()
    var incomingVideo: [NativeDesktopExternalVideo] = []
    var factory: LKRTCPeerConnectionFactory?
    var privateAudioLevel: Float?
    var ownershipDiagnostics: [String: Any] { [:] }
    var microphoneTrackProbe: GuestMicrophoneTrackProbe?
    var microphoneStartupMilliseconds: [String: Double] { [:] }
    var microphoneReadinessPolicy: (() -> Bool)?
    var onState: ((NativeDesktopExternalSnapshot) -> Void)?
    var onSessionSnapshot: ((MeetingSessionSnapshot) -> Void)?
    var onVideo: (([NativeDesktopExternalVideo]) -> Void)?
    var onLocalCamera: ((LKRTCVideoTrack?) -> Void)?
    var onTitle: ((String) -> Void)?
    var onFeatures: ((GuestMeetingSnapshot) -> Void)?
    var onCapturedMessages: (([GuestMeetingMessage], Bool) -> Void)?
    var onFeatureError: ((Error) -> Void)?

    private(set) var nudgeCount = 0

    func connect(invitation: URL, name: String, quiet: Bool, sessionID: MeetingSessionID) async throws {}
    func reconnect() async throws {}
    func nudgeRecovery() { nudgeCount += 1 }
    func leave() async -> Bool { true }
    func setMicrophone(_ enabled: Bool) async throws {}
    func setCamera(_ enabled: Bool) async throws {}
    func setPlayout(_ enabled: Bool) async throws {}
    func setPlayoutVolume(_ volume: Double) async {}
    func setParticipantVolume(_ volume: Double, participantID: String) async {}
    func setAudioProfile(_ profile: GuestAudioProfile) async throws {}
    func configureConcurrentAudio(_ concurrent: Bool) {}
    func setPhysicalInputPermitted(_ permitted: Bool, keepDeviceWarm: Bool) async -> Bool { true }
    func prewarmInput() async -> Bool { true }
    func prepareMutedCaptureForAccessories() async throws {}
    func setMicrophoneReadinessForRecovery(_ enabled: Bool) {}
    func setScreenTrack(_ track: LKRTCVideoTrack?) async throws {}
    func startScreenShare(_ request: MeetingScreenShareRequest) async throws {}
    func updateScreenShareProfile(_ profile: GuestVideoProfile) throws {}
    func stopScreenShare() async throws {}
    func screenEncodingEvidence() async -> MeetingScreenShareEncodingEvidence? { nil }
    func setVideoDemand(_ demand: MeetingVideoDemand) async throws {}
    func cameraCaptureDevice() async -> AVCaptureDevice? { nil }
    func startPrivateAudioCheck() async throws {}
    func stopPrivateAudioCheck() async throws {}
    func setLocalAudioSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) {}
    func setTranscriptionAudioHandler(_ handler: (([MeetingAudioSource]) -> Void)?) {}
    func setTranscriptionOutput(_ keep: Bool) async -> Bool { false }
    func setTranscriptionRequested(_ requested: Bool) {}
    func setMicrophoneGate(open: Bool) async -> Bool { false }
    func playVoiceReply(_ buffer: AVAudioPCMBuffer) async -> Bool { false }
    func selectedCameraDeviceIDForTesting() async -> String? { nil }
    func outboundVideoStatisticsForTesting(screenOnly: Bool) async -> [[String: Any]] { [] }
    var hasDesiredMediaIntent: Bool { false }
    var desiredMediaIntent: (microphoneOn: Bool, cameraOn: Bool)? { nil }
    var appliedMediaIntent: (microphoneOn: Bool, cameraOn: Bool, playoutOn: Bool?) { (false, false, nil) }
    var mediaPermissions: (canShareMicrophone: Bool, canShareCamera: Bool) { (false, false) }
    func prepareLocalMuteIntent(audioMuted: Bool?, videoMuted: Bool?) {}
    func suppressOutgoingMedia() {}
    func activateCompanionMicrophone() async throws {}
    func setCompanionMute(_ muted: Bool, video: Bool) async throws {}
    func companionDiagnosticsSnapshot(includeStatistics: Bool) async -> MeetingCompanionDiagnosticsSnapshot {
        MeetingCompanionDiagnosticsSnapshot(receivedAudioSamples: 0)
    }
}

@MainActor
final class GuestRecoveryNudgeTests: XCTestCase {
    private func makeInvitation() throws -> GuestInvitation {
        try GuestInvitation.parse("https://jazz.example.com/room-recovery")
    }

    private func waitForReconnect(_ session: GuestSession, targetCount: UInt64 = 2, timeout: TimeInterval = 2.0) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let failure = session.failure { throw failure }
            if session.state == .connected && session.connectionCount >= targetCount { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for GuestSession to reconnect (state=\(session.state), connectionCount=\(session.connectionCount))")
    }

    func testChecklistViableUDPPairRequiresNominatedPair() {
        let base: [[String: Any]] = [
            ["id": "local-udp-relay", "type": "local-candidate", "candidateType": "relay", "protocol": "udp", "relayProtocol": "udp"]
        ]
        let unnominated = base + [
            ["id": "p1", "type": "candidate-pair", "state": "succeeded", "nominated": false, "writable": true, "responsesReceived": 9, "localCandidateId": "local-udp-relay"]
        ]
        XCTAssertFalse(GuestPeer.checklistHasViableUDPPair(unnominated))

        let missingNominated = base + [
            ["id": "p1", "type": "candidate-pair", "state": "succeeded", "writable": true, "responsesReceived": 9, "localCandidateId": "local-udp-relay"]
        ]
        XCTAssertFalse(GuestPeer.checklistHasViableUDPPair(missingNominated))

        let nominated = base + [
            ["id": "p1", "type": "candidate-pair", "state": "succeeded", "nominated": true, "writable": true, "responsesReceived": 9, "localCandidateId": "local-udp-relay"]
        ]
        XCTAssertTrue(GuestPeer.checklistHasViableUDPPair(nominated))
    }

    func testNudgeRecoveryWakesBackoffSleepImmediately() async throws {
        let invitation = try makeInvitation()
        let cachedURL = URL(string: "https://server-1.example.com")!
        var engines: [MockRecoverySessionEngine] = []
        var attempt = 0
        var sleepEntered = false

        let session = GuestSession(
            makeAttempt: {
                attempt += 1
                let idx = attempt
                let engine = MockRecoverySessionEngine(attemptIndex: idx) { _, _, _ in
                    return ("sess-1", cachedURL)
                }
                engines.append(engine)
                return engine
            },
            sleep: { _ in
                sleepEntered = true
                // Long backoff sleep until cancelled by nudgeRecovery().
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
        )

        try await session.connect(invitation, publish: false, codec: "h264", camera: false)
        XCTAssertEqual(session.state, .connected)
        XCTAssertEqual(session.connectionCount, 1)

        // Failure on attempt 1 enters backoff sleep; nudgeRecovery() wakes it immediately for attempt 2.
        engines[0].onFailure?(GuestTransportError.networkFailure)

        let deadline = Date().addingTimeInterval(2.0)
        while !sleepEntered && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(sleepEntered)
        XCTAssertEqual(session.state, .recovering)

        let nudgedAt = ProcessInfo.processInfo.systemUptime
        session.nudgeRecovery()
        try await waitForReconnect(session)
        let elapsed = ProcessInfo.processInfo.systemUptime - nudgedAt

        XCTAssertEqual(session.state, .connected)
        XCTAssertEqual(session.connectionCount, 2)
        XCTAssertLessThan(elapsed, 1.0)
        _ = await session.leave()
    }

    func testNudgeRecoveryCancelsStalledJoinClearsCachedURLAndPreservesRetryCount() async throws {
        let invitation = try makeInvitation()
        let cachedURL = URL(string: "https://stale-edge.example.com")!
        var engines: [MockRecoverySessionEngine] = []
        var attempt = 0
        var secondAttemptJoined = false
        var observedCachedURLs: [Int: URL?] = [:]

        let session = GuestSession(
            makeAttempt: {
                attempt += 1
                let idx = attempt
                let engine = MockRecoverySessionEngine(attemptIndex: idx) { currentAttempt, _, passedCachedURL in
                    observedCachedURLs[currentAttempt] = passedCachedURL
                    if currentAttempt == 2 {
                        secondAttemptJoined = true
                        // Simulate a stalled background HTTP/WS join until cancelled.
                        try await Task.sleep(nanoseconds: 30_000_000_000)
                    }
                    return ("sess-1", cachedURL)
                }
                engines.append(engine)
                return engine
            },
            sleep: { _ in },
            joinNudgeMinAge: 0
        )

        try await session.connect(invitation, publish: false, codec: "h264", camera: false)
        XCTAssertEqual(session.state, .connected)

        engines[0].onFailure?(GuestTransportError.timedOut)

        let deadline = Date().addingTimeInterval(2.0)
        while !secondAttemptJoined && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(secondAttemptJoined)
        XCTAssertEqual(session.state, .recovering)
        XCTAssertEqual(session.recoveryAttempts, 1)
        XCTAssertEqual(observedCachedURLs[2] ?? nil, cachedURL)

        session.nudgeRecovery()
        try await waitForReconnect(session)

        XCTAssertEqual(session.state, .connected)
        XCTAssertEqual(session.connectionCount, 2)
        // Nudging a stalled join must not burn another retry, and must clear cachedServerURL.
        XCTAssertEqual(session.recoveryAttempts, 1)
        XCTAssertEqual(observedCachedURLs[3] ?? URL(string: "https://unexpected.invalid"), nil)
        _ = await session.leave()
    }

    func testRecoveryClearsDiscoveredServerURLAfterURLErrorTimedOut() async throws {
        let invitation = try makeInvitation()
        let cachedURL = URL(string: "https://edge-a.example.com")!
        var engines: [MockRecoverySessionEngine] = []
        var attempt = 0
        var observedCachedURLs: [Int: URL?] = [:]

        let session = GuestSession(
            makeAttempt: {
                attempt += 1
                let idx = attempt
                let engine = MockRecoverySessionEngine(attemptIndex: idx) { currentAttempt, _, passedCachedURL in
                    observedCachedURLs[currentAttempt] = passedCachedURL
                    if currentAttempt == 2 {
                        throw URLError(.timedOut)
                    }
                    return ("sess-1", cachedURL)
                }
                engines.append(engine)
                return engine
            },
            sleep: { _ in }
        )

        try await session.connect(invitation, publish: false, codec: "h264", camera: false)
        engines[0].onFailure?(GuestTransportError.networkFailure)
        try await waitForReconnect(session)

        XCTAssertEqual(observedCachedURLs[2] ?? nil, cachedURL)
        XCTAssertEqual(observedCachedURLs[3] ?? URL(string: "https://unexpected.invalid"), nil)
        _ = await session.leave()
    }

    func testNativeAdapterRecoverySupervisorNudgeWakesBackoffImmediately() async throws {
        let supervisor = NativeAdapterRecoverySupervisor(maximumRetries: 3)
        var restarted = false
        var closed = false

        // Trigger retry #1 (0.5s), then retry #2 (1.0s) and nudge retry #2 or test directly on retry #1.
        // We can verify nudge wakes retry #1 immediately (< 0.25s instead of 0.5s).
        let started = ProcessInfo.processInfo.systemUptime
        supervisor.scheduleRecovery(
            error: URLError(.timedOut),
            shouldIgnore: { false },
            onInterrupt: { _ in },
            closeConnections: {
                closed = true
                return true
            },
            restart: { _ in
                restarted = true
            },
            onTerminalFailure: { _ in },
            onRetryFailure: { _, _ in }
        )

        let deadline = Date().addingTimeInterval(1.0)
        while !closed && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(closed)
        // Yield once so supervisor enters backoffSleepTask.
        try await Task.sleep(nanoseconds: 10_000_000)

        supervisor.nudgeRecovery()

        let restartDeadline = Date().addingTimeInterval(1.0)
        while !restarted && Date() < restartDeadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertTrue(restarted)
        XCTAssertLessThan(elapsed, 0.35)
    }

    func testUniversalMeetingEngineNudgeActiveRecoveriesForwardsToActiveSessions() throws {
        let engine = UniversalMeetingEngine(sharedAudio: nil)
        let destination = try JoinDestination.verified(URL(string: "https://jazz.example.com/room-nudge")!, engine: .guest)
        let adapter = MockNudgeAdapter()
        let session = engine.makeSession(destination: destination, adapter: adapter)

        engine.nudgeActiveRecoveries()
        XCTAssertEqual(adapter.nudgeCount, 1)

        withExtendedLifetime(session) {}
    }
}
