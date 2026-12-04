import AVFoundation
import ConferenceCore
import Foundation
import LiveKitWebRTC

@MainActor final class JitsiAdapter: MeetingProviderAdapter {
    private static let sslInitialized = LKRTCInitializeSSL()

    let kind: MeetingEngineKind = .jitsi
    let recoveryExecutor: RecoveryExecutorKind = .nativeAdapterSupervisor
    let capabilities: MeetingSessionCapabilities = .jitsi

    var onState: ((NativeDesktopExternalSnapshot) -> Void)?
    var onSessionSnapshot: ((MeetingSessionSnapshot) -> Void)?
    var onVideo: (([NativeDesktopExternalVideo]) -> Void)?
    var onLocalCamera: ((LKRTCVideoTrack?) -> Void)?
    var onTitle: ((String) -> Void)?
    var onFeatures: ((GuestMeetingSnapshot) -> Void)?
    var onCapturedMessages: (([GuestMeetingMessage], Bool) -> Void)?
    var onFeatureError: ((Error) -> Void)?

    var snapshot = NativeDesktopExternalSnapshot()
    var incomingVideo: [NativeDesktopExternalVideo] = []
    private(set) var microphoneStartupMilliseconds: [String: Double] = [:]
    var microphoneReadinessPolicy: (() -> Bool)?

    private let chatStore: ChatStore
    private lazy var jitsiChat = JitsiChatService(adapter: self, store: chatStore)
    private lazy var jitsiReactions = JitsiReactionService(adapter: self)
    private let unavailableTranscript = UnavailableMeetingFeatureServices(reason: L("Live transcription controls are unavailable in this meeting."))
    var chatService: (any MeetingChatService)? { jitsiChat }
    var reactionService: (any MeetingReactionService)? { jitsiReactions }
    var transcriptService: (any MeetingTranscriptService)? { unavailableTranscript }
    var participationService: (any MeetingParticipationService)? { nil }

    private let sharedAudio: SharedAudioEngine?
    private let makeTransport: (JitsiBootstrap, URLSession) -> any JitsiSignalingTransport
    private let loadBootstrap: (JitsiTarget, String, URLSession) async throws -> JitsiBootstrap
    let supervisor = NativeAdapterRecoverySupervisor()

    private var sessionID = UUID()
    var audio: (any GuestMeetingAudio)?
    private var sharedMeeting: SharedGuestMeetingAudio? { audio as? SharedGuestMeetingAudio }
    var peer: NativeDesktopRTCPeer?
    var transport: (any JitsiSignalingTransport)?
    private var colibri: JitsiColibriChannel?
    private var http: URLSession?
    private var invitation: URL?
    var name = ""
    private var bootstrap: JitsiBootstrap?
    private var jingleSDP: JitsiJingleSDP?

    private var microphoneRevision: UInt64 = 0
    private var cameraRevision: UInt64 = 0
    var microphoneIntent = false
    var cameraIntent = false
    private var screenTrack: LKRTCVideoTrack?
    private var outputIntent = true
    private var quietJoin = false
    private var microphoneReadinessAllowed = true
    private var postConnectPreparationTask: Task<Void, Never>?
    private var accessoryCapturePrepared = false
    private var concurrentAudio = false
    private var inputPermitted = true
    private var privateAudioCheck = UUID()
    private var audioProfile = GuestAudioProfile.speech

    private var localAudioSink: ((AVAudioPCMBuffer) -> Void)?
    private var transcriptionHandler: (([MeetingAudioSource]) -> Void)?
    private var remoteAudioTracks: [String: LKRTCAudioTrack] = [:]
    private var transcriptionOutputDemand = false
    private var transcriptionRequested = false
    private var meetingVolume = 1.0
    private var nonTalkVoiceReplyActive = false

    private var visibleParticipantIDs: Set<String>?
    private var focusedParticipantID: String?
    private var demandCameras = true

    private struct ParticipantState {
        let id: String
        var displayName: String
        var audioMuted = true
        var videoMuted = true
        var videoType = "camera"
        var raisedHand = false
    }

    private var roster: [String: ParticipantState] = [:]
    private var dominantSpeakerID: String?
    private var trackMap: [String: JitsiRemoteMediaTrack] = [:]
    private var receivedVideoTracks: [String: LKRTCVideoTrack] = [:]
    private var mucOccupantJID = ""
    private var jicofoFullJID = ""
    private var jingleAccepted = false
    private var mucJoined = false
    private var mediaDirty = false
    private var lastCameraFailure: Error?
    private var audioMid = "0"
    private var cameraMid = "1"
    private var shareMid = "2"

    var mediaTask: Task<Void, Never>?
    private var lobbyRetryTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var meter: Task<Void, Never>?
    private var shutdownTask: Task<Bool, Never>?
    private var lastPublishedSnapshot: NativeDesktopExternalSnapshot?
    private var lastPublishedSessionSnapshot: MeetingSessionSnapshot?

    var beforeAudioShutdownForTesting: (() -> Void)?
    #if DEBUG
    var activeTaskCountForTesting: Int {
        [mediaTask != nil, lobbyRetryTask != nil, deadline != nil, meter != nil, supervisor.recoveryTask != nil].filter { $0 }.count
    }
    var remoteAudioSourceCountForTesting: Int { remoteAudioTracks.count }
    #endif

    init(
        chat: ChatStore? = nil,
        sharedAudio: SharedAudioEngine? = nil,
        makeTransport: ((JitsiBootstrap, URLSession) -> any JitsiSignalingTransport)? = nil,
        loadBootstrap: ((JitsiTarget, String, URLSession) async throws -> JitsiBootstrap)? = nil
    ) {
        self.chatStore = chat ?? ChatStore()
        self.sharedAudio = sharedAudio
        self.makeTransport = makeTransport ?? { JitsiTransportFactory.make(bootstrap: $0, session: $1) }
        self.loadBootstrap = loadBootstrap ?? { target, name, session in
            let creds = await SiteAuthCoordinator.shared.validCredentials(for: target.originURL, engine: .jitsi)
            let savedPassword = creds.flatMap { SiteAccountStore.shared.readSecret(for: $0.account.originKey)?.savedPassword }
            return try await JitsiBootstrap.load(target, name: name, session: session, credentials: creds, savedPassword: savedPassword)
        }
        self.chatStore.onSend = { [weak self] text in
            self?.jitsiChat.dispatchFromChatStore(text)
        }
        self.chatStore.onRetry = { [weak self] entry in
            self?.jitsiChat.retryFromChatStore(id: entry.id, text: entry.text)
        }
    }

    var connectionIdentity: MeetingConnectionIdentity? {
        guard [.connecting, .lobby, .connected, .reconnecting].contains(snapshot.phase) else { return nil }
        return MeetingConnectionIdentity(
            sessionID: sessionID,
            provider: .jitsi,
            generation: supervisor.generation,
            providerScope: bootstrap?.target.mucRoomName ?? ""
        )
    }

    var sessionSnapshot: MeetingSessionSnapshot {
        MeetingSessionSnapshot(
            phase: snapshot.phase,
            connectionIdentity: connectionIdentity,
            intent: MeetingMediaIntent(
                microphoneOn: microphoneIntent,
                cameraOn: cameraIntent,
                playoutOn: outputIntent,
                sharing: screenTrack != nil,
                playoutVolume: meetingVolume
            ),
            effective: MeetingEffectiveMedia(
                microphoneOn: snapshot.microphoneOn,
                cameraOn: snapshot.cameraOn,
                playoutOn: snapshot.playoutOn,
                sharing: snapshot.sharing,
                microphoneLevel: snapshot.microphoneLevel,
                physicallyMuted: audio?.isMicrophoneMuted != false
            ),
            permissions: MeetingMediaPermission(
                canShareMicrophone: inputPermitted,
                canShareCamera: true,
                canShareScreen: true,
                microphoneRestriction: nil
            ),
            capabilities: capabilities,
            participants: snapshot.participants,
            lastError: snapshot.lastError,
            endedByOrganizer: snapshot.endedByOrganizer,
            recoveryExecutor: recoveryExecutor
        )
    }

