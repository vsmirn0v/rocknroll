import Accelerate
import AVFoundation
import Combine
import Foundation
import SherpaOnnxKit

/// Who the meeting service says is speaking, over time. A mixed audio stream
/// has no speaker; an utterance is given to the participant whose speaking
/// intervals cover most of it, when that covers at least `minimumShare`.
struct SpeakingTimeline: Equatable {
    static let retention: TimeInterval = 300
    /// Speaking signals arrive late and coarse; intervals are widened by this much.
    static let padding: TimeInterval = 0.5
    static let minimumShare = 0.5
    private(set) var closed: [String: [ClosedRange<Date>]] = [:]
    private(set) var open: [String: Date] = [:]

    mutating func observe(speaking: Set<String>, at time: Date) {
        for id in speaking where open[id] == nil { open[id] = time }
        for (id, start) in open where !speaking.contains(id) {
            closed[id, default: []].append(start...max(start, time)); open[id] = nil
        }
        let cutoff = time.addingTimeInterval(-Self.retention)
        for id in closed.keys { closed[id]?.removeAll { $0.upperBound < cutoff } }
        closed = closed.filter { !$0.value.isEmpty }
    }

    /// The participant who most likely said `start...end`, or nil when no one
    /// clearly did (no signal, or two people equally).
    func speaker(start: Date, end: Date, now: Date = Date()) -> String? {
        let length = end.timeIntervalSince(start)
        guard length > 0 else { return nil }
        var shares: [(String, Double)] = []
        for id in Set(closed.keys).union(open.keys) {
            var ranges = closed[id] ?? []
            if let begun = open[id] { ranges.append(begun...max(begun, now)) }
            let covered = ranges.reduce(0.0) { total, range in
                let from = max(start, range.lowerBound.addingTimeInterval(-Self.padding))
                let to = min(end, range.upperBound.addingTimeInterval(Self.padding))
                return total + max(0, to.timeIntervalSince(from))
            }
            shares.append((id, min(1, covered / length)))
        }
        let ranked = shares.sorted { $0.1 > $1.1 }
        guard let best = ranked.first, best.1 >= Self.minimumShare else { return nil }
        if ranked.count > 1, ranked[1].1 >= best.1 - 0.05 { return nil }
        return best.0
    }
}

/// A listen model ready to run: through sherpa-onnx on the CPU, or as native Core ML
/// (the encoder on the Neural Engine).
enum ListenRecognizerModel: Equatable, Sendable {
    case sherpa(SherpaRecognizerModel)
    case coreMLGigaAM(CoreMLGigaAMModel)
    case coreMLGigaAMV4(CoreMLGigaAMV4Model)

    var prefersNeuralEngine: Bool {
        switch self {
        case .sherpa: return false
        case .coreMLGigaAM(let m): return m.computeUnits == .cpuAndNeuralEngine
        case .coreMLGigaAMV4(let m): return m.computeUnits == .cpuAndNeuralEngine
        }
    }

    func cpuFallbackModel() -> ListenRecognizerModel? {
        switch self {
        case .sherpa:
            return nil
        case .coreMLGigaAM(var m):
            guard m.computeUnits == .cpuAndNeuralEngine else { return nil }
            m.computeUnits = .cpuOnly
            return .coreMLGigaAM(m)
        case .coreMLGigaAMV4(var m):
            guard m.computeUnits == .cpuAndNeuralEngine else { return nil }
            m.computeUnits = .cpuOnly
            return .coreMLGigaAMV4(m)
        }
    }
}

enum LocalSpeechRecognizerPhase: Equatable, Sendable {
    case unloaded, loading, loaded, unloading, failed
}

/// The recognizer's public lifecycle. `preparedModel` remains after a successful
/// ANE warm-up even when residency is released, so Ready and Loaded stay distinct.
struct LocalSpeechRecognizerRuntimeSnapshot: Equatable, Sendable {
    var model: ListenRecognizerModel?
    var phase: LocalSpeechRecognizerPhase = .unloaded
    var preparedModel: ListenRecognizerModel?
    var fallbackReadyModel: ListenRecognizerModel?
    var usingFallback = false
    var users = 0
    var activeDecodes = 0
    var lastLoadSeconds: TimeInterval = 0
    var error: String?
}

enum SpeechWorkerError: LocalizedError, Equatable {
    case unavailable
    case timedOut
    case interrupted
    case protocolFailure
    case remote(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Speech worker executable unavailable."
        case .timedOut: return "Speech worker timed out."
        case .interrupted: return "Speech worker was interrupted."
        case .protocolFailure: return "Speech worker protocol failure."
        case .remote(let message): return message
        }
    }
}

struct SpeechWorkerOutput: Sendable {
    var text: String?
    var loadSeconds: TimeInterval
    var decodeSeconds: TimeInterval
    var memoryBytes: UInt64?
}

protocol SpeechWorkerConnection: AnyObject, Sendable {
    var pid: Int32 { get }
    func ping(timeout: TimeInterval) throws
    @discardableResult func prepare(_ model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput
    func transcribe(_ samples: [Float], model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput
    func interrupt()
    func stop()
}

/// Out-of-process CoreML ANE worker (`RockSpeechWorker`) so cold E5 specialization
/// never locks the main app's CoreML asset factory and can be terminated in 0 ms when
/// a meeting starts.
final class SpeechWorkerProcess: SpeechWorkerConnection, @unchecked Sendable {
    static let name = "RockSpeechWorker"

    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private let ioLock = NSLock()
    private let stateLock = NSLock()
    private var currentOperation: UUID?
    private var interruption: SpeechWorkerError?

    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: name)) throws {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SpeechWorkerError.unavailable
        }
        let toChild = Pipe()
        let fromChild = Pipe()
        input = toChild.fileHandleForWriting
        output = fromChild.fileHandleForReading
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) >= 0 else {
            throw SpeechWorkerError.unavailable
        }
        process.executableURL = executable
        process.standardInput = toChild
        process.standardOutput = fromChild
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            throw SpeechWorkerError.unavailable
        }
    }

    deinit {
        interrupt(timedOut: false)
        let proc = process
        if proc.isRunning {
            DispatchQueue.global(qos: .utility).async {
                proc.waitUntilExit()
            }
        }
    }

    var pid: Int32 { process.processIdentifier }

    func ping(timeout: TimeInterval = 5) throws {
        _ = try exchange(.init(operation: .ping), samples: nil, timeout: timeout)
    }

    @discardableResult
    func prepare(_ model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
        guard let request = model.toWorkerRequest(operation: .prepare) else {
            throw SpeechWorkerError.unavailable
        }
        return try exchange(request, samples: nil, timeout: timeout)
    }

    func transcribe(_ samples: [Float], model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
        guard let request = model.toWorkerRequest(operation: .transcribe, sampleCount: samples.count) else {
            throw SpeechWorkerError.unavailable
        }
        return try exchange(request, samples: samples, timeout: timeout)
    }

    func interrupt() {
        interrupt(timedOut: false)
    }

    func stop() {
        interrupt(timedOut: false)
        ioLock.withLock {
            if process.isRunning {
                process.waitUntilExit()
            }
            try? input.close()
            try? output.close()
        }
    }

    private func interrupt(timedOut: Bool, operation: UUID? = nil) {
        stateLock.lock()
        guard interruption == nil, operation == nil || currentOperation == operation else {
            stateLock.unlock()
            return
        }
        interruption = timedOut ? .timedOut : .interrupted
        let running = process.isRunning
        let childPID = process.processIdentifier
        stateLock.unlock()
        if running, childPID > 0 {
            kill(childPID, SIGKILL)
        }
    }

    private func exchange(_ request: SpeechWorkerWire.Request, samples: [Float]?, timeout: TimeInterval) throws -> SpeechWorkerOutput {
        try ioLock.withLock {
            let opID = UUID()
            stateLock.lock()
            if let existing = interruption {
                stateLock.unlock()
                throw existing
            }
            currentOperation = opID
            stateLock.unlock()

            let watchdog = DispatchWorkItem { [weak self] in
                self?.interrupt(timedOut: true, operation: opID)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.01, timeout), execute: watchdog)
            defer {
                watchdog.cancel()
                stateLock.lock()
                if currentOperation == opID { currentOperation = nil }
                stateLock.unlock()
            }

            do {
                let encoded = try JSONEncoder().encode(request)
                try SpeechWorkerWire.write(encoded, to: input, limit: SpeechWorkerWire.controlLimit)
                if let samples {
                    let pcm = samples.withUnsafeBytes { Data($0) }
                    if !pcm.isEmpty {
                        try input.write(contentsOf: pcm)
                    }
                }
                guard let responseData = try SpeechWorkerWire.read(from: output, limit: SpeechWorkerWire.controlLimit) else {
                    throw SpeechWorkerError.protocolFailure
                }
                let response = try JSONDecoder().decode(SpeechWorkerWire.Response.self, from: responseData)
                if let activeInterruption = stateLock.withLock({ interruption }) {
                    throw activeInterruption
                }
                guard response.ok else {
                    throw SpeechWorkerError.remote(response.error ?? "Speech worker failed")
                }
                return SpeechWorkerOutput(
                    text: response.text,
                    loadSeconds: response.loadSeconds ?? 0,
                    decodeSeconds: response.decodeSeconds ?? 0,
                    memoryBytes: response.memoryBytes
                )
            } catch {
                if let activeInterruption = stateLock.withLock({ interruption }) {
                    throw activeInterruption
                }
                throw error
            }
        }
    }
}

