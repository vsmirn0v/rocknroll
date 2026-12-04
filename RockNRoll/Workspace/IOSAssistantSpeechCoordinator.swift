import AVFoundation
import Combine
import ConferenceCore
import Foundation
import MeetingEngine
import Speech
import UIKit

/// Coordinates hands-free "Рок / Rock" wake-word capture, push-to-talk, and immediate
/// spoken dictation on iOS without creating competing audio sessions during active calls.
@MainActor final class IOSAssistantSpeechCoordinator: ObservableObject {
    enum Mode: Equatable {
        case idle
        case wakeListening
        case pushToTalk
        case dictating
    }

    enum PushToTalkStartError: Equatable {
        case alreadyActive
        case microphoneDenied
        case audioBusy
        case audioUnavailable
    }

    @Published private(set) var mode: Mode = .idle {
        didSet { syncCaptureMode() }
    }
    @Published private(set) var wakeArmed = false
    @Published private(set) var livePartialText = ""
    @Published private(set) var lastHeardCommand: String?
    @Published private(set) var isSpeakingResponse = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var blockedMessage: String?
    @Published private(set) var lastStartFailure: PushToTalkStartError?

    private let processor = IOSAssistantAudioProcessor()
    private let foregroundTap: IOSForegroundAudioTapController
    private let wakeStartSettleDelay: Duration
    private let routeChangeDebounce: Duration
    private var wakeDetector = AssistantWakeDetector(armWindowSeconds: 5.0)
    private var wakeArmExpiryTask: Task<Void, Never>?
    private var wakeEvalTask: Task<Void, Never>?
    private var refreshDebounceTask: Task<Void, Never>?
    private var foregroundTapStartTask: Task<Void, Never>?
    private var stateGeneration = 0
    private var sharedObserverInstalled = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []

    private var dictationOnPartial: ((String) -> Void)?
    private var dictationOnFinal: ((String) -> Void)?
    private var dictationSamples: [Float] = []
    private var pttSamples: [Float] = []

    var isForegroundActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    var isInCall: () -> Bool = { false }
    var isAnyMicUnmuted: () -> Bool = { false }
    var isAudioConflictActive: () -> Bool = { false }
    var isMicrophoneAuthorized: () -> Bool = { AVAudioApplication.shared.recordPermission == .granted }
    var isWakeWordEnabled: () -> Bool = { IOSVoiceStore.shared.wakeWordEnabled }
    var isVoicePreviewPlaying: () -> Bool = { IOSVoicePreviewPlayer.shared.isPlaying }
    var onWakeCommand: ((String) async -> Void)?

    // Test hooks
    var transcribeOverride: (([Float]) async -> String?)?
    var requestAudioPermissionsOverride: (() async -> Bool)?
    var isTestingEnvironment: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
        NSClassFromString("XCTestCase") != nil