    var factory: LKRTCPeerConnectionFactory? {
        guard [.connecting, .lobby, .connected, .reconnecting].contains(snapshot.phase) else { return nil }
        return audio?.factory
    }

    var privateAudioLevel: Float? { audio?.privateInputLevel }
    var supportsLocalTranscription: Bool { true }
    var supportsScreenOnlyVideo: Bool { true }
    var supportsVoiceReply: Bool { GuestSystemAudio.voiceRepliesEnabled && audio != nil }
    var voiceMicrophoneGateIsClosed: Bool { audio?.participationVoiceGateClosed == true }

    var microphoneTrackProbe: GuestMicrophoneTrackProbe? {
        guard snapshot.phase == .connected, let peer else { return nil }
        let generation = supervisor.generation
        return peer.microphoneTrackProbe?.checking { [weak self, weak peer] in
            guard let self, let peer else { return false }
            return snapshot.phase == .connected && supervisor.generation == generation && self.peer === peer
        }
    }

    var ownershipDiagnostics: [String: Any] {
        [
            "executor": recoveryExecutor.rawValue,
            "connectionGeneration": supervisor.generation.uuidString,
            "retryCount": supervisor.retries,
            "recoveryTaskPresent": supervisor.recoveryTask != nil,
            "retirementTaskPresent": supervisor.connectionRetirementTask != nil,
            "cleanupSucceeded": supervisor.cleanupSucceeded
        ]
    }

    func connect(invitation: URL, name: String, quiet: Bool, sessionID: MeetingSessionID) async throws {
        guard [.idle, .left, .failed].contains(snapshot.phase),
              supervisor.cleanupSucceeded, shutdownTask == nil, supervisor.connectionRetirementTask == nil else {
            throw NativeDesktopRTCError.cleanupFailed
        }
        guard Self.sslInitialized else { throw NativeDesktopRTCError.invalidResponse }
        _ = try JitsiTarget.parse(invitation.absoluteString)
        self.sessionID = sessionID
        self.invitation = invitation
        self.name = name
        let attempt = supervisor.resetForNewConnect()
        microphoneIntent = false
        cameraIntent = false
        screenTrack = nil
        outputIntent = !quiet
        quietJoin = quiet
        postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
        lastCameraFailure = nil
        accessoryCapturePrepared = false
        audioProfile = .saved
        lastPublishedSnapshot = nil
        lastPublishedSessionSnapshot = nil
        snapshot = .init(phase: .connecting, playoutOn: !quiet)
        chatStore.canSend = false
        chatStore.unavailableReason = L("Connecting to meeting chat…")
        publish()
        probeLog("external-connect", ["provider": kind.rawValue, "quiet": quiet, "inputPermitted": inputPermitted])

        var admittedAudio: (any GuestMeetingAudio)?
        do {
            let attachOutputIntent = outputIntent
            let owner = try await NativePeerOperations.attachAudio(
                sharedAudio: sharedAudio,
                profile: audioProfile,
                quiet: !attachOutputIntent,
                concurrent: concurrentAudio
            )
            guard supervisor.generation == attempt, snapshot.phase == .connecting else {
                _ = await owner.shutdown()
                throw CancellationError()
            }
            audio = owner
            admittedAudio = owner
            if outputIntent != attachOutputIntent {
                guard await owner.setPlayoutEnabled(outputIntent) else { throw NativeDesktopRTCError.invalidResponse }
                try check(attempt)
            }
            _ = owner.setMeetingVolume(meetingVolume)
            owner.setInputTranscriptionSink(localAudioSink)
            if transcriptionOutputDemand { _ = await owner.setTranscriptionOutput(true) }
            if inputPermitted, let sharedAudio, sharedAudio.talkMeetingID == nil,
               !(await owner.setInputPermitted(true)) {
                throw NativeDesktopRTCError.cleanupFailed
            }
            if !inputPermitted, !(await owner.setInputPermitted(false)) {
                throw NativeDesktopRTCError.cleanupFailed
            }
            try await startConnection(attempt)
            try check(attempt)
            startMeterIfNeeded()
        } catch {
            if !Task.isCancelled, let admittedAudio, audio === admittedAudio {
                if supervisor.generation != attempt, [.reconnecting, .connected].contains(snapshot.phase) { return }
                if supervisor.generation == attempt, NativeAdapterRecoveryPolicy.isRetryableTransportFailure(error) {
                    recover(error)
                    return
                }
            }
            if supervisor.generation == attempt { await fail(error) }
            throw error
        }
    }

    func abortPendingStartup() {
        _ = supervisor.advanceGeneration()
        postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
        microphoneIntent = false
        cameraIntent = false
        screenTrack = nil
        lobbyRetryTask?.cancel(); lobbyRetryTask = nil
        deadline?.cancel(); deadline = nil
        peer?.setMicrophone(false)
        audio?.suppressMicrophone()
    }

    func reconnect() async throws {
        guard let invitation else { throw NativeDesktopRTCError.closed }
        let name = self.name, quiet = !outputIntent, id = sessionID
        guard await leave() else { throw NativeDesktopRTCError.cleanupFailed }
        try await connect(invitation: invitation, name: name, quiet: quiet, sessionID: id)
    }

    func nudgeRecovery() {
        supervisor.nudgeRecovery()
    }

    func setMicrophone(_ enabled: Bool) async throws {
        guard [.connecting, .lobby, .connected, .reconnecting].contains(snapshot.phase) else {
            throw NativeDesktopRTCError.closed
        }
        microphoneRevision &+= 1
        let revision = microphoneRevision
        let attempt = supervisor.generation
        if !enabled {
            microphoneIntent = false
            peer?.setMicrophone(false)
            audio?.suppressMicrophone()
            snapshot.microphoneOn = false
            publish()
            refresh()
            try? await sendLocalMUCPresence()
            return
        }
        postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
        guard inputPermitted else { throw NativeDesktopRTCError.permissionDenied }
        guard let audio else { throw MeetingSessionError.notConnected }
        let began = ProcessInfo.processInfo.systemUptime
        let authorized = try await GuestCaptureAuthorization.request(.audio)
        let permissionFinished = ProcessInfo.processInfo.systemUptime
        try check(attempt)
        guard microphoneRevision == revision else { throw CancellationError() }
        guard authorized else { throw NativeDesktopRTCError.permissionDenied }
        guard await audio.activateMicrophone() else { throw NativeDesktopRTCError.invalidResponse }
        let deviceFinished = ProcessInfo.processInfo.systemUptime
        try check(attempt)
        guard microphoneRevision == revision else {
            audio.suppressMicrophone()
            throw CancellationError()
        }
        guard await audio.setMicrophoneMuted(false) else { throw NativeDesktopRTCError.invalidResponse }
        try check(attempt)
        microphoneIntent = true
        peer?.setMicrophone(true)
        snapshot.microphoneOn = peer?.microphoneSending ?? true
        publish()
        refresh()
        try? await sendLocalMUCPresence()
        if microphoneRevision == revision {
            microphoneStartupMilliseconds = [
                "permission": (permissionFinished - began) * 1000,
                "activation": (deviceFinished - permissionFinished) * 1000,
                "renegotiation": (ProcessInfo.processInfo.systemUptime - deviceFinished) * 1000
            ]
        }
    }