/// Test adapter that runs an injected `RecognizerLoader` with interruptible timeout semantics.
private final class LoaderSpeechWorkerConnection: SpeechWorkerConnection, @unchecked Sendable {
    private let loader: LocalSpeechRecognizer.RecognizerLoader
    private let lock = NSLock()
    private var interrupted = false
    private var activeSemaphore: DispatchSemaphore?
    private var loadedModel: ListenRecognizerModel?
    private var recognizer: (([Float]) throws -> String)?

    init(loader: @escaping LocalSpeechRecognizer.RecognizerLoader) {
        self.loader = loader
    }

    var pid: Int32 { 0 }

    func ping(timeout: TimeInterval) throws {}

    @discardableResult
    func prepare(_ model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
        if lock.withLock({ loadedModel == model && recognizer != nil }) {
            return SpeechWorkerOutput(text: nil, loadSeconds: 0, decodeSeconds: 0, memoryBytes: nil)
        }
        let started = ProcessInfo.processInfo.systemUptime
        let done = DispatchSemaphore(value: 0)
        lock.withLock { activeSemaphore = done }
        final class Box: @unchecked Sendable {
            var result: Result<(([Float]) throws -> String), Error>?
        }
        let box = Box()
        DispatchQueue.global(qos: .utility).async { [loader] in
            box.result = Result { try loader(model) }
            done.signal()
        }
        let waited = done.wait(timeout: .now() + max(0.01, timeout))
        lock.withLock {
            if activeSemaphore === done { activeSemaphore = nil }
        }
        if lock.withLock({ interrupted }) {
            throw SpeechWorkerError.interrupted
        }
        if waited == .timedOut {
            throw SpeechWorkerError.timedOut
        }
        let fn = try box.result!.get()
        lock.withLock {
            loadedModel = model
            recognizer = fn
        }
        return SpeechWorkerOutput(
            text: nil,
            loadSeconds: ProcessInfo.processInfo.systemUptime - started,
            decodeSeconds: 0,
            memoryBytes: nil
        )
    }

    func transcribe(_ samples: [Float], model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
        _ = try prepare(model, timeout: timeout)
        guard let fn = lock.withLock({ recognizer }) else {
            throw SpeechWorkerError.unavailable
        }
        let started = ProcessInfo.processInfo.systemUptime
        let text = try fn(samples)
        return SpeechWorkerOutput(
            text: text,
            loadSeconds: 0,
            decodeSeconds: ProcessInfo.processInfo.systemUptime - started,
            memoryBytes: nil
        )
    }

    func interrupt() {
        let sem: DispatchSemaphore? = lock.withLock {
            interrupted = true
            return activeSemaphore
        }
        sem?.signal()
    }

    func stop() {
        interrupt()
    }
}