    init(
        foregroundTap: IOSForegroundAudioTapController = IOSForegroundAudioTapController(),
        wakeStartSettleDelay: Duration = .milliseconds(250),
        routeChangeDebounce: Duration = .milliseconds(150)
    ) {
        self.foregroundTap = foregroundTap
        self.wakeStartSettleDelay = wakeStartSettleDelay
        self.routeChangeDebounce = routeChangeDebounce
        processor.onCompletedSegment = { [weak self] samples in
            Task { @MainActor [weak self] in
                await self?.handleCompletedSegment(samples)
            }
        }
        processor.onSamplesChunk = { [weak self] samples in
            Task { @MainActor [weak self] in
                self?.appendCapturedSamples(samples)
            }
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        wakeArmExpiryTask?.cancel()
        wakeEvalTask?.cancel()
        refreshDebounceTask?.cancel()
        foregroundTapStartTask?.cancel()
        foregroundTap.stop(deactivateSession: true)
        if sharedObserverInstalled {
            sharedObserverInstalled = false
            Task { @MainActor in
                SharedAudioEngine.shared.setAssistantInputObserver(nil)
            }
        }
    }

    func startObservingEnvironment() {
        guard !isTestingEnvironment, observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh(debounce: .zero) }
        })
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelScheduledRefresh()
                self?.refreshState()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = typeRaw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .began {
                    self.cancelScheduledRefresh()
                    self.stopForegroundTap()
                }
                self.refreshState()
            }
        })
        let routeDebounce = routeChangeDebounce
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh(debounce: routeDebounce) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelScheduledRefresh()
                self.stopForegroundTap()
                self.refreshState()
            }
        })
        IOSVoiceStore.shared.$wakeWordEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleRefresh(debounce: .zero) }
            }
            .store(in: &cancellables)
        IOSVoicePreviewPlayer.shared.$isPlaying
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleRefresh(debounce: .zero) }
            }
            .store(in: &cancellables)
        refreshState()
    }

    func setSpeakingResponse(_ speaking: Bool) {
        guard isSpeakingResponse != speaking else { return }
        isSpeakingResponse = speaking
        if speaking {
            processor.resetVAD()
        }
        refreshState()
    }

    func requestAudioPermissionsIfNeeded() async -> Bool {
        if let requestAudioPermissionsOverride {
            let granted = await requestAudioPermissionsOverride()
            permissionDenied = !granted
            refreshState()
            return granted
        }
        let granted: Bool
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            granted = true
        case .undetermined:
            granted = await AVAudioApplication.requestRecordPermission()
        case .denied:
            granted = false
        @unknown default:
            granted = false
        }
        permissionDenied = !granted
        if granted && IOSListenModelStore.shared.installedGigaAMDirectoryIfReady() == nil
            && SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await Self.requestSpeechAuthorization()
        }
        refreshState()
        return granted
    }

    private func scheduleRefresh(debounce: Duration) {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { @MainActor [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard let self, !Task.isCancelled else { return }
            self.refreshDebounceTask = nil
            self.refreshState()
        }
    }

    private func cancelScheduledRefresh() {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = nil
    }

    func refreshState() {
        guard !isTestingEnvironment else { return }
        if mode == .pushToTalk || mode == .dictating { return }

        let inCall = isInCall()
        let micUnmuted = isAnyMicUnmuted()
        let foreground = isForegroundActive()
        let micAuthorized = isMicrophoneAuthorized()
        let wantsWake = isWakeWordEnabled()
            && foreground
            && !micUnmuted
            && !isSpeakingResponse
            && !isVoicePreviewPlaying()
            && !isAudioConflictActive()
            && micAuthorized

        if wantsWake {
            beginWakeListening(inCall: inCall)
        } else {
            stopWakeListening()
        }
    }

    private func beginWakeListening(inCall: Bool) {
        if mode != .wakeListening {
            stateGeneration += 1
            mode = .wakeListening
            processor.resetVAD()
        }
        let gen = stateGeneration
        if inCall {
            stopForegroundTap()
            SharedAudioEngine.shared.setAssistantWakeListening(true)
            installSharedObserverIfNeeded()
            Task { @MainActor [weak self] in
                guard let self, self.mode == .wakeListening, self.stateGeneration == gen else { return }
                _ = await SharedAudioEngine.shared.ensureMutedAssistantCapture()
            }
        } else {
            SharedAudioEngine.shared.setAssistantWakeListening(false)
            removeSharedObserver()
            guard !foregroundTap.isRunning, foregroundTapStartTask == nil else { return }
            let settleDelay = wakeStartSettleDelay
            foregroundTapStartTask = Task { @MainActor [weak self] in
                guard let self else { return }
                if settleDelay > .zero {
                    try? await Task.sleep(for: settleDelay)
                }
                guard !Task.isCancelled else { return }
                guard self.mode == .wakeListening,
                      self.stateGeneration == gen,
                      !self.isInCall(),
                      !self.isAudioConflictActive() else {
                    self.foregroundTapStartTask = nil
                    return
                }
                _ = await self.startForegroundTapIfNeeded(
                    expectedMode: .wakeListening,
                    expectedGeneration: gen
                )
                if !Task.isCancelled, self.stateGeneration == gen {
                    self.foregroundTapStartTask = nil
                }
            }
        }
    }

    private func stopWakeListening() {
        stateGeneration += 1
        if mode == .wakeListening {
            mode = .idle
        }
        wakeArmed = false
        wakeDetector.reset()
        wakeArmExpiryTask?.cancel()
        wakeArmExpiryTask = nil
        livePartialText = ""
        if mode == .idle {
            SharedAudioEngine.shared.setAssistantWakeListening(false)
            stopForegroundTap()
            removeSharedObserver()
        }
    }

    // MARK: - Dictation (e.g. Participate Goal)

    func startDictation(onPartial: @escaping (String) -> Void, onFinal: @escaping (String) -> Void) {
        guard mode != .pushToTalk else { return }
        foregroundTapStartTask?.cancel()
        foregroundTapStartTask = nil
        stateGeneration += 1
        let gen = stateGeneration
        wakeArmed = false
        wakeDetector.reset()
        wakeArmExpiryTask?.cancel()
        wakeArmExpiryTask = nil
        dictationOnPartial = onPartial
        dictationOnFinal = onFinal
        dictationSamples = processor.snapshotPreRoll(maxSamples: 8_000)
        livePartialText = ""
        blockedMessage = nil
        mode = .dictating
        processor.resetVAD()

        guard !isTestingEnvironment else { return }
        if isInCall() && isAnyMicUnmuted() {
            blockedMessage = L("Mute your call microphone to dictate context.")
            stopDictation(commit: false)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.mode == .dictating, self.stateGeneration == gen else { return }
            let granted = await self.requestAudioPermissionsIfNeeded()
            guard granted, self.mode == .dictating, self.stateGeneration == gen else {
                self.stopDictation(commit: false)
                return
            }
            if self.isInCall() && self.isAnyMicUnmuted() {
                self.blockedMessage = L("Mute your call microphone to dictate context.")
                self.stopDictation(commit: false)
            } else if self.isInCall() && !self.isAnyMicUnmuted() {
                self.installSharedObserverIfNeeded()
                SharedAudioEngine.shared.setAssistantWakeListening(true)
                let ok = await SharedAudioEngine.shared.ensureMutedAssistantCapture()
                guard self.mode == .dictating, self.stateGeneration == gen else { return }
                if !ok {
                    _ = await self.startForegroundTapIfNeeded(
                        expectedMode: .dictating,
                        expectedGeneration: gen
                    )
                }
            } else if !self.isInCall() {
                _ = await self.startForegroundTapIfNeeded(
                    expectedMode: .dictating,
                    expectedGeneration: gen
                )
            }
        }
    }

    func stopDictation(commit: Bool = true) {
        guard mode == .dictating else { return }
        stateGeneration += 1
        let samples = dictationSamples
        let onFinal = dictationOnFinal
        dictationOnPartial = nil
        dictationOnFinal = nil
        dictationSamples.removeAll()
        livePartialText = ""
        mode = .idle
        SharedAudioEngine.shared.setAssistantWakeListening(false)
        stopForegroundTap()
        removeSharedObserver()
        refreshState()

        guard commit, samples.count >= 3_200, let onFinal else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let text = await self.transcribeSamples(samples)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                onFinal(text)
            }
        }
    }

    // MARK: - Push-to-Talk Capture

    func beginPushToTalkCapture() async -> Bool {
        guard mode != .pushToTalk else {
            lastStartFailure = .alreadyActive
            return false
        }
        lastStartFailure = nil
        if !isTestingEnvironment {
            let ok = await requestAudioPermissionsIfNeeded()
            guard ok else {
                lastStartFailure = .microphoneDenied
                return false
            }
            if isAudioConflictActive() {
                lastStartFailure = .audioBusy
                return false
            }
        }
        if mode == .dictating {
            stopDictation(commit: false)
        }
        foregroundTapStartTask?.cancel()
        foregroundTapStartTask = nil
        stateGeneration += 1
        let gen = stateGeneration
        wakeArmed = false
        wakeDetector.reset()
        wakeArmExpiryTask?.cancel()
        wakeArmExpiryTask = nil
        pttSamples = processor.snapshotPreRoll(maxSamples: 8_000)
        mode = .pushToTalk
        processor.resetVAD()

        guard !isTestingEnvironment else { return true }
        if isInCall() && !isAnyMicUnmuted() {
            SharedAudioEngine.shared.setAssistantWakeListening(true)
            installSharedObserverIfNeeded()
            let sharedOK = await SharedAudioEngine.shared.ensureMutedAssistantCapture()
            guard mode == .pushToTalk, stateGeneration == gen else {
                lastStartFailure = .audioBusy
                refreshState()
                return false
            }
            if sharedOK { return true }
        }
        let started = await startForegroundTapIfNeeded(
            expectedMode: .pushToTalk,
            expectedGeneration: gen
        )
        guard mode == .pushToTalk, stateGeneration == gen else {
            return false
        }
        if !started {
            mode = .idle
            lastStartFailure = isAudioConflictActive() ? .audioBusy : .audioUnavailable
            refreshState()
        }
        return started
    }

    func finishPushToTalkCapture() -> [Float] {
        guard mode == .pushToTalk else { return [] }
        stateGeneration += 1
        let collected = pttSamples
        pttSamples.removeAll()
        stopForegroundTap()
        removeSharedObserver()
        mode = .idle
        refreshState()
        return collected
    }

    // MARK: - Test Injection

    func processSampleChunkForTesting(_ samples16k: [Float]) async {
        appendCapturedSamples(samples16k)
        let segments = processor.appendTestSamples(samples16k)
        for seg in segments {
            await handleCompletedSegment(seg)
        }
    }

    @discardableResult
    func processTranscriptForTesting(_ text: String, isFinal: Bool = true, now: Date = Date()) async -> AssistantWakeDetector.Outcome {
        let outcome = wakeDetector.consume(transcript: text, isFinal: isFinal, now: now)
        await applyWakeOutcome(outcome)
        return outcome
    }

    // MARK: - Private Pipeline

    private func appendCapturedSamples(_ samples: [Float]) {
        switch mode {
        case .dictating:
            if dictationSamples.count < 16_000 * 30 {
                dictationSamples.append(contentsOf: samples)
            }
        case .pushToTalk:
            if pttSamples.count < 16_000 * 30 {
                pttSamples.append(contentsOf: samples)
            }
        case .wakeListening, .idle:
            break
        }
    }

    private func syncCaptureMode() {
        processor.setCapturesRawChunks(mode == .dictating || mode == .pushToTalk)
    }

    private func handleCompletedSegment(_ samples: [Float]) async {
        guard samples.count >= 3_200 else { return }
        switch mode {
        case .dictating:
            guard !isSpeakingResponse else { return }
            let partialGen = stateGeneration
            let onFinal = dictationOnFinal
            let accumulated = dictationSamples.count >= 3_200 ? dictationSamples : samples
            guard let text = await transcribeSamples(accumulated)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, mode == .dictating, stateGeneration == partialGen else { return }
            livePartialText = text
            stopDictation(commit: false)
            onFinal?(text)
        case .wakeListening:
            guard !isSpeakingResponse else { return }
            let previous = wakeEvalTask
            let task = Task { @MainActor [weak self] in
                _ = await previous?.value
                guard let self, !Task.isCancelled, self.mode == .wakeListening, !self.isSpeakingResponse else { return }
                guard let text = await self.transcribeSamples(samples)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return }
                guard self.mode == .wakeListening, !self.isSpeakingResponse else { return }
                let outcome = self.wakeDetector.consume(transcript: text, isFinal: true, now: Date())
                await self.applyWakeOutcome(outcome)
            }
            wakeEvalTask = task
            await task.value
        case .pushToTalk, .idle:
            break
        }
    }

    private func applyWakeOutcome(_ outcome: AssistantWakeDetector.Outcome) async {
        switch outcome {
        case .ignored:
            wakeArmed = false
            livePartialText = ""
        case .armed(let until):
            wakeArmed = true
            livePartialText = L("Listening…")
            wakeArmExpiryTask?.cancel()
            let delay = max(0.1, until.timeIntervalSinceNow)
            wakeArmExpiryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                if !self.wakeDetector.isArmed(at: Date()) {
                    self.wakeArmed = false
                    self.livePartialText = ""
                }
            }
        case .triggered(let command):
            wakeArmed = false
            wakeArmExpiryTask?.cancel()
            wakeArmExpiryTask = nil
            livePartialText = command
            lastHeardCommand = command
            await onWakeCommand?(command)
        }
    }

    func transcribeSamples(_ samples: [Float]) async -> String? {
        if let transcribeOverride {
            return await transcribeOverride(samples)
        }
        let store = IOSListenModelStore.shared
        let backend = store.effectiveBackend()
        if backend == .gigaamV4CoreMLInt8,
           let dirV4 = store.installedGigaAMV4DirectoryIfReady(),
           let recognizer = try? await CoreMLGigaAMV4Recognizer.acquireShared(directory: dirV4) {
            defer { CoreMLGigaAMV4Recognizer.releaseShared(directory: dirV4) }
            if let trimmed = await Self.transcribeWithGigaAM(recognizer, samples: samples) {
                return trimmed
            }
        }
        if backend != .appleSpeech,
           let gigaamDir = store.installedGigaAMDirectoryIfReady(),
           let recognizer = try? await CoreMLGigaAMRecognizer.acquireShared(directory: gigaamDir) {
            defer { CoreMLGigaAMRecognizer.releaseShared(directory: gigaamDir) }
            if let trimmed = await Self.transcribeWithGigaAM(recognizer, samples: samples) {
                return trimmed
            }
        }
        return await Self.transcribeWithAppleSpeech(samples)
    }

    private static func transcribeWithGigaAM(_ recognizer: any IOSGigaAMTranscribing, samples: [Float]) async -> String? {
        let trimmed = try? await Task.detached(priority: .userInitiated) {
            try recognizer.transcribe(samples16k: samples)
        }.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func installSharedObserverIfNeeded() {
        guard !sharedObserverInstalled else { return }
        sharedObserverInstalled = true
        let processor = self.processor
        SharedAudioEngine.shared.setAssistantInputObserver { buffer in
            processor.enqueueShared(buffer)
        }
    }

    private func removeSharedObserver() {
        guard sharedObserverInstalled else { return }
        sharedObserverInstalled = false
        SharedAudioEngine.shared.setAssistantInputObserver(nil)
    }

    @discardableResult
    private func startForegroundTapIfNeeded(expectedMode: Mode, expectedGeneration: Int) async -> Bool {
        guard !isInCall(), !isAudioConflictActive() else {
            return false
        }
        let processor = self.processor
        let started = await foregroundTap.start { buffer in
            processor.enqueueShared(buffer)
        }
        guard mode == expectedMode,
              stateGeneration == expectedGeneration,
              !isInCall(),
              !isAudioConflictActive() else {
            if started {
                foregroundTap.stop(deactivateSession: !isInCall())
            }
            return false
        }
        return started
    }

    private func stopForegroundTap() {
        foregroundTapStartTask?.cancel()
        foregroundTapStartTask = nil
        foregroundTap.stop(deactivateSession: !isInCall())
    }

    private static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private static func transcribeWithAppleSpeech(_ samples: [Float]) async -> String? {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            let ok = await requestSpeechAuthorization()
            guard ok else { return nil }
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return nil }
        let locale = IOSListenModelStore.shared.language.locale
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: IOSPCM16kConverter.targetFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst.initialize(from: base, count: samples.count)
                }
            }
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.append(buffer)
        request.endAudio()

        return await withCheckedContinuation { continuation in
            var resumed = false
            var timeoutTask: Task<Void, Never>?
            let lock = NSLock()
            func finish(_ value: String?) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                let timer = timeoutTask
                timeoutTask = nil
                lock.unlock()
                timer?.cancel()
                continuation.resume(returning: value)
            }
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    finish(result.bestTranscription.formattedString)
                } else if error != nil {
                    finish(nil)
                }
            }
            let timer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                task.cancel()
                finish(nil)
            }
            lock.lock()
            if resumed {
                timer.cancel()
            } else {
                timeoutTask = timer
            }
            lock.unlock()
        }
    }
}