    func setCamera(_ enabled: Bool) async throws {
        if enabled { try Task.checkCancellation() }
        guard [.connecting, .lobby, .connected, .reconnecting].contains(snapshot.phase) else {
            throw NativeDesktopRTCError.closed
        }
        cameraRevision &+= 1
        cameraIntent = enabled
        if enabled { lastCameraFailure = nil }
        let command = cameraRevision
        let attempt = supervisor.generation
        if !enabled {
            snapshot.cameraOn = false
            publish()
            try await peer?.setCamera(false)
        }
        scheduleMedia()
        await withTaskCancellationHandler(operation: { await mediaTask?.value }, onCancel: { [weak self] in
            guard enabled else { return }
            Task { @MainActor in
                guard let self, self.supervisor.generation == attempt, self.cameraRevision == command else { return }
                self.cameraIntent = false
                self.snapshot.cameraOn = false
                self.publish()
                try? await self.peer?.setCamera(false)
                self.scheduleMedia()
            }
        })
        if enabled {
            try Task.checkCancellation()
            guard cameraRevision == command else { throw CancellationError() }
            guard supervisor.cleanupSucceeded else { throw NativeDesktopRTCError.cleanupFailed }
            if [.leaving, .left].contains(snapshot.phase) { throw CancellationError() }
            if !snapshot.cameraOn {
                if let failure = lastCameraFailure { throw failure }
                if !jingleAccepted || peer == nil {
                    cameraIntent = false
                    throw MeetingSessionError.notConnected
                }
                throw NativeDesktopRTCError.invalidResponse
            }
        }
    }

    func setPlayout(_ enabled: Bool) async throws {
        let attempt = supervisor.generation
        guard let audio else {
            guard snapshot.phase == .connecting else {
                throw [.reconnecting, .connected].contains(snapshot.phase)
                    ? NativeDesktopRTCError.invalidResponse : MeetingSessionError.notConnected
            }
            outputIntent = enabled
            snapshot.playoutOn = enabled
            publish()
            return
        }
        guard await audio.setPlayoutEnabled(enabled) else { throw NativeDesktopRTCError.invalidResponse }
        try check(attempt)
        outputIntent = enabled
        snapshot.playoutOn = enabled
        publish()
    }

    func setPlayoutVolume(_ volume: Double) async {
        meetingVolume = volume
        _ = audio?.setMeetingVolume(volume)
    }

    func setParticipantVolume(_ volume: Double, participantID: String) async {
        _ = (volume, participantID)
    }

    func setAudioProfile(_ profile: GuestAudioProfile) async throws {
        audioProfile = profile
        UserDefaults.standard.set(profile.rawValue, forKey: GuestAudioProfile.preferenceKey)
        await peer?.applyAudioProcessing(profile.rtcProcessingOptions)
    }

    func configureConcurrentAudio(_ concurrent: Bool) { concurrentAudio = concurrent }

    func setPhysicalInputPermitted(_ permitted: Bool, keepDeviceWarm: Bool) async -> Bool {
        inputPermitted = permitted
        guard !permitted else { return await audio?.setInputPermitted(true) ?? true }
        postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
        microphoneRevision &+= 1
        microphoneIntent = false
        if !keepDeviceWarm { accessoryCapturePrepared = false }
        peer?.setMicrophone(false)
        snapshot.microphoneOn = false
        publish()
        try? await sendLocalMUCPresence()
        return await audio?.setInputPermitted(false, keepWarm: keepDeviceWarm) ?? true
    }

    func prewarmInput() async -> Bool {
        guard !inputPermitted, snapshot.phase == .connected, let audio else { return false }
        let warm = await audio.prewarmInput()
        if warm { accessoryCapturePrepared = true }
        return warm
    }

    private var microphonePreparationEligible: Bool {
        ![.leaving, .left, .failed].contains(snapshot.phase)
            && !quietJoin
            && inputPermitted
            && (microphoneReadinessPolicy?() ?? microphoneReadinessAllowed)
            && GuestSystemAudio.microphoneAuthorized
    }

    private func schedulePostConnectMicrophonePreparation() {
        guard !accessoryCapturePrepared, !microphoneIntent, !snapshot.microphoneOn,
              microphonePreparationEligible else { return }
        let attempt = supervisor.generation
        postConnectPreparationTask?.cancel()
        postConnectPreparationTask = Task { @MainActor [weak self] in
            guard let self, self.supervisor.generation == attempt,
                  !Task.isCancelled, self.snapshot.phase == .connected,
                  !self.microphoneIntent, !self.snapshot.microphoneOn,
                  self.microphonePreparationEligible else { return }
            try? await self.prepareMutedCaptureForAccessories()
        }
    }

    func prepareMutedCaptureForAccessories() async throws {
        guard inputPermitted, snapshot.phase == .connected, !microphoneIntent, !snapshot.microphoneOn,
              !accessoryCapturePrepared, GuestSystemAudio.microphoneAuthorized,
              let owner = audio else { return }
        accessoryCapturePrepared = true
        let attempt = supervisor.generation
        let revision = microphoneRevision
        peer?.setMicrophone(false)
        owner.suppressMicrophone()
        do {
            guard await owner.activateMicrophone() else { throw NativeDesktopRTCError.invalidResponse }
            try check(attempt)
            guard microphoneRevision == revision, !microphoneIntent else { return }
            guard await owner.setMicrophoneMuted(true) else { throw NativeDesktopRTCError.invalidResponse }
            try check(attempt)
        } catch {
            if supervisor.generation == attempt { accessoryCapturePrepared = false }
            throw error
        }
    }

    func setMicrophoneReadinessForRecovery(_ enabled: Bool) { microphoneReadinessAllowed = enabled }

    func setScreenTrack(_ track: LKRTCVideoTrack?) async throws {
        guard [.connecting, .lobby, .connected, .reconnecting].contains(snapshot.phase) else {
            throw NativeDesktopRTCError.closed
        }
        screenTrack = track
        try await peer?.setScreenTrack(track)
        if track == nil {
            snapshot.sharing = false
            publish()
        }
        scheduleMedia()
        await mediaTask?.value
    }

    func setVideoDemand(_ demand: MeetingVideoDemand) async throws {
        visibleParticipantIDs = demand.visibleParticipantIDs
        focusedParticipantID = demand.focusedParticipantID
        demandCameras = demand.receivesCameras
        colibri?.sendVideoConstraints(
            visibleIDs: demand.visibleParticipantIDs,
            focusedID: demand.focusedParticipantID,
            cameras: demand.receivesCameras
        )
        refresh()
    }

    func cameraCaptureDevice() async -> AVCaptureDevice? {
        guard snapshot.cameraOn, let peer else { return nil }
        let device = await peer.cameraCaptureDevice()
        return snapshot.cameraOn && self.peer === peer ? device : nil
    }

    func startPrivateAudioCheck() async throws {
        guard inputPermitted, snapshot.phase == .connected, let owner = audio else { throw NativeDesktopRTCError.closed }
        let attempt = supervisor.generation
        let checkID = UUID()
        privateAudioCheck = checkID
        do {
            guard try await GuestCaptureAuthorization.request(.audio) else { throw NativeDesktopRTCError.permissionDenied }
            try check(attempt)
            guard privateAudioCheck == checkID else { throw CancellationError() }
            guard await owner.beginPrivateInputCheck() else { throw NativeDesktopRTCError.invalidResponse }
            try check(attempt)
            guard privateAudioCheck == checkID else { throw CancellationError() }
        } catch {
            if privateAudioCheck == checkID, !(await owner.endPrivateInputCheck()) {
                throw NativeDesktopRTCError.cleanupFailed
            }
            throw error
        }
    }