/// One recognizer for every meeting. Utterances run one at a time on a utility
/// queue; when more than `maxPendingSeconds` of speech waits, new speech is
/// dropped and counted instead of falling ever further behind.
final class LocalSpeechRecognizer: @unchecked Sendable {
    typealias RecognizerLoader = @Sendable (ListenRecognizerModel) throws -> (([Float]) throws -> String)
    static let shared = LocalSpeechRecognizer(idleUnloadDelay: 30)
    static let maxPendingSeconds = 90.0
    enum DropReason: String, Sendable {
        case audioBacklog, recognitionBacklog, modelUnavailable, decodeFailure
    }
    let runtime = CurrentValueSubject<LocalSpeechRecognizerRuntimeSnapshot, Never>(.init())
    private let idleUnloadDelay: TimeInterval
    private let warmLoadTimeout: TimeInterval
    private let coldPrepareTimeout: TimeInterval
    private let availableDiskBytes: @Sendable (URL) -> Int64?
    private let workerFactory: (@Sendable () throws -> any SpeechWorkerConnection)?
    private let customLoader: RecognizerLoader?
    private let queue = DispatchQueue(label: "attention.listen.recognizer", qos: .utility, autoreleaseFrequency: .workItem)
    private let prepareQueue = DispatchQueue(label: "attention.listen.prepare", qos: .utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var pending = 0.0
    private var pendingJobs = 0
    private var recognizer: (([Float]) throws -> String)?
    private var loaded: ListenRecognizerModel?
    private var loadedUsingFallback = false
    private var activeWorker: (any SpeechWorkerConnection)?
    private var runtimeState = LocalSpeechRecognizerRuntimeSnapshot()
    private var pendingUnloadWork: DispatchWorkItem?
    private var inFlightANEModel: ListenRecognizerModel?
    private var inFlightANEGeneration: UUID?
    private var inFlightANEWorker: (any SpeechWorkerConnection)?
    private var deferredANEModel: ListenRecognizerModel?

    init(idleUnloadDelay: TimeInterval = 0,
         warmLoadTimeout: TimeInterval = 8.0,
         coldPrepareTimeout: TimeInterval = 600.0,
         availableDiskBytes: @escaping @Sendable (URL) -> Int64? = SpeechPreparationStorage.immediatelyAvailableBytes,
         workerFactory: (@Sendable () throws -> any SpeechWorkerConnection)? = nil,
         loader: RecognizerLoader? = nil) {
        self.idleUnloadDelay = max(0, idleUnloadDelay)
        self.warmLoadTimeout = max(0.01, warmLoadTimeout)
        self.coldPrepareTimeout = max(0.05, coldPrepareTimeout)
        self.availableDiskBytes = availableDiskBytes
        self.workerFactory = workerFactory
        self.customLoader = loader
    }

    private func makeWorker() throws -> any SpeechWorkerConnection {
        if let workerFactory { return try workerFactory() }
        if let customLoader { return LoaderSpeechWorkerConnection(loader: customLoader) }
        return try SpeechWorkerProcess()
    }

    /// Reports why audio could not be recognized, including bounded-queue overload.
    func transcribe(_ samples: [Float], model: ListenRecognizerModel, completion: @escaping (String?, TimeInterval, DropReason?) -> Void) {
        let seconds = Double(samples.count) / 16_000
        let admitted: Bool = { lock.lock(); defer { lock.unlock() }
            guard pending + seconds <= Self.maxPendingSeconds else { return false }
            pending += seconds
            pendingJobs += 1
            return true }()
        guard admitted else { completion(nil, 0, .recognitionBacklog); return }
        queue.async(qos: .userInitiated) { [self] in
            defer {
                var shouldScheduleUnload = false
                lock.lock()
                pending = max(0, pending - seconds)
                pendingJobs = max(0, pendingJobs - 1)
                if pendingJobs == 0 { pending = 0 }
                shouldScheduleUnload = (users == 0 && pendingJobs == 0)
                lock.unlock()
                if shouldScheduleUnload && (loaded != nil || activeWorker != nil) {
                    scheduleIdleUnloadIfNoUsers()
                }
            }
            if loaded != model || recognizer == nil {
                if model.prefersNeuralEngine {
                    guard loadANEWorkerOrFallback(model) else {
                        completion(nil, 0, .modelUnavailable)
                        return
                    }
                } else {
                    let token = measurementTokenIfLoadNeeded(model)
                    guard load(model, measurementToken: token) else {
                        completion(nil, 0, .modelUnavailable)
                        return
                    }
                }
            }
            lock.lock()
            runtimeState.activeDecodes += 1
            let activeSnapshot = runtimeState
            lock.unlock()
            runtime.send(activeSnapshot)
            defer {
                lock.lock()
                runtimeState.activeDecodes = max(0, runtimeState.activeDecodes - 1)
                let finishedSnapshot = runtimeState
                lock.unlock()
                runtime.send(finishedSnapshot)
            }
            let started = ProcessInfo.processInfo.systemUptime
            let text: String?
            do { text = try recognizer?(samples) } catch {
                probeLog("local-transcription-decode-failed", ["error": String(describing: error)]); text = nil
            }
            if !loadedUsingFallback && activeWorker == nil {
                LocalModelMemoryTracker.shared.refine(.speech)
            }
            completion(text, ProcessInfo.processInfo.systemUptime - started, text == nil ? .decodeFailure : nil)
        }
    }

    private var users = 0
    private var unloadCounter = 0
    /// Times the model was freed, for tests.
    var unloads: Int { lock.lock(); defer { lock.unlock() }; return unloadCounter }

    /// Loads the model ahead of the first utterance (the Neural Engine model takes
    /// seconds to load; the first launch also compiles it).
    func prepare(_ model: ListenRecognizerModel) {
        queue.async(qos: .userInitiated) { [self] in _ = load(model, measurementToken: measurementTokenIfLoadNeeded(model)) }
    }

    /// Compiles and verifies the Neural Engine model off the main app process (`RockSpeechWorker`),
    /// recording a persisted readiness receipt and releasing memory once verified.
    func warmUp(_ model: ListenRecognizerModel, qos: DispatchQoS = .utility) {
        if model.prefersNeuralEngine {
            startANESpecializationIfNeeded(model, qos: qos)
            return
        }
        queue.async(qos: qos) { [self] in
            let started = ProcessInfo.processInfo.systemUptime
            guard load(model, measurementToken: measurementTokenIfLoadNeeded(model)) else { return }
            lock.lock(); let idle = users == 0 && pendingJobs == 0; lock.unlock()
            probeLog("local-transcription-warmed", ["seconds": ProcessInfo.processInfo.systemUptime - started, "kept": !idle])
            if idle { unloadIfIdle() }
        }
    }

    /// A meeting starts transcribing: if ANE is warm it prepares the worker; if ANE is cold,
    /// it interrupts any background ANE compile immediately so the meeting can use `.cpuOnly`.
    func acquire(_ model: ListenRecognizerModel) {
        lock.lock()
        pendingUnloadWork?.cancel()
        pendingUnloadWork = nil
        users += 1
        runtimeState.users = users
        lock.unlock()
        publishRuntime()
        if model.prefersNeuralEngine {
            let warm = isANEWarm(model)
            if !warm {
                interruptPrepWorker(deferModel: model)
                probeLog("local-transcription-ane-deferred", ["engine": model.engineName, "reason": "activeMeeting"])
            } else {
                interruptPrepWorker(deferModel: nil)
            }
            queue.async(qos: .userInitiated) { [self] in
                let stillActive = lock.withLock { users > 0 }
                guard stillActive else { return }
                _ = loadANEWorkerOrFallback(model)
            }
            return
        }
        queue.async(qos: .userInitiated) { [self] in
            let stillActive = lock.withLock { users > 0 }
            guard stillActive else { return }
            _ = load(model, measurementToken: measurementTokenIfLoadNeeded(model))
        }
    }
    /// A meeting stopped. When none transcribes, the model's memory is freed after the idle
    /// grace delay (so brief reconnects or short holds avoid CoreML reload churn).
    func release() {
        lock.lock()
        users = max(0, users - 1)
        runtimeState.users = users
        let idle = users == 0 && pendingJobs == 0
        lock.unlock()
        publishRuntime()
        if idle {
            scheduleIdleUnloadIfNoUsers()
        }
    }
    var userCount: Int { lock.lock(); defer { lock.unlock() }; return users }

    /// Frees the model's memory. Speech already queued finishes first; a later utterance reloads.
    func unload() {
        queue.async { [self] in
            lock.lock(); let stillIdle = users == 0 && pendingJobs == 0; lock.unlock()
            guard stillIdle else { return }
            unloadIfIdle()
        }
    }
    var isLoaded: Bool { queue.sync { loaded != nil } }
    var runtimeSnapshot: LocalSpeechRecognizerRuntimeSnapshot { lock.lock(); defer { lock.unlock() }; return runtimeState }
    func waitForIdleForTesting() {
        prepareQueue.sync {}
        queue.sync {}
        queue.sync {}
    }

    private func scheduleIdleUnloadIfNoUsers() {
        lock.lock()
        guard users == 0 && pendingJobs == 0 else {
            lock.unlock()
            return
        }
        pendingUnloadWork?.cancel()
        pendingUnloadWork = nil
        let delay = idleUnloadDelay
        var scheduledWork: DispatchWorkItem?
        if delay > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillIdle = self.users == 0 && self.pendingJobs == 0
                if stillIdle {
                    self.pendingUnloadWork = nil
                }
                self.lock.unlock()
                guard stillIdle else { return }
                self.unloadIfIdle()
            }
            pendingUnloadWork = work
            scheduledWork = work
        }
        lock.unlock()
        if let scheduledWork {
            queue.asyncAfter(deadline: .now() + delay, execute: scheduledWork)
        } else {
            unload()
        }
    }

    private func measurementTokenIfLoadNeeded(_ model: ListenRecognizerModel) -> UUID? {
        lock.lock()
        let alreadyLoaded = runtimeState.phase == .loaded && runtimeState.model == model && recognizer != nil
        lock.unlock()
        if alreadyLoaded { return nil }
        return LocalModelMemoryTracker.shared.begin(.speech)
    }

    private func updateRuntime(_ mutate: (inout LocalSpeechRecognizerRuntimeSnapshot) -> Void) {
        lock.lock()
        mutate(&runtimeState)
        let snapshot = runtimeState
        lock.unlock()
        runtime.send(snapshot)
    }

    private func unloadIfIdle() {
        var deferredToResume: ListenRecognizerModel?
        lock.lock()
        guard users == 0 && pendingJobs == 0 else {
            lock.unlock()
            return
        }
        pendingUnloadWork?.cancel()
        pendingUnloadWork = nil
        unloadCounter += 1
        deferredToResume = deferredANEModel
        deferredANEModel = nil
        lock.unlock()
        let hadModel = loaded != nil || activeWorker != nil
        if hadModel { probeLog("local-transcription-unloaded", [:]) }
        updateRuntime { $0.phase = .unloading }
        activeWorker?.stop()
        activeWorker = nil
        recognizer = nil; loaded = nil; loadedUsingFallback = false
        LocalModelMemoryTracker.shared.clear(.speech)
        updateRuntime {
            $0.model = nil
            $0.phase = .unloaded
            $0.usingFallback = false
            $0.lastLoadSeconds = 0
            $0.error = nil
        }
        if let deferred = deferredToResume {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.warmUp(deferred)
            }
        }
    }

    private func publishRuntime() {
        lock.lock()
        let snapshot = runtimeState
        lock.unlock()
        runtime.send(snapshot)
    }

    private func isANEWarm(_ model: ListenRecognizerModel) -> Bool {
        if lock.withLock({ runtimeState.preparedModel == model }) {
            return true
        }
        return model.receiptReady
    }

    private func interruptPrepWorker(deferModel: ListenRecognizerModel?) {
        let worker: (any SpeechWorkerConnection)? = lock.withLock {
            if let deferModel {
                deferredANEModel = deferModel
            }
            let current = inFlightANEWorker
            inFlightANEModel = nil
            inFlightANEGeneration = nil
            inFlightANEWorker = nil
            return current
        }
        worker?.interrupt()
    }

    private func buildRecognizer(_ model: ListenRecognizerModel) throws -> (([Float]) throws -> String) {
        if let customLoader {
            return try customLoader(model)
        }
        switch model {
        case .sherpa(let configuration):
            let engine = try SherpaOfflineRecognizer(configuration)
            return { engine.transcribe($0) }
        case .coreMLGigaAM(let configuration):
            let engine = try CoreMLGigaAMRecognizer(configuration)
            return { try engine.transcribe($0) }
        case .coreMLGigaAMV4(let configuration):
            let engine = try CoreMLGigaAMV4Recognizer(configuration)
            return { try engine.transcribe($0) }
        }
    }

    private func startANESpecializationIfNeeded(_ model: ListenRecognizerModel, qos: DispatchQoS) {
        guard model.prefersNeuralEngine else { return }
        enum Decision {
            case alreadyPrepared
            case alreadyInFlight
            case lowDiskSpace(LocalSpeechRecognizerRuntimeSnapshot?)
            case deferredForMeeting
            case start(UUID, Bool, LocalSpeechRecognizerRuntimeSnapshot?)
        }
        let receiptWarm = model.receiptReady
        let hasSpace: Bool = {
            guard !receiptWarm, let cache = model.cacheDirectory else { return true }
            return SpeechPreparationStorage.hasEnoughSpace(at: cache, capacity: availableDiskBytes)
        }()

        let decision: Decision = lock.withLock {
            if runtimeState.preparedModel == model {
                return .alreadyPrepared
            }
            if !hasSpace {
                runtimeState.fallbackReadyModel = model
                if runtimeState.phase == .loading && runtimeState.model == model {
                    runtimeState.phase = (loaded == nil ? .unloaded : .loaded)
                    runtimeState.model = loaded
                }
                return .lowDiskSpace(runtimeState)
            }
            if users > 0 || pendingJobs > 0 {
                if !receiptWarm {
                    deferredANEModel = model
                    return .deferredForMeeting
                }
            }
            if inFlightANEModel == model {
                return .alreadyInFlight
            }
            let gen = UUID()
            inFlightANEModel = model
            inFlightANEGeneration = gen
            inFlightANEWorker = nil
            let alreadyLoaded = (runtimeState.phase == .loaded && runtimeState.model == model)
            var snapshotToPublish: LocalSpeechRecognizerRuntimeSnapshot?
            if !alreadyLoaded {
                runtimeState.model = model
                runtimeState.phase = .loading
                runtimeState.usingFallback = false
                runtimeState.lastLoadSeconds = 0
                runtimeState.error = nil
                snapshotToPublish = runtimeState
            }
            return .start(gen, alreadyLoaded, snapshotToPublish)
        }

        switch decision {
        case .alreadyPrepared:
            return
        case .lowDiskSpace(let snapshot):
            probeLog("local-transcription-ane-skipped", ["engine": model.engineName, "reason": "lowDiskSpace"])
            if let snapshot { runtime.send(snapshot) }
            return
        case .deferredForMeeting:
            probeLog("local-transcription-ane-deferred", ["engine": model.engineName, "reason": "activeMeeting"])
            return
        case .alreadyInFlight:
            if qos == .userInitiated {
                prepareQueue.async(qos: .userInitiated) {}
            }
            return
        case .start(let gen, _, let snapshot):
            if let snapshot { runtime.send(snapshot) }
            prepareQueue.async(qos: qos) { [self] in
                runANEWorkerPreparation(model: model, generation: gen, initiallyWarm: receiptWarm)
            }
        }
    }

    private func runANEWorkerPreparation(model: ListenRecognizerModel, generation gen: UUID, initiallyWarm: Bool) {
        var attemptWarm = initiallyWarm
        while true {
            guard lock.withLock({ inFlightANEGeneration == gen }) else { return }
            let worker: any SpeechWorkerConnection
            do {
                worker = try makeWorker()
            } catch {
                let message = String(describing: error)
                let stillCurrent = lock.withLock {
                    guard inFlightANEGeneration == gen else { return false }
                    inFlightANEModel = nil
                    inFlightANEGeneration = nil
                    inFlightANEWorker = nil
                    return true
                }
                guard stillCurrent else { return }
                probeLog("local-transcription-load-failed", ["engine": model.engineName, "error": message, "path": "ane-worker-spawn"])
                queue.async { [self] in
                    if self.loaded == model && self.recognizer != nil { return }
                    updateRuntime {
                        $0.model = model
                        $0.phase = .failed
                        $0.usingFallback = false
                        $0.lastLoadSeconds = 0
                        $0.error = message
                    }
                }
                return
            }

            let stillCurrentAfterSpawn = lock.withLock {
                guard inFlightANEGeneration == gen else { return false }
                inFlightANEWorker = worker
                return true
            }
            guard stillCurrentAfterSpawn else {
                worker.stop()
                return
            }

            let timeout = attemptWarm ? warmLoadTimeout : coldPrepareTimeout
            probeLog("local-transcription-load-start", ["engine": model.engineName, "path": "ane"])
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let output = try worker.prepare(model, timeout: timeout)
                let seconds = ProcessInfo.processInfo.systemUptime - started
                model.markReceiptReady()
                if let bytes = output.memoryBytes {
                    LocalModelMemoryTracker.shared.recordSpeechWorker(bytes: bytes, afterInference: false)
                }
                let stillCurrent = lock.withLock {
                    guard inFlightANEGeneration == gen else { return false }
                    inFlightANEModel = nil
                    inFlightANEGeneration = nil
                    inFlightANEWorker = nil
                    runtimeState.preparedModel = model
                    runtimeState.fallbackReadyModel = nil
                    if deferredANEModel == model { deferredANEModel = nil }
                    return true
                }
                guard stillCurrent else {
                    worker.stop()
                    return
                }
                let active = lock.withLock { users > 0 || pendingJobs > 0 }
                if !active {
                    worker.stop()
                    probeLog("local-transcription-loaded", ["engine": model.engineName, "seconds": seconds, "path": "ane"])
                    probeLog("local-transcription-warmed", ["seconds": seconds, "kept": false])
                    queue.async(qos: .userInitiated) { [self] in
                        let stillIdle = lock.withLock { users == 0 && pendingJobs == 0 }
                        if stillIdle && loaded == nil && activeWorker == nil {
                            unloadIfIdle()
                        } else {
                            updateRuntime {
                                $0.preparedModel = model
                                $0.fallbackReadyModel = nil
                            }
                        }
                    }
                } else {
                    queue.async(qos: .userInitiated) { [self] in
                        let stillActive = lock.withLock { users > 0 || pendingJobs > 0 }
                        guard stillActive else {
                            worker.stop()
                            probeLog("local-transcription-loaded", ["engine": model.engineName, "seconds": seconds, "path": "ane"])
                            probeLog("local-transcription-warmed", ["seconds": seconds, "kept": false])
                            if loaded == nil && activeWorker == nil { unloadIfIdle() }
                            return
                        }
                        if self.loaded == model && !self.loadedUsingFallback && self.activeWorker != nil {
                            worker.stop()
                            return
                        }
                        self.activeWorker?.stop()
                        self.activeWorker = worker
                        self.loaded = model
                        self.loadedUsingFallback = false
                        self.recognizer = { [weak self, weak worker] samples in
                            guard let self, let worker else { throw SpeechWorkerError.unavailable }
                            return try self.transcribeWithWorker(samples, model: model, worker: worker)
                        }
                        updateRuntime {
                            $0.model = model
                            $0.phase = .loaded
                            $0.preparedModel = model
                            $0.fallbackReadyModel = nil
                            $0.usingFallback = false
                            $0.lastLoadSeconds = seconds
                            $0.error = nil
                        }
                        probeLog("local-transcription-loaded", ["engine": model.engineName, "seconds": seconds, "path": "ane"])
                    }
                }
                return
            } catch SpeechWorkerError.interrupted {
                worker.stop()
                lock.withLock {
                    if inFlightANEGeneration == gen {
                        inFlightANEModel = nil
                        inFlightANEGeneration = nil
                        inFlightANEWorker = nil
                    }
                }
                return
            } catch SpeechWorkerError.timedOut where attemptWarm {
                worker.stop()
                model.invalidateReceipt()
                probeLog("local-transcription-ane-evicted", ["engine": model.engineName])
                let canRetryCold: Bool = lock.withLock {
                    guard inFlightANEGeneration == gen else { return false }
                    inFlightANEWorker = nil
                    if users > 0 || pendingJobs > 0 {
                        deferredANEModel = model
                        inFlightANEModel = nil
                        inFlightANEGeneration = nil
                        return false
                    }
                    return true
                }
                guard canRetryCold else { return }
                if let cache = model.cacheDirectory,
                   !SpeechPreparationStorage.hasEnoughSpace(at: cache, capacity: availableDiskBytes) {
                    lock.withLock {
                        if inFlightANEGeneration == gen {
                            inFlightANEModel = nil
                            inFlightANEGeneration = nil
                            runtimeState.fallbackReadyModel = model
                        }
                    }
                    probeLog("local-transcription-ane-skipped", ["engine": model.engineName, "reason": "lowDiskSpace"])
                    queue.async { [self] in
                        if loaded == nil && lock.withLock({ inFlightANEModel == nil }) {
                            updateRuntime {
                                $0.model = nil
                                $0.phase = .unloaded
                                $0.fallbackReadyModel = model
                            }
                        }
                    }
                    return
                }
                attemptWarm = false
                continue
            } catch {
                worker.stop()
                let message = String(describing: error)
                let stillCurrent = lock.withLock {
                    guard inFlightANEGeneration == gen else { return false }
                    inFlightANEModel = nil
                    inFlightANEGeneration = nil
                    inFlightANEWorker = nil
                    return true
                }
                guard stillCurrent else { return }
                probeLog("local-transcription-load-failed", ["engine": model.engineName, "error": message, "path": "ane"])
                queue.async { [self] in
                    if self.loaded == model && self.loadedUsingFallback && self.recognizer != nil {
                        return
                    }
                    updateRuntime {
                        $0.model = model
                        $0.phase = .failed
                        $0.usingFallback = false
                        $0.lastLoadSeconds = 0
                        $0.error = message
                    }
                }
                return
            }
        }
    }

    private func transcribeWithWorker(_ samples: [Float], model: ListenRecognizerModel, worker: any SpeechWorkerConnection) throws -> String {
        do {
            let output = try worker.transcribe(samples, model: model, timeout: 60)
            if let bytes = output.memoryBytes {
                LocalModelMemoryTracker.shared.recordSpeechWorker(bytes: bytes, afterInference: true)
            }
            return output.text ?? ""
        } catch let error as SpeechWorkerError where error == .protocolFailure || error == .timedOut || error == .interrupted {
            activeWorker?.stop()
            activeWorker = nil
            recognizer = nil
            loaded = nil
            loadedUsingFallback = false
            throw error
        }
    }

    /// On the queue. Loads `RockSpeechWorker` when ANE is warm (falling back to `.cpuOnly` on
    /// eviction/timeout), or loads `.cpuOnly` immediately when ANE is cold.
    private func loadANEWorkerOrFallback(_ model: ListenRecognizerModel) -> Bool {
        if loaded == model, recognizer != nil {
            return true
        }
        if isANEWarm(model) {
            interruptPrepWorker(deferModel: nil)
            activeWorker?.stop()
            activeWorker = nil
            recognizer = nil; loaded = nil; loadedUsingFallback = false
            updateRuntime {
                $0.model = model
                $0.phase = .loading
                $0.usingFallback = false
                $0.lastLoadSeconds = 0
                $0.error = nil
            }
            probeLog("local-transcription-load-start", ["engine": model.engineName, "path": "ane"])
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let worker = try makeWorker()
                do {
                    let output = try worker.prepare(model, timeout: warmLoadTimeout)
                    let seconds = ProcessInfo.processInfo.systemUptime - started
                    model.markReceiptReady()
                    if let bytes = output.memoryBytes {
                        LocalModelMemoryTracker.shared.recordSpeechWorker(bytes: bytes, afterInference: false)
                    }
                    activeWorker = worker
                    loaded = model
                    loadedUsingFallback = false
                    recognizer = { [weak self, weak worker] samples in
                        guard let self, let worker else { throw SpeechWorkerError.unavailable }
                        return try self.transcribeWithWorker(samples, model: model, worker: worker)
                    }
                    updateRuntime {
                        $0.model = model
                        $0.phase = .loaded
                        $0.preparedModel = model
                        $0.fallbackReadyModel = nil
                        $0.usingFallback = false
                        $0.lastLoadSeconds = seconds
                        $0.error = nil
                    }
                    probeLog("local-transcription-loaded", ["engine": model.engineName, "seconds": seconds, "path": "ane"])
                    return true
                } catch {
                    worker.stop()
                    model.invalidateReceipt()
                    lock.withLock {
                        if runtimeState.preparedModel == model {
                            runtimeState.preparedModel = nil
                        }
                        deferredANEModel = model
                    }
                    probeLog("local-transcription-ane-evicted", ["engine": model.engineName, "error": String(describing: error)])
                }
            } catch {
                probeLog("local-transcription-load-failed", ["engine": model.engineName, "error": String(describing: error), "path": "ane-worker-spawn"])
            }
        } else {
            interruptPrepWorker(deferModel: model)
        }

        if let fallback = model.cpuFallbackModel() {
            return loadFallback(logicalModel: model, fallbackModel: fallback)
        }
        return load(model, measurementToken: measurementTokenIfLoadNeeded(model))
    }

    /// On the queue. Loads a `.cpuOnly` fallback while ANE specialization is deferred.
    private func loadFallback(logicalModel: ListenRecognizerModel, fallbackModel: ListenRecognizerModel) -> Bool {
        if loaded == logicalModel, recognizer != nil {
            return true
        }
        activeWorker?.stop()
        activeWorker = nil
        recognizer = nil; loaded = nil; loadedUsingFallback = false
        updateRuntime {
            $0.model = logicalModel
            $0.phase = .loading
            $0.usingFallback = true
            $0.lastLoadSeconds = 0
            $0.error = nil
        }
        let measurementToken = measurementTokenIfLoadNeeded(logicalModel)
        probeLog("local-transcription-load-start", ["engine": logicalModel.engineName, "path": "cpu-fallback"])
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let engine = try buildRecognizer(fallbackModel)
            let seconds = ProcessInfo.processInfo.systemUptime - started
            recognizer = engine
            loaded = logicalModel
            loadedUsingFallback = true
            updateRuntime {
                $0.model = logicalModel
                $0.phase = .loaded
                $0.fallbackReadyModel = logicalModel
                $0.usingFallback = true
                $0.lastLoadSeconds = seconds
                $0.error = nil
            }
            if let measurementToken {
                LocalModelMemoryTracker.shared.complete(.speech, token: measurementToken, success: true)
            }
            probeLog("local-transcription-loaded", ["engine": logicalModel.engineName, "seconds": seconds, "path": "cpu-fallback"])
            return true
        } catch {
            let message = String(describing: error)
            updateRuntime {
                $0.model = logicalModel
                $0.phase = .failed
                $0.usingFallback = false
                $0.lastLoadSeconds = 0
                $0.error = message
            }
            if let measurementToken {
                LocalModelMemoryTracker.shared.complete(.speech, token: measurementToken, success: false)
            }
            probeLog("local-transcription-load-failed", ["engine": logicalModel.engineName, "error": message, "path": "cpu-fallback"])
            return false
        }
    }

    /// On the queue. True when `model` is the loaded one.
    private func load(_ model: ListenRecognizerModel, measurementToken: UUID?) -> Bool {
        if loaded == model, recognizer != nil {
            updateRuntime {
                $0.model = model
                $0.phase = .loaded
                $0.usingFallback = loadedUsingFallback
                $0.lastLoadSeconds = 0
                $0.error = nil
            }
            return true
        }
        activeWorker?.stop()
        activeWorker = nil
        recognizer = nil; loaded = nil; loadedUsingFallback = false
        updateRuntime {
            $0.model = model
            $0.phase = .loading
            $0.usingFallback = false
            $0.lastLoadSeconds = 0
            $0.error = nil
        }
        probeLog("local-transcription-load-start", ["engine": model.engineName])
        let started = ProcessInfo.processInfo.systemUptime
        do {
            recognizer = try buildRecognizer(model)
            loaded = model
            loadedUsingFallback = false
            let seconds = ProcessInfo.processInfo.systemUptime - started
            updateRuntime {
                $0.model = model
                $0.phase = .loaded
                $0.preparedModel = model
                $0.usingFallback = false
                $0.lastLoadSeconds = seconds
                $0.error = nil
            }
            if let measurementToken {
                LocalModelMemoryTracker.shared.complete(.speech, token: measurementToken, success: true)
            }
            probeLog("local-transcription-loaded", ["engine": model.engineName, "seconds": seconds])
            return true
        } catch {
            let message = String(describing: error)
            updateRuntime {
                $0.model = model
                $0.phase = .failed
                $0.usingFallback = false
                $0.lastLoadSeconds = 0
                $0.error = message
            }
            if let measurementToken {
                LocalModelMemoryTracker.shared.complete(.speech, token: measurementToken, success: false)
            }
            probeLog("local-transcription-load-failed", ["engine": model.engineName, "error": message])
            return false
        }
    }
}