private final class IOSAssistantAudioProcessor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ios.assistant.speech.audio", qos: .userInitiated)
    private let lock = NSLock()
    private let converter = IOSPCM16kConverter()
    private var vad = IOSVoiceActivityDetector()
    private var preRoll: [Float] = []
    private let preRollLimit = 24_000
    private var capturesRawChunks = false

    var onCompletedSegment: (([Float]) -> Void)?
    var onSamplesChunk: (([Float]) -> Void)?

    func setCapturesRawChunks(_ enabled: Bool) {
        lock.lock()
        capturesRawChunks = enabled
        lock.unlock()
    }

    func resetVAD() {
        lock.lock()
        vad = IOSVoiceActivityDetector()
        lock.unlock()
    }

    func snapshotPreRoll(maxSamples: Int) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        if preRoll.count <= maxSamples { return preRoll }
        return Array(preRoll.suffix(maxSamples))
    }

    func enqueueShared(_ buffer: AVAudioPCMBuffer) {
        guard let copied = MeetingAudioSink.copy(buffer) else { return }
        let converter = self.converter
        queue.async { [weak self] in
            guard let self else { return }
            let mono16k = converter.convert(copied)
            guard !mono16k.isEmpty else { return }
            self.ingest(mono16k)
        }
    }

    func appendTestSamples(_ samples16k: [Float]) -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        appendPreRollLocked(samples16k)
        return vad.append(samples16k).map(\.samples)
    }

    private func ingest(_ samples: [Float]) {
        let shouldForwardChunks: Bool
        let segments: [IOSVoiceActivityDetector.CompletedSegment]
        lock.lock()
        shouldForwardChunks = capturesRawChunks
        appendPreRollLocked(samples)
        segments = vad.append(samples)
        lock.unlock()
        if shouldForwardChunks {
            onSamplesChunk?(samples)
        }
        for segment in segments {
            onCompletedSegment?(segment.samples)
        }
    }

    private func appendPreRollLocked(_ samples: [Float]) {
        preRoll.append(contentsOf: samples)
        if preRoll.count > preRollLimit {
            preRoll.removeFirst(preRoll.count - preRollLimit)
        }
    }
}

