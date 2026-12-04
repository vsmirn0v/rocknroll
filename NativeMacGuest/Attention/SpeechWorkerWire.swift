import CryptoKit
import Darwin
import Foundation

enum SpeechWorkerWire {
    static let controlLimit = 256 * 1024
    static let pcmLimit = 64 * 1024 * 1024

    enum Operation: String, Codable, Sendable {
        case ping, prepare, transcribe
    }

    enum EngineKind: String, Codable, Sendable {
        case coreMLGigaAM, coreMLGigaAMV4
    }

    struct Request: Codable, Equatable, Sendable {
        var operation: Operation
        var engine: EngineKind? = nil
        var encoderPath: String? = nil
        var decoderPath: String? = nil
        var jointPath: String? = nil
        var tokensPath: String? = nil
        var runtimePath: String? = nil
        var windowPath: String? = nil
        var melPath: String? = nil
        var headPath: String? = nil
        var cachePath: String? = nil
        var sampleCount: Int? = nil
    }

    struct Response: Codable, Equatable, Sendable {
        var ok: Bool
        var text: String? = nil
        var loadSeconds: Double? = nil
        var decodeSeconds: Double? = nil
        var memoryBytes: UInt64? = nil
        var error: String? = nil
    }

    enum FramingError: Error, Equatable {
        case protocolFailure
    }

    static func write(_ data: Data, to handle: FileHandle, limit: Int) throws {
        guard !data.isEmpty, data.count <= limit else { throw FramingError.protocolFailure }
        var count = UInt32(data.count).littleEndian
        try withUnsafeBytes(of: &count) { try handle.write(contentsOf: $0) }
        try handle.write(contentsOf: data)
    }

    static func read(from handle: FileHandle, limit: Int) throws -> Data? {
        guard let header = try readExact(4, from: handle, allowEOF: true) else { return nil }
        let count = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard count > 0, count <= limit else { throw FramingError.protocolFailure }
        return try readExact(count, from: handle)
    }

    static func readExact(_ count: Int, from handle: FileHandle, allowEOF: Bool = false) throws -> Data? {
        if count == 0 { return Data() }
        var bytes = Data()
        bytes.reserveCapacity(min(count, 1024 * 1024))
        while bytes.count < count {
            guard let part = try handle.read(upToCount: min(count - bytes.count, 1024 * 1024)), !part.isEmpty else {
                if allowEOF && bytes.isEmpty { return nil }
                throw FramingError.protocolFailure
            }
            bytes.append(part)
        }
        return bytes
    }
}

/// Persisted receipt confirming that `RockSpeechWorker` completed ANE specialization
/// for a specific CoreML package, worker binary, and macOS build.
struct SpeechPreparationReceipt: Codable, Equatable, Sendable {
    private static let runtimeVersion = "rock-speech-worker-ane-v1"

    var identity: String
    var preparedAt: Date

    static let systemBuild: String = {
        var length = 0
        guard sysctlbyname("kern.osversion", nil, &length, nil, 0) == 0, length > 0 else {
            return ProcessInfo.processInfo.operatingSystemVersionString
        }
        var result = [CChar](repeating: 0, count: length)
        guard sysctlbyname("kern.osversion", &result, &length, nil, 0) == 0 else {
            return ProcessInfo.processInfo.operatingSystemVersionString
        }
        return String(cString: result)
    }()

    static func workerStamp(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "RockSpeechWorker")) -> String {
        guard let executable, let stamp = fileStamp(executable) else { return "embedded" }
        return stamp
    }

    static func fileStamp(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\(size)-\(mtime)"
    }

    static func cacheAndIdentity(
        for encoder: URL,
        extraSpecs: [URL] = [],
        cache: URL,
        osBuild: String = systemBuild,
        executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "RockSpeechWorker")
    ) -> (cache: URL, identity: String)? {
        guard let encoderStamp = fileStamp(encoder.appendingPathComponent("Data/com.apple.CoreML/model.mlmodel")) else {
            return nil
        }
        var extraStamps: [String] = []
        extraStamps.reserveCapacity(extraSpecs.count)
        for pkg in extraSpecs {
            guard let stamp = fileStamp(pkg.appendingPathComponent("Data/com.apple.CoreML/model.mlmodel")) else {
                return nil
            }
            extraStamps.append(stamp)
        }
        let fields = [runtimeVersion, osBuild, workerStamp(executable: executable), encoderStamp] + extraStamps
        let identity = SHA256.hash(data: Data(fields.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return (cache, identity)
    }

    static func recordURL(for cache: URL) -> URL {
        cache.appendingPathComponent(".ane-preparation-v1.json")
    }

    static func isReady(
        encoder: URL,
        extraSpecs: [URL] = [],
        cache: URL,
        osBuild: String = systemBuild,
        executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "RockSpeechWorker")
    ) -> Bool {
        guard let (folder, identity) = cacheAndIdentity(
            for: encoder,
            extraSpecs: extraSpecs,
            cache: cache,
            osBuild: osBuild,
            executable: executable
        ) else { return false }
        guard let data = try? Data(contentsOf: recordURL(for: folder)),
              let receipt = try? JSONDecoder().decode(Self.self, from: data) else {
            return false
        }
        return receipt.identity == identity
    }

    static func markReady(
        encoder: URL,
        extraSpecs: [URL] = [],
        cache: URL,
        osBuild: String = systemBuild,
        executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "RockSpeechWorker")
    ) {
        guard let (folder, identity) = cacheAndIdentity(
            for: encoder,
            extraSpecs: extraSpecs,
            cache: cache,
            osBuild: osBuild,
            executable: executable
        ) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let receipt = Self(identity: identity, preparedAt: Date())
        if let data = try? JSONEncoder().encode(receipt) {
            try? data.write(to: recordURL(for: folder), options: .atomic)
        }
    }

    static func invalidate(cache: URL) {
        try? FileManager.default.removeItem(at: recordURL(for: cache))
    }
}

enum SpeechPreparationStorage {
    static let minimumAvailableBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    static let compilerTemporaryFolder = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)

    static func immediatelyAvailableBytes(at path: URL) -> Int64? {
        guard path.isFileURL else { return nil }
        var candidate = path.standardizedFileURL
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            candidate = parent
        }
        guard let value = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              value >= 0 else { return nil }
        return Int64(value)
    }

    static func hasEnoughSpace(at cacheFolder: URL, capacity: (URL) -> Int64? = immediatelyAvailableBytes) -> Bool {
        if let cacheFree = capacity(cacheFolder), cacheFree < minimumAvailableBytes {
            return false
        }
        if let tempFree = capacity(compilerTemporaryFolder), tempFree < minimumAvailableBytes {
            return false
        }
        return true
    }
}