extension ListenRecognizerModel {
    var engineName: String {
        switch self {
        case .sherpa: "sherpa-onnx"
        case .coreMLGigaAM: "coreml"
        case .coreMLGigaAMV4: "coreml-v4"
        }
    }

    var cacheDirectory: URL? {
        switch self {
        case .sherpa: nil
        case .coreMLGigaAM(let m): m.cache
        case .coreMLGigaAMV4(let m): m.cache
        }
    }

    var receiptReady: Bool {
        switch self {
        case .sherpa:
            return false
        case .coreMLGigaAM(let m):
            return SpeechPreparationReceipt.isReady(encoder: m.encoder, cache: m.cache)
        case .coreMLGigaAMV4(let m):
            return SpeechPreparationReceipt.isReady(encoder: m.encoder, cache: m.cache)
        }
    }

    func markReceiptReady() {
        switch self {
        case .sherpa:
            break
        case .coreMLGigaAM(let m):
            SpeechPreparationReceipt.markReady(encoder: m.encoder, cache: m.cache)
        case .coreMLGigaAMV4(let m):
            SpeechPreparationReceipt.markReady(encoder: m.encoder, cache: m.cache)
        }
    }

    func invalidateReceipt() {
        if let cache = cacheDirectory {
            SpeechPreparationReceipt.invalidate(cache: cache)
        }
    }