/// Serializes iOS foreground `AVAudioSession` and `AVAudioEngine` tap setup/teardown
/// on a dedicated background queue so `@MainActor` never blocks on CoreAudio HAL work.
final class IOSForegroundAudioTapController: @unchecked Sendable {
    struct Backend: @unchecked Sendable {
        var start: @Sendable (@escaping @Sendable (AVAudioPCMBuffer) -> Void, @escaping @Sendable () -> Bool) -> Bool
        var stop: @Sendable (_ deactivateSession: Bool) -> Void

        static func live() -> Backend {
            final class LiveState: @unchecked Sendable {
                var engine: AVAudioEngine?
                var activatedSession = false
            }
            let state = LiveState()
            return Backend(
                start: { onBuffer, isCurrent in
                    if state.engine != nil { return true }
                    let session = AVAudioSession.sharedInstance()
                    try? session.setCategory(
                        .playAndRecord,
                        mode: .default,
                        options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
                    )
                    try? session.setActive(true)
                    state.activatedSession = true

                    let engine = AVAudioEngine()
                    let input = engine.inputNode
                    let format = input.outputFormat(forBus: 0)
                    guard format.channelCount > 0, format.sampleRate > 0 else {
                        if isCurrent(), state.activatedSession {
                            state.activatedSession = false
                            try? session.setActive(false, options: .notifyOthersOnDeactivation)
                        }
                        return false
                    }

                    input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
                        onBuffer(buffer)
                    }
                    do {
                        engine.prepare()
                        try engine.start()
                        state.engine = engine
                        return true
                    } catch {
                        input.removeTap(onBus: 0)
                        if isCurrent(), state.activatedSession {
                            state.activatedSession = false
                            try? session.setActive(false, options: .notifyOthersOnDeactivation)
                        }
                        return false
                    }
                },
                stop: { deactivateSession in
                    if let engine = state.engine {
                        engine.inputNode.removeTap(onBus: 0)
                        engine.stop()
                        state.engine = nil
                    }
                    if state.activatedSession {
                        state.activatedSession = false
                        if deactivateSession {
                            try? AVAudioSession.sharedInstance().setActive(
                                false,
                                options: .notifyOthersOnDeactivation
                            )
                        }
                    }
                }
            )
        }
    }

    private let queue = DispatchQueue(
        label: "dev.vsmirn0v.conferenceguest.ios-assistant-audio",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private let backend: Backend
    private var operationToken: UInt64 = 0
    private var runningState = false
    private var startedOrPending = false

    init(backend: Backend = .live()) {
        self.backend = backend
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runningState
    }

    private func isTokenCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return operationToken == token
    }

    private func beginStartToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        operationToken &+= 1
        startedOrPending = true
        return operationToken
    }

    private func finishStart(token: UInt64, started: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let stillCurrent = operationToken == token
        let active = started && stillCurrent
        if stillCurrent {
            runningState = active
            startedOrPending = active
        }
        return active
    }

    private func takeStopTokenIfNeeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard startedOrPending || runningState else { return false }
        operationToken &+= 1
        runningState = false
        startedOrPending = false
        return true
    }

    private func clearRunningState() {
        lock.lock()
        runningState = false
        lock.unlock()
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) async -> Bool {
        let token = beginStartToken()

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.isTokenCurrent(token) else {
                    if let self {
                        _ = self.finishStart(token: token, started: false)
                    }
                    continuation.resume(returning: false)
                    return
                }
                let started = self.backend.start(onBuffer) { [weak self] in
                    self?.isTokenCurrent(token) ?? false
                }
                let active = self.finishStart(token: token, started: started)
                continuation.resume(returning: active)
            }
        }
    }

    func stop(deactivateSession: Bool) {
        guard takeStopTokenIfNeeded() else { return }

        let backend = self.backend
        queue.async { [weak self] in
            backend.stop(deactivateSession)
            self?.clearRunningState()
        }
    }
}