    func stopPrivateAudioCheck() async throws {
        privateAudioCheck = UUID()
        if let audio, !(await audio.endPrivateInputCheck()) { throw NativeDesktopRTCError.cleanupFailed }
    }

    func setLocalAudioSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) {
        localAudioSink = sink
        audio?.setInputTranscriptionSink(sink)
    }

    private var audioSources: [MeetingAudioSource] {
        remoteAudioTracks.sorted { $0.key < $1.key }.map { .webRTC($0.value, identity: nil) }
    }

    func setTranscriptionAudioHandler(_ handler: (([MeetingAudioSource]) -> Void)?) {
        transcriptionHandler = handler
        handler?(audioSources)
    }

    func setTranscriptionOutput(_ keep: Bool) async -> Bool {
        transcriptionOutputDemand = keep
        return await audio?.setTranscriptionOutput(keep) ?? !keep
    }

    func setTranscriptionRequested(_ requested: Bool) {
        transcriptionRequested = requested
    }

    func setMicrophoneGate(open: Bool) async -> Bool {
        guard let audio else { return open }
        if !open, !snapshot.microphoneOn, !audio.hasParticipationVoiceGraph {
            try? await prepareMutedCaptureForAccessories()
            guard self.audio === audio, !Task.isCancelled else { return false }
        }
        return audio.setMicrophoneGate(open: open)
    }

    func playVoiceReply(_ buffer: AVAudioPCMBuffer) async -> Bool {
#if os(macOS)
        if inputPermitted {
            return await audio?.playVoiceReply(buffer) ?? false
        }
        guard !nonTalkVoiceReplyActive, snapshot.phase == .connected, outputIntent,
              meetingVolume > 0, !microphoneIntent, let peer, let factory else { return false }
#else
        guard !nonTalkVoiceReplyActive, snapshot.phase == .connected,
              inputPermitted || (outputIntent && meetingVolume > 0),
              let peer, let factory else { return false }
#endif
        nonTalkVoiceReplyActive = true
        defer { nonTalkVoiceReplyActive = false }

        guard let pair = try? await peer.native.run("jitsi-synthetic-audio", {
            let source = factory.syntheticAudioSource()
            let track = factory.audioTrack(with: source, trackId: "synth-\(UUID().uuidString)")
            track.isEnabled = false
            return (source, track)
        }) else { return false }

        let synthSource = pair.0
        let synthTrack = pair.1
        guard await peer.setSyntheticAudioTrack(synthTrack) else { return false }
        defer {
            NativeVideoTrackSinkQueue.setTrackEnabled(false, on: synthTrack)
            Task { @MainActor [weak peer] in _ = await peer?.setSyntheticAudioTrack(nil) }
        }

        let localGain: Float? = (outputIntent && meetingVolume > 0) ? Float(meetingVolume) : nil
        return await SyntheticVoiceReplyPlayer.play(buffer, into: synthSource, localGain: localGain) { [weak self, weak peer] in
            guard let self, let peer, self.peer === peer, self.snapshot.phase == .connected else { return false }
            return true
        }
    }

    func selectedCameraDeviceIDForTesting() async -> String? {
        #if DEBUG
        return await peer?.selectedCameraDeviceIDForTesting()
        #else
        return nil
        #endif
    }

    func outboundVideoStatisticsForTesting(screenOnly: Bool) async -> [[String: Any]] {
        _ = screenOnly
        guard let connection = peer?.connection else { return [] }
        return await NativePeerOperations.outboundVideoStatistics(from: connection)
    }

    func leave() async -> Bool {
        if let shutdownTask { return await shutdownTask.value }
        if snapshot.phase == .left { return supervisor.cleanupSucceeded }
        _ = supervisor.advanceGeneration()
        postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
        microphoneRevision &+= 1
        cameraRevision &+= 1
        privateAudioCheck = UUID()
        audio?.setPrivateInputMeterEnabled(false)
        snapshot.phase = .leaving
        microphoneIntent = false
        cameraIntent = false
        screenTrack = nil
        snapshot.microphoneOn = false
        snapshot.cameraOn = false
        snapshot.sharing = false
        chatStore.canSend = false
        publish()
        peer?.setMicrophone(false)
        audio?.suppressMicrophone()
        supervisor.cancelRecovery()
        meter?.cancel(); meter = nil

        let task = Task { @MainActor [self] in
            let peers = await closeConnections()
            beforeAudioShutdownForTesting?()
            let stopped = await audio?.shutdown() ?? true
            audio = nil
            supervisor.cleanupSucceeded = supervisor.cleanupSucceeded && peers && stopped
            snapshot.phase = supervisor.cleanupSucceeded && supervisor.failureDuringShutdown == nil ? .left : .failed
            if let message = supervisor.failureDuringShutdown { snapshot.lastError = message }
            if !supervisor.cleanupSucceeded {
                snapshot.lastError = L("Media teardown could not be confirmed. Quit before reconnecting.")
            }
            supervisor.failureDuringShutdown = nil
            snapshot.participants = []
            snapshot.microphoneLevel = nil
            publish()
            return supervisor.cleanupSucceeded
        }
        shutdownTask = task
        let result = await task.value
        shutdownTask = nil
        probeLog("external-leave", [
            "provider": kind.rawValue,
            "phase": snapshot.phase.rawValue,
            "cleanupSucceeded": supervisor.cleanupSucceeded
        ])
        return result
    }

    // MARK: - Chat & Reactions

    func sendGroupChat(_ text: String, stanzaID: String) async throws {
        guard let transport, let bootstrap, mucJoined else {
            throw JitsiError.disconnected
        }
        let msg = JitsiXMLNode(
            name: "message",
            attributes: [
                "from": transport.fullJID,
                "to": bootstrap.mucRoomJID,
                "type": "groupchat",
                "id": stanzaID
            ],
            children: [JitsiXMLNode(name: "body", text: text)]
        )
        try await transport.send(msg)
    }

    func sendReaction(_ reaction: MeetingReaction) async throws {
        guard let transport, let bootstrap, mucJoined else {
            throw JitsiError.disconnected
        }
        if let colibri {
            colibri.sendEndpointMessage(body: [
                "type": "reactions",
                "reactions": [reaction.emoji],
                "timestamp": Int64(Date().timeIntervalSince1970 * 1000)
            ])
        }
        let jsonData = try JSONSerialization.data(withJSONObject: [
            "type": "reactions",
            "reactions": [reaction.emoji],
            "timestamp": Int64(Date().timeIntervalSince1970 * 1000)
        ])
        let payload = String(decoding: jsonData, as: UTF8.self)
        let msg = JitsiXMLNode(
            name: "message",
            attributes: [
                "from": transport.fullJID,
                "to": bootstrap.mucRoomJID,
                "type": "groupchat",
                "id": "react-\(UUID().uuidString.prefix(8))"
            ],
            children: [
                JitsiXMLNode(
                    name: "json-message",
                    attributes: ["xmlns": "http://jitsi.org/jitmeet"],
                    text: payload
                )
            ]
        )
        try await transport.send(msg)
    }

    // MARK: - Connection & Jitsi XMPP/Jingle internals

    private func startConnection(_ attempt: UUID) async throws {
        try check(attempt)
        guard let invitation else { throw NativeDesktopRTCError.invalidResponse }
        let target = try JitsiTarget.parse(invitation.absoluteString)
        let session = NativePeerOperations.makeEphemeralURLSession(
            delegate: SiteTLSDelegate(preferredOrigin: target.originURL, lookup: SiteClientIdentityRegistry.shared)
        )
        http = session
        let boot = try await loadBootstrap(target, name, session)
        try check(attempt)
        bootstrap = boot
        jingleSDP = JitsiJingleSDP(endpointID: boot.endpointID)
        mucOccupantJID = "\(boot.mucRoomJID)/\(boot.endpointID)"
        onTitle?(target.roomID)

        let client = makeTransport(boot, session)
        transport = client
        client.onStanza = { [weak self] stanza in
            guard let self, self.supervisor.generation == attempt else { return }
            try await self.receiveStanza(stanza, attempt: attempt)
        }
        client.onFailure = { [weak self] error in
            guard let self, self.supervisor.generation == attempt else { return }
            self.recover(error)
        }

        try await client.connect()
        try check(attempt)
        try await allocateConference(attempt: attempt)

        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, self.supervisor.generation == attempt,
                  self.snapshot.phase == .connecting else { return }
            self.recover(JitsiError.timedOut)
        }
    }

    private func allocateConference(attempt: UUID) async throws {
        guard let transport, let bootstrap else { throw JitsiError.disconnected }
        var props: [JitsiXMLNode] = [
            JitsiXMLNode(name: "property", attributes: ["name": "startAudioMuted", "value": "false"]),
            JitsiXMLNode(name: "property", attributes: ["name": "startVideoMuted", "value": "false"])
        ]
        if let pass = bootstrap.target.invitationPassword, !pass.isEmpty {
            props.append(JitsiXMLNode(name: "property", attributes: ["name": "password", "value": pass]))
        }
        let iq = JitsiXMLNode(
            name: "iq",
            attributes: [
                "from": transport.fullJID,
                "to": bootstrap.focusJID,
                "type": "set",
                "id": "conf-\(UUID().uuidString.prefix(8))"
            ],
            children: [
                JitsiXMLNode(
                    name: "conference",
                    attributes: [
                        "xmlns": "http://jitsi.org/protocol/focus",
                        "room": bootstrap.mucRoomJID,
                        "machine-uid": bootstrap.endpointID
                    ],
                    children: props
                )
            ]
        )
        let reply = try await transport.sendIQ(iq, timeoutSeconds: 12)
        try check(attempt)

        if reply.attributes["type"] == "error" {
            let errNode = reply.firstChild(named: "error")
            let isNotAuthorized = errNode?.firstChild(named: "not-authorized") != nil
                || errNode?.attributes["code"] == "401"
                || errNode?.attributes["type"] == "auth"
            if isNotAuthorized {
                enterLobbyWaitingForHost(attempt: attempt)
                return
            }
            throw JitsiError.unavailable
        }

        if let conf = reply.firstChild(named: "conference", xmlns: "http://jitsi.org/protocol/focus") {
            let readyStr = conf.attributes["ready"]
            if readyStr == "false" {
                enterLobbyWaitingForHost(attempt: attempt)
                return
            }
            if let focusJid = conf.attributes["focusjid"], !focusJid.isEmpty {
                jicofoFullJID = focusJid
            }
        }
        try await joinMUC(attempt: attempt)
    }

    private func enterLobbyWaitingForHost(attempt: UUID) {
        snapshot.phase = .lobby
        snapshot.lobbyModeratorPresent = false
        snapshot.lastError = L("Waiting for a moderator to start this Jitsi meeting…")
        publish()
        deadline?.cancel(); deadline = nil
        lobbyRetryTask?.cancel()
        lobbyRetryTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.supervisor.generation == attempt,
                  self.snapshot.phase == .lobby {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, self.supervisor.generation == attempt,
                      self.snapshot.phase == .lobby else { return }
                do {
                    try await self.allocateConference(attempt: attempt)
                    if self.snapshot.phase != .lobby { return }
                } catch {
                    if self.supervisor.generation == attempt {
                        self.recover(error)
                        return
                    }
                }
            }
        }
    }

    private func joinMUC(attempt: UUID) async throws {
        guard transport != nil, bootstrap != nil else { throw JitsiError.disconnected }
        lobbyRetryTask?.cancel(); lobbyRetryTask = nil
        mucJoined = true
        try await sendLocalMUCPresence()
        try check(attempt)
        chatStore.canSend = true
        chatStore.isReadOnly = false
        chatStore.unavailableReason = nil
        refresh()
    }

    private func sendLocalMUCPresence() async throws {
        guard let transport, let bootstrap, mucJoined else { return }
        var children: [JitsiXMLNode] = [
            JitsiXMLNode(name: "x", attributes: ["xmlns": "http://jabber.org/protocol/muc"]),
            JitsiXMLNode(name: "nick", attributes: ["xmlns": "http://jabber.org/protocol/nick"], text: bootstrap.displayName),
            JitsiXMLNode(name: "audiomuted", text: microphoneIntent ? "false" : "true"),
            JitsiXMLNode(name: "videomuted", text: (cameraIntent || screenTrack != nil) ? "false" : "true"),
            JitsiXMLNode(name: "videoType", text: screenTrack != nil ? "desktop" : "camera"),
            JitsiXMLNode(
                name: "features",
                children: [
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:1"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:apps:rtp:1"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:apps:rtp:audio"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:apps:rtp:video"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:apps:dtls:0"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:transports:ice-udp:1"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "http://jitsi.org/unified-plan"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "http://jitsi.org/source-name"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "http://jitsi.org/receive-multiple-video-streams"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:ietf:rfc:4588"]),
                    JitsiXMLNode(name: "feature", attributes: ["var": "urn:xmpp:jingle:apps:rtp:rtcp-fb:0"])
                ]
            )
        ]
        if let pass = bootstrap.target.invitationPassword, !pass.isEmpty {
            children[0] = JitsiXMLNode(
                name: "x",
                attributes: ["xmlns": "http://jabber.org/protocol/muc"],
                children: [JitsiXMLNode(name: "password", text: pass)]
            )
        }
        let presence = JitsiXMLNode(
            name: "presence",
            attributes: ["from": transport.fullJID, "to": mucOccupantJID],
            children: children
        )
        try await transport.send(presence)
    }

    func receiveStanza(_ stanza: JitsiXMLNode, attempt: UUID) async throws {
        try check(attempt)
        switch stanza.localName {
        case "iq":
            try await handleIQ(stanza, attempt: attempt)
        case "presence":
            handlePresence(stanza)
        case "message":
            handleMessage(stanza)
        default:
            break
        }
    }

    private func handleIQ(_ iq: JitsiXMLNode, attempt: UUID) async throws {
        guard let transport else { return }
        let type = iq.attributes["type"] ?? ""
        let from = iq.attributes["from"] ?? ""
        let id = iq.attributes["id"] ?? ""

        if type == "get", iq.firstChild(named: "query", xmlns: "http://jabber.org/protocol/disco#info") != nil {
            let features = [
                "http://jabber.org/protocol/disco#info",
                "urn:xmpp:jingle:1",
                "urn:xmpp:jingle:apps:rtp:1",
                "urn:xmpp:jingle:apps:rtp:audio",
                "urn:xmpp:jingle:apps:rtp:video",
                "urn:xmpp:jingle:apps:dtls:0",
                "urn:xmpp:jingle:transports:ice-udp:1",
                "http://jitsi.org/unified-plan",
                "http://jitsi.org/source-name",
                "http://jitsi.org/receive-multiple-video-streams",
                "urn:ietf:rfc:4588",
                "urn:xmpp:jingle:apps:rtp:rtcp-fb:0"
            ].map { JitsiXMLNode(name: "feature", attributes: ["var": $0]) }
            let reply = JitsiXMLNode(
                name: "iq",
                attributes: ["from": transport.fullJID, "to": from, "type": "result", "id": id],
                children: [
                    JitsiXMLNode(name: "query", attributes: ["xmlns": "http://jabber.org/protocol/disco#info"], children: features)
                ]
            )
            try await transport.send(reply)
            return
        }

        if type == "set", let jingle = iq.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1") {
            let action = jingle.attributes["action"] ?? ""
            // Only accept Jingle media sessions from Jicofo focus; decline direct P2P offers
            if action == "session-initiate" && !isFocusSender(from) {
                let sid = jingle.attributes["sid"] ?? ""
                try await sendIQResult(id: id, to: from)
                let decline = JitsiXMLNode(
                    name: "iq",
                    attributes: ["from": transport.fullJID, "to": from, "type": "set", "id": "jingle-decline-\(UUID().uuidString.prefix(8))"],
                    children: [
                        JitsiXMLNode(
                            name: "jingle",
                            attributes: ["xmlns": "urn:xmpp:jingle:1", "action": "session-terminate", "sid": sid],
                            children: [JitsiXMLNode(name: "reason", children: [JitsiXMLNode(name: "decline")])]
                        )
                    ]
                )
                try? await transport.send(decline)
                return
            }

            try await sendIQResult(id: id, to: from)
            switch action {
            case "session-initiate":
                try await handleSessionInitiate(iq, from: from, attempt: attempt)
            case "source-add":
                try await handleRemoteSourceAdd(iq, attempt: attempt)
            case "source-remove":
                try await handleRemoteSourceRemove(iq, attempt: attempt)
            case "transport-info":
                if let peer, let jingleSDP {
                    for cand in jingleSDP.parseTransportInfo(iq) {
                        try await peer.addCandidate(cand)
                    }
                }
            case "session-terminate":
                let endedByReason = jingle.firstChild(named: "reason")?.children.first?.localName
                if endedByReason == "kick" || endedByReason == "expired" {
                    snapshot.endedByOrganizer = true
                    throw JitsiError.ended
                }
                throw JitsiError.disconnected
            default:
                break
            }
        }
    }

    private func isFocusSender(_ from: String) -> Bool {
        if !jicofoFullJID.isEmpty && from == jicofoFullJID { return true }
        if from.hasSuffix("/focus") { return true }
        if let focusDomain = bootstrap?.focusJID, from.contains(focusDomain) { return true }
        return false
    }

    private func sendIQResult(id: String, to: String) async throws {
        guard let transport, !id.isEmpty else { return }
        var attrs: [String: String] = ["type": "result", "id": id]
        if !to.isEmpty { attrs["to"] = to }
        if !transport.fullJID.isEmpty { attrs["from"] = transport.fullJID }
        try await transport.send(JitsiXMLNode(name: "iq", attributes: attrs))
    }

    private func handleSessionInitiate(_ iq: JitsiXMLNode, from: String, attempt: UUID) async throws {
        guard let jingleSDP, let bootstrap, let transport else { throw JitsiError.invalidResponse }
        if !from.isEmpty { jicofoFullJID = from }
        guard let offer = jingleSDP.applySessionInitiate(iq) else {
            throw JitsiError.invalidResponse
        }
        audioMid = offer.audioMid
        cameraMid = offer.cameraMid
        shareMid = offer.shareMid
        trackMap = offer.trackMap

        var iceServers: [[String: Any]] = []
        if !bootstrap.config.stunServers.isEmpty {
            iceServers.append(["urls": bootstrap.config.stunServers])
        } else {
            iceServers.append(["urls": ["stun:meet-jit-si-turnrelay.jitsi.net:443"]])
        }

        let rtcPeer = try await makePeer(ice: iceServers, attempt: attempt)
        self.peer = rtcPeer

        let colibriChannel = JitsiColibriChannel()
        colibriChannel.onDominantSpeaker = { [weak self] speakerID in
            guard let self, self.supervisor.generation == attempt else { return }
            self.dominantSpeakerID = speakerID
            self.refresh()
        }
        colibriChannel.onEndpointMessage = { [weak self] senderID, payload in
            guard let self, self.supervisor.generation == attempt else { return }
            self.handleEndpointMessage(from: senderID, payload: payload)
        }
        self.colibri = colibriChannel
        if let wsURL = offer.colibriWebSocketURL, let http {
            colibriChannel.connectWebSocket(url: wsURL, session: http)
        }
        colibriChannel.sendVideoConstraints(
            visibleIDs: visibleParticipantIDs,
            focusedID: focusedParticipantID,
            cameras: demandCameras
        )

        let answerSDP = try await rtcPeer.applyJitsiRemoteOffer(
            offer.sdp,
            audioMid: audioMid,
            cameraMid: cameraMid,
            shareMid: shareMid
        )
        try check(attempt)
        for cand in offer.remoteCandidates {
            try await rtcPeer.addCandidate(cand)
        }
        let acceptIQ = jingleSDP.sessionAcceptIQ(fromLocalAnswerSDP: answerSDP, to: from)
        try await transport.send(acceptIQ)
        try check(attempt)
        rtcPeer.localSDPSent()
        jingleAccepted = true
        scheduleMedia()
        markConnected()
    }

    private func handleRemoteSourceAdd(_ iq: JitsiXMLNode, attempt: UUID) async throws {
        guard let jingleSDP, let peer else { return }
        guard let result = jingleSDP.applySourceAdd(iq) else { return }
        trackMap = result.trackMap
        _ = try await peer.applyJitsiRemoteOffer(
            result.sdp,
            audioMid: audioMid,
            cameraMid: cameraMid,
            shareMid: shareMid
        )
        try check(attempt)
        refresh()
    }

    private func handleRemoteSourceRemove(_ iq: JitsiXMLNode, attempt: UUID) async throws {
        guard let jingleSDP, let peer else { return }
        guard let result = jingleSDP.applySourceRemove(iq) else { return }
        trackMap = result.trackMap
        let activeMids = Set(trackMap.keys)
        receivedVideoTracks = receivedVideoTracks.filter { activeMids.contains($0.key) }
        for mid in Array(remoteAudioTracks.keys) where !activeMids.contains(mid) {
            remoteAudioTracks.removeValue(forKey: mid)
        }
        transcriptionHandler?(audioSources)
        _ = try await peer.applyJitsiRemoteOffer(
            result.sdp,
            audioMid: audioMid,
            cameraMid: cameraMid,
            shareMid: shareMid
        )
        try check(attempt)
        refresh()
    }

    private func handlePresence(_ presence: JitsiXMLNode) {
        guard let bootstrap else { return }
        let from = presence.attributes["from"] ?? ""
        guard from.hasPrefix(bootstrap.mucRoomJID + "/") else { return }
        let occupantID = String(from.dropFirst(bootstrap.mucRoomJID.count + 1))
        guard !occupantID.isEmpty, occupantID != "focus" else { return }

        if let err = presence.firstChild(named: "error") {
            let code = err.attributes["code"]
            if code == "401" || err.firstChild(named: "not-authorized") != nil {
                snapshot.lastError = JitsiError.passwordRequired.localizedDescription
                publish()
            }
            return
        }

        // Ignore hidden Jibri / Jigasi recorder occupants
        if presence.firstChild(named: "features")?.text.contains("recorder") == true {
            return
        }

        if presence.attributes["type"] == "unavailable" {
            if occupantID != bootstrap.endpointID {
                roster.removeValue(forKey: occupantID)
                refresh()
            }
            return
        }

        if occupantID == bootstrap.endpointID {
            return
        }

        var entry = roster[occupantID] ?? ParticipantState(id: occupantID, displayName: occupantID)
        if let nick = presence.firstChild(named: "nick")?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !nick.isEmpty {
            entry.displayName = String(nick.prefix(80))
        }
        if let audioMuted = presence.firstChild(named: "audiomuted")?.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            entry.audioMuted = audioMuted != "false"
        }
        if let videoMuted = presence.firstChild(named: "videomuted")?.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            entry.videoMuted = videoMuted != "false"
        }
        if let vtype = presence.firstChild(named: "videoType")?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !vtype.isEmpty {
            entry.videoType = vtype
        }
        if let hand = presence.firstChild(named: "jitsi_participant_raisedHand")?.text {
            entry.raisedHand = !hand.isEmpty && hand != "0" && hand != "false"
        }
        roster[occupantID] = entry
        refresh()
    }

    private func handleMessage(_ message: JitsiXMLNode) {
        guard let bootstrap else { return }
        let type = message.attributes["type"] ?? ""
        let from = message.attributes["from"] ?? ""
        guard type == "groupchat", from.hasPrefix(bootstrap.mucRoomJID + "/") else { return }
        let senderID = String(from.dropFirst(bootstrap.mucRoomJID.count + 1))
        guard !senderID.isEmpty, senderID != "focus" else { return }

        if let jsonNode = message.firstChild(named: "json-message", xmlns: "http://jitsi.org/jitmeet"),
           let data = jsonNode.text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            handleEndpointMessage(from: senderID, payload: obj)
            return
        }

        guard let body = message.firstChild(named: "body")?.text,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        if senderID == bootstrap.endpointID {
            // Confirm locally echoed messages
            if let id = message.attributes["id"], !id.isEmpty {
                chatStore.setDelivery(.sent, for: id)
            }
            return
        }

        let stanzaID = message.attributes["id"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(senderID)-\(body.hashValue)"
        let senderName = roster[senderID]?.displayName ?? senderID
        var timestamp = Date()
        if let delay = message.firstChild(named: "delay"),
           let stamp = delay.attributes["stamp"],
           let parsed = ISO8601DateFormatter().date(from: stamp) {
            timestamp = parsed
        }
        let entry = ChatEntry(id: stanzaID, sender: senderName, text: body, sentAt: timestamp, isOwn: false)
        chatStore.append(entry)
        onCapturedMessages?([
            GuestMeetingMessage(
                id: stanzaID,
                participantID: senderID,
                participantName: senderName,
                text: body,
                sentAt: timestamp,
                isOwn: false,
                receivedAt: Date()
            )
        ], false)
    }

    private func handleEndpointMessage(from senderID: String, payload: [String: Any]) {
        guard let type = payload["type"] as? String else { return }
        if type == "reactions",
           let list = payload["reactions"] as? [String],
           let bootstrap,
           senderID != bootstrap.endpointID {
            let senderName = roster[senderID]?.displayName ?? senderID
            for symbol in list {
                if let reaction = MeetingReaction.allCases.first(where: { $0.emoji == symbol }) {
                    chatStore.reactionHistory.receive(
                        kind: reaction,
                        participantID: senderID,
                        displayName: senderName,
                        isOwn: false
                    )
                }
            }
        }
    }

    private func makePeer(ice: [[String: Any]], attempt: UUID) async throws -> NativeDesktopRTCPeer {
        guard let factory else { throw NativeDesktopRTCError.closed }
        let rtcPeer = try await NativeDesktopRTCPeer(
            target: "JITSI",
            factory: factory,
            ice: ice,
            topology: .jitsi,
            audioProfile: audioProfile,
            startReceivedAudioMuted: sharedMeeting != nil
        )
        guard supervisor.generation == attempt, self.factory === factory else {
            _ = await rtcPeer.close()
            throw CancellationError()
        }
        if let track = rtcPeer.microphoneTrack { audio?.registerMicrophoneTrack(track) }
        rtcPeer.onMicrophoneTrack = { [weak self] track in
            guard let self, self.supervisor.generation == attempt else {
                NativeVideoTrackSinkQueue.setTrackEnabled(false, on: track)
                return
            }
            self.audio?.registerMicrophoneTrack(track)
        }
        rtcPeer.onCandidate = { [weak self] value in
            Task { @MainActor in
                guard let self, self.supervisor.generation == attempt,
                      let jingleSDP = self.jingleSDP,
                      let transport = self.transport,
                      !self.jicofoFullJID.isEmpty,
                      let iq = jingleSDP.transportInfoIQ(candidate: value, to: self.jicofoFullJID) else {
                    return
                }
                do { try await transport.send(iq) }
                catch { if self.supervisor.generation == attempt { self.recover(error) } }
            }
        }
        rtcPeer.onState = { [weak self] state in
            guard let self, self.supervisor.generation == attempt else { return }
            if state == .failed || state == .disconnected {
                self.recover(NativeDesktopRTCError.closed)
            } else {
                self.markConnected()
            }
        }
        rtcPeer.onTrack = { [weak self] mid, track in
            guard let self, self.supervisor.generation == attempt else { return }
            self.receivedVideoTracks[mid] = track
            self.refresh()
        }
        rtcPeer.onAudioTrack = { [weak self] mid, track in
            guard let self, self.supervisor.generation == attempt else { return }
            self.sharedMeeting?.addReceivedTrack(track, id: mid)
            guard self.remoteAudioTracks[mid] !== track else { return }
            self.remoteAudioTracks[mid] = track
            self.transcriptionHandler?(self.audioSources)
        }
        rtcPeer.onDataChannel = { [weak self] channel in
            guard let self, self.supervisor.generation == attempt else { return }
            self.colibri?.attachDataChannel(channel)
        }
        rtcPeer.onLocalCamera = { [weak self] track in
            guard let self, self.supervisor.generation == attempt else { return }
            self.onLocalCamera?(track)
        }
        return rtcPeer
    }

    private func scheduleMedia() {
        mediaDirty = true
        guard jingleAccepted, mediaTask == nil, peer != nil else { return }
        let attempt = supervisor.generation
        mediaTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.supervisor.generation == attempt { self.mediaTask = nil } }
            while self.mediaDirty, self.supervisor.generation == attempt, !Task.isCancelled {
                self.mediaDirty = false
                do { try await self.applyMedia(attempt) }
                catch {
                    guard self.supervisor.generation == attempt, !Task.isCancelled else { return }
                    if self.cameraIntent, self.lastCameraFailure == nil { self.lastCameraFailure = error }
                    probeLog("external-media-failed", [
                        "provider": self.kind.rawValue,
                        "stage": "renegotiation",
                        "errorType": String(describing: type(of: error))
                    ])
                    self.recover(error)
                    return
                }
            }
        }
    }

    private func applyMedia(_ attempt: UUID) async throws {
        guard let peer, let audio, let jingleSDP, let transport else { throw NativeDesktopRTCError.closed }
        let wantCamera = cameraIntent
        do { try await peer.setCamera(wantCamera) }
        catch {
            try check(attempt)
            if error as? NativeDesktopRTCError == .cleanupFailed {
                lastCameraFailure = error
                throw error
            }
            if error is CancellationError { mediaDirty = true; return }
            if (error as? NativeDesktopRTCError) == .permissionDenied || (error as? GuestCameraError) == .permissionDenied {
                lastCameraFailure = NativeDesktopRTCError.permissionDenied
            } else {
                lastCameraFailure = CameraUnavailableError()
            }
            cameraIntent = false
            snapshot.cameraOn = false
            snapshot.lastError = lastCameraFailure?.localizedDescription ?? L("The camera is unavailable. Audio can continue.")
            publish()
        }
        try check(attempt)
        if !cameraIntent { try await peer.setCamera(false) }
        try check(attempt)
        let mic = microphoneIntent
        guard await audio.setMicrophoneMuted(!mic) else { throw NativeDesktopRTCError.invalidResponse }
        try check(attempt)
        peer.setMicrophone(microphoneIntent && mic)
        try await peer.setScreenTrack(screenTrack)

        let localSDP = try await peer.renegotiateJitsiLocal { localOffer in
            jingleSDP.buildSyntheticAnswer(forLocalOfferSDP: localOffer)
        }
        try check(attempt)
        let (addedIQ, removedIQ) = jingleSDP.diffLocalVideoSources(fromLocalSDP: localSDP, to: jicofoFullJID)
        if let removedIQ { try await transport.send(removedIQ) }
        if let addedIQ { try await transport.send(addedIQ) }
        try? await sendLocalMUCPresence()

        snapshot.microphoneOn = microphoneIntent && peer.microphoneSending
        snapshot.cameraOn = cameraIntent && (peer.videoTrack != nil)
        snapshot.sharing = screenTrack != nil
        if snapshot.cameraOn { lastCameraFailure = nil }
        refresh()
        markConnected()
    }

    private struct CameraUnavailableError: LocalizedError {
        var errorDescription: String? { L("The camera is unavailable. Audio can continue.") }
    }

    private func startMeterIfNeeded() {
        guard meter == nil else { return }
        meter = Task { [weak self] in
            while let self, !Task.isCancelled {
                if self.microphoneIntent || self.snapshot.microphoneLevel != nil {
                    let level = await self.peer?.microphoneLevel()
                    if !Task.isCancelled, self.snapshot.microphoneLevel != level {
                        self.snapshot.microphoneLevel = level
                        self.publish()
                    }
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
                } else {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                }
            }
        }
    }

    private func check(_ attempt: UUID) throws {
        if supervisor.generation != attempt || Task.isCancelled || [.leaving, .left, .failed].contains(snapshot.phase) {
            throw CancellationError()
        }
    }

    private func markConnected() {
        guard jingleAccepted, mucJoined, let peer,
              [.connected, .completed].contains(peer.iceState) else { return }
        let previousPhase = snapshot.phase
        if snapshot.phase == .reconnecting || snapshot.phase == .lobby {
            snapshot.lastError = nil
        }
        snapshot.phase = .connected
        deadline?.cancel(); deadline = nil
        lobbyRetryTask?.cancel(); lobbyRetryTask = nil
        publish()
        if previousPhase != .connected {
            probeLog("external-connected", [
                "provider": kind.rawValue,
                "fromPhase": previousPhase.rawValue,
                "participants": snapshot.participants.count
            ])
            schedulePostConnectMicrophonePreparation()
        }
    }

    private func refresh() {
        let localID = bootstrap?.endpointID ?? "local"
        var people: [NativeDesktopParticipant] = []
        var videos: [NativeDesktopExternalVideo] = []

        for person in roster.values {
            let hasScreenTrack = trackMap.values.contains { $0.participantID == person.id && $0.isScreenShare && $0.active }
            let isSharing = hasScreenTrack || (!person.videoMuted && person.videoType == "desktop")
            let isCamera = !person.videoMuted && !isSharing
            people.append(.init(
                id: person.id,
                name: person.displayName,
                microphoneOn: !person.audioMuted,
                cameraOn: isCamera,
                sharing: isSharing,
                speaking: dominantSpeakerID == person.id
            ))
        }
        people.sort { $0.id < $1.id }
        people.insert(.init(
            id: localID,
            name: name,
            isLocal: true,
            microphoneOn: snapshot.microphoneOn,
            cameraOn: snapshot.cameraOn,
            sharing: snapshot.sharing,
            speaking: dominantSpeakerID == localID
        ), at: 0)

        for (mid, meta) in trackMap where meta.mediaKind == .video && meta.active {
            guard let track = receivedVideoTracks[mid] else { continue }
            let source: NativeDesktopVideoSource = meta.isScreenShare ? .screen : .camera
            let isVisible = (visibleParticipantIDs?.contains(meta.participantID) ?? true)
                && (source == .screen || demandCameras)
            NativeVideoTrackSinkQueue.setTrackEnabled(isVisible, on: track)
            videos.append(.init(
                id: "\(meta.participantID).\(source.rawValue).\(mid)",
                participantID: meta.participantID,
                source: source,
                track: track
            ))
        }

        snapshot.participants = people
        let sortedVideos = videos.sorted { $0.id < $1.id }
        if !NativeDesktopExternalVideo.listEquals(incomingVideo, sortedVideos) {
            incomingVideo = sortedVideos
            onVideo?(sortedVideos)
        }
        publish()
    }

    private func publish() {
        if lastPublishedSnapshot != snapshot {
            lastPublishedSnapshot = snapshot
            onState?(snapshot)
        }
        let nextSession = sessionSnapshot
        if lastPublishedSessionSnapshot != nextSession {
            lastPublishedSessionSnapshot = nextSession
            onSessionSnapshot?(nextSession)
        }
    }

    func recover(_ error: Error) {
        if ![.leaving, .left, .failed].contains(snapshot.phase) {
            probeLog("external-recover", [
                "provider": kind.rawValue,
                "phase": snapshot.phase.rawValue,
                "retryCount": supervisor.retries,
                "errorType": String(describing: type(of: error))
            ])
        }
        supervisor.scheduleRecovery(
            error: error,
            shouldIgnore: { [.leaving, .left, .failed].contains(snapshot.phase) },
            onInterrupt: { [weak self] _ in
                guard let self else { return }
                self.microphoneRevision &+= 1
                self.cameraRevision &+= 1
                self.snapshot.phase = .reconnecting
                self.snapshot.microphoneOn = false
                self.snapshot.cameraOn = false
                self.snapshot.sharing = false
                self.chatStore.canSend = false
                self.snapshot.lastError = L("Connection interrupted. Reconnecting…")
                self.publish()
                self.peer?.setMicrophone(false)
                self.audio?.suppressMicrophone()
            },
            closeConnections: { [weak self] in await self?.closeConnections() ?? true },
            restart: { [weak self] attempt in
                guard let self else { throw CancellationError() }
                try await self.startConnection(attempt)
                try self.check(attempt)
                self.startMeterIfNeeded()
            },
            onTerminalFailure: { [weak self] terminalError in await self?.fail(terminalError) },
            onRetryFailure: { [weak self] attempt, retryError in
                guard let self, self.supervisor.generation == attempt else { return }
                self.recover(retryError)
            }
        )
    }

    func closeConnections() async -> Bool {
        await supervisor.retireConnections { [self] in
            jingleAccepted = false
            mucJoined = false
            postConnectPreparationTask?.cancel(); postConnectPreparationTask = nil
            accessoryCapturePrepared = false
            lobbyRetryTask?.cancel(); lobbyRetryTask = nil
            deadline?.cancel(); deadline = nil
            mediaTask?.cancel(); let media = mediaTask; mediaTask = nil
            let tx = peer, xmpp = transport, colibriChannel = colibri, session = http
            let occ = mucOccupantJID.isEmpty ? nil : mucOccupantJID
            peer = nil; transport = nil; colibri = nil; http = nil
            tx?.setMicrophone(false)
            roster = [:]; trackMap = [:]; receivedVideoTracks = [:]; dominantSpeakerID = nil
            mucOccupantJID = ""; jicofoFullJID = ""; bootstrap = nil; jingleSDP = nil
            incomingVideo = []; onVideo?([]); onLocalCamera?(nil)
            sharedMeeting?.retireTracks()
            if !remoteAudioTracks.isEmpty { remoteAudioTracks = [:]; transcriptionHandler?([]) }
            colibriChannel?.close()
            let txClean = await tx?.close() ?? true
            await xmpp?.close(mucOccupantJID: occ)
            await media?.value
            session?.invalidateAndCancel()
            return txClean
        }
    }

    func fail(_ error: Error) async {
        supervisor.failureDuringShutdown = (error as? LocalizedError)?.errorDescription ?? L("The meeting connection failed. Try reconnecting.")
        _ = await leave()
    }
}