    func toWorkerRequest(operation: SpeechWorkerWire.Operation, sampleCount: Int? = nil) -> SpeechWorkerWire.Request? {
        switch self {
        case .sherpa:
            return nil
        case .coreMLGigaAM(let m):
            return SpeechWorkerWire.Request(
                operation: operation,
                engine: .coreMLGigaAM,
                encoderPath: m.encoder.path,
                decoderPath: m.decoder.path,
                jointPath: m.joint.path,
                tokensPath: m.tokens.path,
                cachePath: m.cache.path,
                sampleCount: sampleCount
            )
        case .coreMLGigaAMV4(let m):
            return SpeechWorkerWire.Request(
                operation: operation,
                engine: .coreMLGigaAMV4,
                encoderPath: m.encoder.path,
                runtimePath: m.runtime.path,
                windowPath: m.window.path,
                melPath: m.mel.path,
                headPath: m.head.path,
                cachePath: m.cache.path,
                sampleCount: sampleCount
            )
        }
    }
}

/// Transcribes one meeting: one tap per remote participant track, resampled to
/// 16 kHz mono, cut into utterances by voice activity per speaker. Audio never
/// leaves memory and nothing is written to disk.
final class MeetingTranscriber: @unchecked Sendable {
    struct Line: Equatable, Sendable {
        let id: String
        let trackID: String
        let text: String
        let start: Date
        let end: Date
    }
    struct Summary: Equatable {
        var utterances = 0, lines = 0; var audioSeconds = 0.0, decodeSeconds = 0.0, droppedSeconds = 0.0
        var microphoneUtterances = 0; var microphoneSeconds = 0.0
        var droppedSecondsByReason: [LocalSpeechRecognizer.DropReason: Double] = [:]
    }
    /// The speaker key of your own microphone.
    static let localTrackID = "local-microphone"

