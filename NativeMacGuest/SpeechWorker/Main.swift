import CoreML
import Darwin
import Foundation

/// Local formatting shim so CoreMLGigaAM/CoreMLGigaAMV4 compile without ConferenceCore UI strings.
func L(_ key: String, _ arguments: CVarArg...) -> String {
    arguments.isEmpty ? key : String(format: key, arguments: arguments)
}

@main
struct SpeechWorkerMain {
    static func main() {
        let parent = getppid()
        guard parent > 1 else { return }
        let parentExit = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        parentExit.setEventHandler { _exit(1) }
        parentExit.activate()
        guard getppid() == parent else { return }
        defer { parentExit.cancel() }

        signal(SIGPIPE, SIG_IGN)
        let protocolOutput = dup(STDOUT_FILENO)
        guard protocolOutput >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { return }
        let output = FileHandle(fileDescriptor: protocolOutput, closeOnDealloc: true)
        let input = FileHandle.standardInput
        let runtime = SpeechWorkerRuntime()

        do {
            while let bytes = try autoreleasepool(invoking: { try SpeechWorkerWire.read(from: input, limit: SpeechWorkerWire.controlLimit) }) {
                try autoreleasepool {
                    let request = try JSONDecoder().decode(SpeechWorkerWire.Request.self, from: bytes)
                    let response = runtime.handle(request, input: input)
                    let encoded = try JSONEncoder().encode(response)
                    try SpeechWorkerWire.write(encoded, to: output, limit: SpeechWorkerWire.controlLimit)
                }
            }
        } catch {
            let encoded = try? JSONEncoder().encode(SpeechWorkerWire.Response(ok: false, error: String(describing: error)))
            if let encoded {
                try? SpeechWorkerWire.write(encoded, to: output, limit: SpeechWorkerWire.controlLimit)
            }
        }
    }
}

private final class SpeechWorkerRuntime {
    private let baseline = ProcessMemoryProbe.footprint()
    private var loadedKey: SpeechWorkerWire.Request?
    private var recognizer: (([Float]) throws -> String)?
    private var lastLoadSeconds: Double = 0

    func handle(_ request: SpeechWorkerWire.Request, input: FileHandle) -> SpeechWorkerWire.Response {
        switch request.operation {
        case .ping:
            return .init(ok: true)
        case .prepare:
            do {
                let loadSeconds = try ensureLoaded(for: request)
                return .init(ok: true, loadSeconds: loadSeconds, memoryBytes: measuredMemory)
            } catch {
                return .init(ok: false, error: String(describing: error))
            }
        case .transcribe:
            let sampleCount = max(0, request.sampleCount ?? 0)
            let byteCount = sampleCount * MemoryLayout<Float>.size
            guard byteCount <= SpeechWorkerWire.pcmLimit else {
                return .init(ok: false, error: "PCM payload exceeds limit")
            }
            let pcmData: Data
            do {
                pcmData = (try SpeechWorkerWire.readExact(byteCount, from: input)) ?? Data()
            } catch {
                return .init(ok: false, error: String(describing: error))
            }
            do {
                let loadSeconds = try ensureLoaded(for: request)
                guard let recognizer else {
                    return .init(ok: false, error: "Recognizer unavailable")
                }
                let samples: [Float] = pcmData.withUnsafeBytes { raw in
                    guard sampleCount > 0, let base = raw.baseAddress else { return [] }
                    return Array(UnsafeBufferPointer(start: base.assumingMemoryBound(to: Float.self), count: sampleCount))
                }
                let started = ProcessInfo.processInfo.systemUptime
                let text = try autoreleasepool { try recognizer(samples) }
                let decodeSeconds = ProcessInfo.processInfo.systemUptime - started
                return .init(
                    ok: true,
                    text: text,
                    loadSeconds: loadSeconds,
                    decodeSeconds: decodeSeconds,
                    memoryBytes: measuredMemory
                )
            } catch {
                return .init(ok: false, error: String(describing: error))
            }
        }
    }

    private func normalizedKey(for request: SpeechWorkerWire.Request) -> SpeechWorkerWire.Request {
        var key = request
        key.operation = .prepare
        key.sampleCount = nil
        return key
    }

    private func ensureLoaded(for request: SpeechWorkerWire.Request) throws -> Double {
        let key = normalizedKey(for: request)
        if loadedKey == key, recognizer != nil {
            return 0
        }
        recognizer = nil
        loadedKey = nil
        guard let engine = request.engine,
              let encoderPath = request.encoderPath,
              let cachePath = request.cachePath else {
            throw SpeechWorkerWire.FramingError.protocolFailure
        }
        let started = ProcessInfo.processInfo.systemUptime
        switch engine {
        case .coreMLGigaAM:
            guard let decoderPath = request.decoderPath,
                  let jointPath = request.jointPath,
                  let tokensPath = request.tokensPath else {
                throw SpeechWorkerWire.FramingError.protocolFailure
            }
            let model = CoreMLGigaAMModel(
                encoder: URL(fileURLWithPath: encoderPath),
                decoder: URL(fileURLWithPath: decoderPath),
                joint: URL(fileURLWithPath: jointPath),
                tokens: URL(fileURLWithPath: tokensPath),
                cache: URL(fileURLWithPath: cachePath),
                computeUnits: .cpuAndNeuralEngine
            )
            let instance = try CoreMLGigaAMRecognizer(model)
            recognizer = { try instance.transcribe($0) }
        case .coreMLGigaAMV4:
            guard let runtimePath = request.runtimePath,
                  let windowPath = request.windowPath,
                  let melPath = request.melPath,
                  let headPath = request.headPath else {
                throw SpeechWorkerWire.FramingError.protocolFailure
            }
            let model = CoreMLGigaAMV4Model(
                encoder: URL(fileURLWithPath: encoderPath),
                runtime: URL(fileURLWithPath: runtimePath),
                window: URL(fileURLWithPath: windowPath),
                mel: URL(fileURLWithPath: melPath),
                head: URL(fileURLWithPath: headPath),
                cache: URL(fileURLWithPath: cachePath),
                computeUnits: .cpuAndNeuralEngine
            )
            let instance = try CoreMLGigaAMV4Recognizer(model)
            recognizer = { try instance.transcribe($0) }
        }
        loadedKey = key
        lastLoadSeconds = ProcessInfo.processInfo.systemUptime - started
        return lastLoadSeconds
    }

    private var measuredMemory: UInt64? {
        guard let baseline, let footprint = ProcessMemoryProbe.footprint(), footprint > baseline else { return nil }
        return footprint - baseline
    }
}