    // All tracks and the microphone share a budget for PCM storage and worker jobs.
    static let maxPendingBuffers = 128
    static let maxPendingBytes = 4 * 1024 * 1024
    /// Peak amplitude (~ -80 dBFS) below which a buffer is treated as digital silence.
    static let silencePeakThreshold: Float = 1e-4
    /// Trailing silence (16 kHz samples) still fed after audible speech so Silero VAD
    /// cleanly closes the active utterance (`minSilence` is 0.4 s).
    static let silenceHangoverSamples = 16_000
    /// Idle speaker detectors are released after sustained silence so large meetings
    /// do not keep dozens of inactive ONNX sessions and ring buffers in memory.
    static let idleSpeakerLifetime: TimeInterval = 60
    private static let primeSilenceWindow = [Float](repeating: 0, count: SherpaVoiceActivityDetector.windowSize)
    private let idleSpeakerTTL: TimeInterval
    private var lastIdleSweepAt: Date = .distantPast
    private let queue: DispatchQueue
    private let ingressLock = NSLock()
    private let audioCopies = DispatchGroup()
    private var acceptingAudio = true
    private var discardQueuedAudio = false
    private var localCapture = false
    private var localMicOnly = false
    private var activeTrackIDs: Set<String> = []
    private var hasSpeakers = false
    private var lastSilentSweepScheduleUptime: TimeInterval = 0
    private var microphoneGeneration = 0
    private var pendingBuffers = 0
    private var pendingBytes = 0
    private var droppedInputSeconds = 0.0
    private var pendingGap: DateInterval?
    private let recognizer: LocalSpeechRecognizer
    private let model: ListenRecognizerModel
    private let vadModel: URL
    private let onLine: @MainActor (Line) -> Void
    private let onDropped: (@MainActor (Date, Date, LocalSpeechRecognizer.DropReason) -> Void)?
    private let deliveries = DispatchGroup()
    // Main actor: attached sinks by source id.
    private var taps: [String: (source: MeetingAudioSource, tap: MeetingAudioSink)] = [:]
    @MainActor private var isStopping = false
    // Queue: per-speaker conversion and detection state.
    private var speakers: [String: Speaker] = [:]
    private var stopped = false
    private var finishDeliveries = false
    private var summary = Summary()
    private var onPCM16Audio: (@Sendable (String, Data) -> Void)?
    /// Wall clock for line times; replaced in tests.
    var now: () -> Date = Date.init

    func setPCM16AudioHandler(_ handler: (@Sendable (String, Data) -> Void)?) {
        ingressLock.withLock { onPCM16Audio = handler }
    }

    @MainActor func setLocalMicrophoneOnly(_ enabled: Bool) {
        ingressLock.withLock {
            localMicOnly = enabled
            if enabled {
                activeTrackIDs = activeTrackIDs.filter { $0 == Self.localTrackID }
            }
        }
        if enabled {
            queue.async { [self] in
                for id in Array(speakers.keys) where id != Self.localTrackID {
                    finish(id)
                }
            }
        }
    }

    private final class Speaker {
        let detector: SherpaVoiceActivityDetector
        var converter: AVAudioConverter?
        var inputFormat: AVAudioFormat?
        var origin: Date?
        /// 16 kHz samples given to the detector so far (its segment indices count these).
        var fed: Int64 = 0
        var activeGate = false
        var hangoverRemainingSamples = 0
        var lastAudibleAt: Date = .distantPast
        init(detector: SherpaVoiceActivityDetector) { self.detector = detector }
    }

    init(model: ListenRecognizerModel, vadModel: URL, recognizer: LocalSpeechRecognizer = .shared,
         idleSpeakerTTL: TimeInterval = MeetingTranscriber.idleSpeakerLifetime,
         queue: DispatchQueue = DispatchQueue(label: "attention.listen.meeting", qos: .userInitiated, autoreleaseFrequency: .workItem),
         onDropped: (@MainActor (Date, Date, LocalSpeechRecognizer.DropReason) -> Void)? = nil,
         onLine: @escaping @MainActor (Line) -> Void) {
        self.model = model; self.vadModel = vadModel; self.recognizer = recognizer; self.onLine = onLine
        self.idleSpeakerTTL = max(1, idleSpeakerTTL)
        self.onDropped = onDropped; self.queue = queue
    }

    /// Attaches to new sources and detaches from sources that ended.
    @MainActor func update(_ sources: [MeetingAudioSource]) {
        guard !isStopping else { return }
        let current = Set(sources.map(\.id))
        for (id, entry) in taps where !current.contains(id) {
            entry.source.detach(entry.tap); taps[id] = nil
            queue.async { [self] in finish(id) }
        }
        for source in sources where taps[source.id] == nil {
            let tap = MeetingAudioSink(borrowingBuffersFor: source.id) { [weak self] id, buffer in self?.receive(id, buffer) }
            source.attach(tap); taps[source.id] = (source, tap)
        }
    }

    @MainActor func stop(flushing: Bool = false) {
        guard !isStopping else { return }
        isStopping = true
        ingressLock.withLock {
            acceptingAudio = false
            discardQueuedAudio = !flushing
            onPCM16Audio = nil
            activeTrackIDs.removeAll()
            if !flushing { hasSpeakers = false }
        }
        for entry in taps.values { entry.source.detach(entry.tap) }
        taps = [:]
        // The last in-flight copy can still enqueue work. Keep the group open until
        // the worker flushes that audio and registers every final recognition.
        deliveries.enter()
        audioCopies.notify(queue: queue) { [self] in
            defer { deliveries.leave() }
            stopped = true
            finishDeliveries = flushing
            if flushing { for id in Array(speakers.keys) { finish(id) } }
            else { speakers = [:] }
        }
    }

    /// After stop, the group covers the worker flush and every final callback,
    /// including its main-actor journal write.
    func waitForDelivery() async -> Summary {
        await withCheckedContinuation { continuation in
            deliveries.notify(queue: queue) { [self] in
                continuation.resume(returning: summaryIncludingInputDrops)
            }
        }
    }

    @MainActor var trackCount: Int { taps.count }
    var currentSummary: Summary { queue.sync { summaryIncludingInputDrops } }

    private var summaryIncludingInputDrops: Summary {
        var result = summary
        let inputDrops = ingressLock.withLock { droppedInputSeconds }
        result.droppedSeconds += inputDrops
        result.droppedSecondsByReason[.audioBacklog, default: 0] += inputDrops
        return result
    }

    /// Your microphone is transcribed only while this is on (the meeting confirmed
    /// it unmuted and holds physical input). Turning it off ends the utterance, so
    /// nothing said after muting is transcribed; buffers meanwhile are dropped.
    func setLocalCapture(_ enabled: Bool) {
        ingressLock.withLock {
            guard acceptingAudio, localCapture != enabled else { return }
            localCapture = enabled
            microphoneGeneration &+= 1
            if !enabled { queue.async { [self] in finish(Self.localTrackID) } }
        }
    }
    /// Your microphone's borrowed buffer from the engine's input tap.
    func feedLocal(_ buffer: AVAudioPCMBuffer) {
        receive(Self.localTrackID, buffer)
    }

    /// Test entry: 16 kHz mono samples for one speaker, as a track would deliver them.
    func feedForTesting(trackID: String, samples: [Float], end: Bool = false) {
        queue.async { [self] in
            guard let speaker = speaker(trackID) else { return }
            if speaker.origin == nil { speaker.origin = Date() }
            handle(trackID, speaker, speaker.detector.accept(samples))
            if end { handle(trackID, speaker, speaker.detector.flush()) }
        }
    }
    func waitForTesting() { queue.sync {} }

    // MARK: Audio callbacks

    private func receive(_ trackID: String, _ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return }
        let isMicrophone = trackID == Self.localTrackID
        let gate: (canAccept: Bool, needsSilenceGate: Bool, shouldSweep: Bool) = ingressLock.withLock {
            guard acceptingAudio, !isMicrophone || localCapture else { return (false, false, false) }
            if localMicOnly && !isMicrophone && onPCM16Audio == nil { return (false, false, false) }
            return (true, onPCM16Audio == nil && !activeTrackIDs.contains(trackID), hasSpeakers)
        }
        guard gate.canAccept else { return }
        if gate.needsSilenceGate, !Self.hasAudibleSignal(buffer) {
            if gate.shouldSweep {
                let uptime = ProcessInfo.processInfo.systemUptime
                let scheduleSweep = ingressLock.withLock { () -> Bool in
                    guard acceptingAudio, hasSpeakers, uptime - lastSilentSweepScheduleUptime >= 15 else { return false }
                    lastSilentSweepScheduleUptime = uptime
                    return true
                }
                if scheduleSweep {
                    let receivedAt = now()
                    queue.async { [self] in
                        guard !stopped else { return }
                        sweepIdleSpeakersIfNeeded(at: receivedAt)
                    }
                }
            }
            return
        }
        let bytes = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            .reduce(0) { $0 + Int($1.mDataByteSize) }
        let receivedAt = now()
        let generation: Int? = ingressLock.withLock {
            guard acceptingAudio, !isMicrophone || localCapture else { return nil }
            if localMicOnly && !isMicrophone && onPCM16Audio == nil { return nil }
            guard pendingBuffers < Self.maxPendingBuffers, bytes <= Self.maxPendingBytes - pendingBytes else {
                recordInputDrop(seconds: Double(buffer.frameLength) / buffer.format.sampleRate, at: receivedAt)
                return nil
            }
            pendingBuffers += 1; pendingBytes += bytes
            audioCopies.enter()
            return microphoneGeneration
        }
        guard let generation else { return }
        defer { audioCopies.leave() }
        let copy = MeetingAudioSink.copy(buffer)
        ingressLock.withLock {
            // A microphone copy can race a mute and a subsequent unmute.
            guard let copy, !discardQueuedAudio, !isMicrophone || generation == microphoneGeneration else {
                pendingBuffers -= 1; pendingBytes -= bytes
                return
            }
            queue.async { [self] in
                defer { ingressLock.withLock { pendingBuffers -= 1; pendingBytes -= bytes } }
                guard !ingressLock.withLock({ discardQueuedAudio }) else { return }
                receiveOnQueue(trackID, copy, receivedAt: receivedAt)
            }
        }
    }

    /// Called under ingressLock. One pending journal delivery covers a burst
    /// of overflows across all tracks, even while the main actor is busy.
    private func recordInputDrop(seconds: Double, at end: Date) {
        droppedInputSeconds += seconds
        guard let onDropped else { return }
        let start = end.addingTimeInterval(-seconds)
        if let gap = pendingGap {
            pendingGap = DateInterval(start: min(gap.start, start), end: max(gap.end, end))
            return
        }
        pendingGap = DateInterval(start: start, end: end)
        deliveries.enter()
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [self] in
            let gap = ingressLock.withLock {
                defer { pendingGap = nil }
                return pendingGap
            }
            if let gap { onDropped(gap.start, gap.end, .audioBacklog) }
            deliveries.leave()
        }
    }

    // MARK: Queue

    private func receiveOnQueue(_ trackID: String, _ buffer: AVAudioPCMBuffer, receivedAt: Date) {
        guard !stopped else { return }
        let pcmHandler = ingressLock.withLock { onPCM16Audio }
        let micOnly = ingressLock.withLock { localMicOnly }
        if micOnly && trackID != Self.localTrackID && pcmHandler == nil { return }

        if pcmHandler == nil {
            sweepIdleSpeakersIfNeeded(at: receivedAt)
            let audible = Self.hasAudibleSignal(buffer)
            if !audible {
                guard let existing = speakers[trackID] else { return }
                guard existing.detector.speaking || existing.hangoverRemainingSamples > 0 else {
                    existing.activeGate = false
                    ingressLock.withLock { _ = activeTrackIDs.remove(trackID) }
                    if existing.lastAudibleAt != .distantPast,
                       receivedAt.timeIntervalSince(existing.lastAudibleAt) >= idleSpeakerTTL {
                        finish(trackID)
                    }
                    return
                }
                guard let samples = convert(buffer, existing), !samples.isEmpty else { return }
                existing.hangoverRemainingSamples = max(0, existing.hangoverRemainingSamples - samples.count)
                feedSamples(samples, to: existing, trackID: trackID, receivedAt: receivedAt)
                if !existing.detector.speaking && existing.hangoverRemainingSamples == 0 {
                    existing.activeGate = false
                    ingressLock.withLock { _ = activeTrackIDs.remove(trackID) }
                }
                return
            }
            guard let speaker = speaker(trackID), let samples = convert(buffer, speaker), !samples.isEmpty else { return }
            speaker.lastAudibleAt = receivedAt
            speaker.hangoverRemainingSamples = Self.silenceHangoverSamples
            if !speaker.activeGate {
                speaker.activeGate = true
                ingressLock.withLock { _ = activeTrackIDs.insert(trackID) }
                speaker.fed += Int64(Self.primeSilenceWindow.count)
                speaker.origin = receivedAt.addingTimeInterval(-Double(speaker.fed + Int64(samples.count)) / 16_000)
                handle(trackID, speaker, speaker.detector.accept(Self.primeSilenceWindow))
            }
            feedSamples(samples, to: speaker, trackID: trackID, receivedAt: receivedAt)
            return
        }

        guard let speaker = speaker(trackID), let samples = convert(buffer, speaker) else { return }
        if let pcmHandler, !samples.isEmpty {
            pcmHandler(trackID, RealtimeVoiceAudio.floatSamplesToPCM16Data(samples))
        }
        if micOnly && trackID != Self.localTrackID {
            return
        }
        speaker.lastAudibleAt = receivedAt
        feedSamples(samples, to: speaker, trackID: trackID, receivedAt: receivedAt)
    }

    private func feedSamples(_ samples: [Float], to speaker: Speaker, trackID: String, receivedAt: Date) {
        // Sample counts advance only while audio flows; a playout stall (device change,
        // audio service restart) would date every later line early by the gap. Each
        // buffer re-anchors the timeline to the wall clock at its arrival.
        speaker.fed += Int64(samples.count)
        speaker.origin = receivedAt.addingTimeInterval(-Double(speaker.fed) / 16_000)
        let seconds = Double(samples.count) / 16_000
        summary.audioSeconds += seconds
        if trackID == Self.localTrackID { summary.microphoneSeconds += seconds }
        handle(trackID, speaker, speaker.detector.accept(samples))
    }

    private func sweepIdleSpeakersIfNeeded(at now: Date) {
        guard now.timeIntervalSince(lastIdleSweepAt) >= 15 else { return }
        lastIdleSweepAt = now
        guard !speakers.isEmpty else { return }
        for (id, speaker) in Array(speakers) {
            if speaker.lastAudibleAt != .distantPast,
               now.timeIntervalSince(speaker.lastAudibleAt) >= idleSpeakerTTL {
                finish(id)
            }
        }
    }

    static func hasAudibleSignal(_ buffer: AVAudioPCMBuffer) -> Bool {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return false }
        let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            for ab in audioBuffers {
                let expected = frames * max(1, Int(ab.mNumberChannels))
                let count = min(expected, Int(ab.mDataByteSize) / MemoryLayout<Float>.size)
                guard count > 0, let base = ab.mData?.assumingMemoryBound(to: Float.self) else { continue }
                var peak: Float = 0
                vDSP_maxmgv(base, 1, &peak, vDSP_Length(count))
                if peak >= silencePeakThreshold { return true }
            }
            return false
        case .pcmFormatInt16:
            let threshold = Int16(max(1, Int(silencePeakThreshold * Float(Int16.max))))
            let hi = SIMD8<Int16>(repeating: threshold)
            let lo = SIMD8<Int16>(repeating: -threshold)
            for ab in audioBuffers {
                let expected = frames * max(1, Int(ab.mNumberChannels))
                let count = min(expected, Int(ab.mDataByteSize) / MemoryLayout<Int16>.size)
                guard count > 0, let base = ab.mData?.assumingMemoryBound(to: Int16.self) else { continue }
                var i = 0
                while i + 8 <= count {
                    let vec = UnsafeRawPointer(base.advanced(by: i)).loadUnaligned(as: SIMD8<Int16>.self)
                    if any((vec .>= hi) .| (vec .<= lo)) { return true }
                    i += 8
                }
                while i < count {
                    let sample = base[i]
                    if sample >= threshold || sample <= -threshold { return true }
                    i += 1
                }
            }
            return false
        case .pcmFormatInt32:
            let threshold = Int32(max(1, Int64(Double(silencePeakThreshold) * Double(Int32.max))))
            let hi = SIMD4<Int32>(repeating: threshold)
            let lo = SIMD4<Int32>(repeating: -threshold)
            for ab in audioBuffers {
                let expected = frames * max(1, Int(ab.mNumberChannels))
                let count = min(expected, Int(ab.mDataByteSize) / MemoryLayout<Int32>.size)
                guard count > 0, let base = ab.mData?.assumingMemoryBound(to: Int32.self) else { continue }
                var i = 0
                while i + 4 <= count {
                    let vec = UnsafeRawPointer(base.advanced(by: i)).loadUnaligned(as: SIMD4<Int32>.self)
                    if any((vec .>= hi) .| (vec .<= lo)) { return true }
                    i += 4
                }
                while i < count {
                    let sample = base[i]
                    if sample >= threshold || sample <= -threshold { return true }
                    i += 1
                }
            }
            return false
        default:
            return true
        }
    }

    @MainActor var activeSpeakerCountForTesting: Int { queue.sync { speakers.count } }

    private func speaker(_ trackID: String) -> Speaker? {
        if let existing = speakers[trackID] { return existing }
        guard !stopped, let detector = try? SherpaVoiceActivityDetector(model: vadModel) else { return nil }
        let created = Speaker(detector: detector); speakers[trackID] = created
        ingressLock.withLock { hasSpeakers = true }
        return created
    }

    private func finish(_ trackID: String) {
        ingressLock.withLock { _ = activeTrackIDs.remove(trackID) }
        guard let speaker = speakers.removeValue(forKey: trackID) else { return }
        if speakers.isEmpty { ingressLock.withLock { hasSpeakers = false } }
        handle(trackID, speaker, speaker.detector.flush())
    }

    private func handle(_ trackID: String, _ speaker: Speaker, _ segments: [SherpaVoiceActivityDetector.Segment]) {
        guard let origin = speaker.origin else { return }
        for segment in segments where !segment.samples.isEmpty {
            let start = origin.addingTimeInterval(Double(segment.start) / 16_000)
            let end = start.addingTimeInterval(Double(segment.samples.count) / 16_000)
            summary.utterances += 1
            if trackID == Self.localTrackID { summary.microphoneUtterances += 1 }
            deliveries.enter()
            let deliveries = deliveries
            recognizer.transcribe(segment.samples, model: model) { [weak self] text, decode, reason in
                guard let self else { deliveries.leave(); return }
                self.queue.async {
                    guard !self.stopped || self.finishDeliveries else { deliveries.leave(); return }
                    guard let text else {
                        let reason = reason ?? .decodeFailure
                        self.summary.droppedSeconds += end.timeIntervalSince(start)
                        self.summary.droppedSecondsByReason[reason, default: 0] += end.timeIntervalSince(start)
                        let dropped = self.onDropped
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { dropped?(start, end, reason) }
                            deliveries.leave()
                        }
                        return
                    }
                    self.summary.decodeSeconds += decode
                    guard !text.isEmpty else { deliveries.leave(); return }
                    self.summary.lines += 1
                    let line = Line(id: "local-" + UUID().uuidString, trackID: trackID, text: text, start: start, end: end)
                    let deliver = self.onLine
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { deliver(line) }
                        deliveries.leave()
                    }
                }
            }
        }
    }

    private static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private func convert(_ buffer: AVAudioPCMBuffer, _ speaker: Speaker) -> [Float]? {
        if speaker.inputFormat != buffer.format {
            speaker.inputFormat = buffer.format
            speaker.converter = AVAudioConverter(from: buffer.format, to: Self.target)
        }
        guard let converter = speaker.converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
        }
        guard error == nil, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}
