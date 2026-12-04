import AVFoundation
import Combine
import CoreML
import CryptoKit
import LiveKitWebRTC
import XCTest
@testable import MeetingEngine
@testable import RockNativeDesktop

/// Local transcription: catalog pins, model downloads, the audio-path rule that
/// keeps remote audio decoded while sound is off, and meeting integration.
@MainActor final class LocalTranscriptionTests: XCTestCase {
    private func temporaryFolder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("listen-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testBundledCatalogPinsEveryFileToARevisionAndChecksum() throws {
        let catalog = ListenModelCatalog.bundled
        XCTAssertNotNil(catalog.vad)
        XCTAssertNotNil(catalog.model(ListenModelStore.defaultModel), "The recommended model is in the catalog")
        for model in catalog.models {
            XCTAssertTrue(model.pinned, "\(model.id) has an unpinned file")
            for file in model.files {
                let url = file.url.absoluteString
                XCTAssertTrue(url.range(of: #"/resolve/[0-9a-f]{40}/"#, options: .regularExpression) != nil
                              || url.contains("/releases/download/"), "\(file.name) is not pinned to a revision")
            }
            let keys: [String: [String]] = ["nemo_transducer": ["encoder", "decoder", "joiner", "tokens"],
                "nemo_ctc": ["model", "tokens"], "whisper": ["encoder", "decoder", "tokens"], "silero_vad": ["model"],
                ListenModelStore.coreMLGigaAMKind: ["encoder", "decoder", "joint", "tokens"],
                ListenModelStore.coreMLGigaAMV4Kind: ["encoder", "runtime", "window", "mel", "head"],
                VoiceCloneSupport.kind: [], VoxCPM2GPUModelCatalog.kind: []]
            if model.kind == VoiceCloneSupport.kind {
                XCTAssertNotNil(model.config["architecture"])
                XCTAssertTrue(model.files.contains { $0.name == "model.json" })
            }
            for key in try XCTUnwrap(keys[model.kind], model.kind) {
                let name = try XCTUnwrap(model.config[key], "\(model.id) misses \(key)")
                // A Core ML package is a folder: its files are downloaded under its name.
                XCTAssertTrue(model.files.contains { $0.name == name || $0.name.hasPrefix(name + "/") },
                              "\(model.id): \(key) names a file it does not download")
            }
        }
    }

    /// Downloads from local files: verified, marked installed, ready only with the VAD.
    /// A downloaded catalog counts only with the update key's signature over its exact
    /// bytes, the same schema and runtime, a higher revision and pinned files.
    /// Review finding 2: the speech model stayed loaded for the app's life. It is freed
    /// once the last transcribing meeting stops, and not while another still runs.
    func testRecognizerUnloadsOnlyWhenTheLastMeetingStops() async throws {
        let recognizer = LocalSpeechRecognizer()
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("no-model-\(UUID().uuidString)")
        // Missing files: loading fails in Swift (no native runtime is touched).
        let model = ListenRecognizerModel.coreMLGigaAM(.init(encoder: missing, decoder: missing, joint: missing, tokens: missing, cache: missing))
        recognizer.acquire(model); recognizer.acquire(model)
        XCTAssertEqual(recognizer.userCount, 2)
        recognizer.release()
        XCTAssertFalse(recognizer.isLoaded)
        XCTAssertEqual(recognizer.unloads, 0, "another meeting still transcribes")
        recognizer.release()
        _ = recognizer.isLoaded   // drains the queue
        XCTAssertEqual(recognizer.unloads, 1)
        XCTAssertEqual(recognizer.userCount, 0)
        recognizer.release()
        XCTAssertEqual(recognizer.userCount, 0, "an extra release never goes negative")
        recognizer.warmUp(model)
        XCTAssertFalse(recognizer.isLoaded, "a warm-up with no meeting keeps nothing loaded")
        XCTAssertEqual(recognizer.userCount, 0)

        let delayed = LocalSpeechRecognizer(idleUnloadDelay: 0.25)
        delayed.acquire(model)
        delayed.release()
        XCTAssertEqual(delayed.unloads, 0, "idle unload grace window avoids immediate CoreML teardown")
        try await Task.sleep(for: .milliseconds(80))
        delayed.acquire(model)
        XCTAssertEqual(delayed.unloads, 0, "re-acquiring inside grace window cancels pending unload")
        delayed.release()
        for _ in 0..<40 where delayed.unloads == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(delayed.unloads, 1, "model unloads after grace window expires with zero users")
    }

    func testRecognizerPublishesLoadingPhaseDuringLoad() {
        let recognizer = LocalSpeechRecognizer()
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("no-model-\(UUID().uuidString)")
        let model = ListenRecognizerModel.coreMLGigaAM(.init(encoder: missing, decoder: missing, joint: missing, tokens: missing, cache: missing))
        var phases: [LocalSpeechRecognizerPhase] = []
        let cancellable = recognizer.runtime.sink { phases.append($0.phase) }
        defer { cancellable.cancel() }

        recognizer.prepare(model)
        _ = recognizer.isLoaded   // drains the queue

        XCTAssertTrue(phases.contains(.loading), "load must publish .loading while model preparation/compilation is in flight, saw: \(phases)")
        XCTAssertEqual(phases.last, .failed)
    }

    func testSignedCatalogVerification() throws {
        let key = Curve25519.Signing.PrivateKey(), publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let current = ListenModelCatalog(schemaVersion: 1, runtime: "sherpa-onnx 2.0.1", revision: 3, models: [])
        func catalog(revision: Int = 4, runtime: String = "sherpa-onnx 2.0.1", sha: String = String(repeating: "a", count: 64)) -> Data {
            let json: [String: Any] = ["schemaVersion": 1, "runtime": runtime, "revision": revision, "models": [[
                "id": "new-model", "role": "listen", "title": "New", "kind": "nemo_ctc", "languages": ["ru"], "licence": "MIT",
                "source": "https://example.test/m", "config": ["model": "m.onnx"],
                "files": [["name": "m.onnx", "size": 1, "url": "https://example.test/m.onnx", "sha256": sha]]]]]
            return try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        }
        let good = catalog()
        let accepted = try XCTUnwrap(ListenModelCatalog.verified(good, signature: try key.signature(for: good), publicKey: publicKey, over: current))
        XCTAssertEqual(accepted.revision, 4)
        XCTAssertNotNil(accepted.model("new-model"))
        var tampered = good; tampered[tampered.count - 3] ^= 1
        XCTAssertNil(ListenModelCatalog.verified(tampered, signature: try key.signature(for: good), publicKey: publicKey, over: current))
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertNil(ListenModelCatalog.verified(good, signature: try key.signature(for: good), publicKey: otherKey, over: current))
        XCTAssertNil(ListenModelCatalog.verified(good, signature: try key.signature(for: good), publicKey: nil, over: current),
                     "Builds without the update key never use a downloaded catalog")
        for data in [catalog(revision: 3), catalog(runtime: "other"), catalog(sha: "not-a-hash")] {
            XCTAssertNil(ListenModelCatalog.verified(data, signature: try key.signature(for: data), publicKey: publicKey, over: current))
        }
    }

    func testStoreDownloadsVerifiesAndDeletesModels() async throws {
        let source = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func file(_ name: String, _ text: String) throws -> ListenModelCatalog.File {
            let url = source.appendingPathComponent(name); try Data(text.utf8).write(to: url)
            return .init(name: name, size: Int64(text.utf8.count), url: url, sha256: try ListenModelStore.sha256(of: url))
        }
        let vad = ListenModelCatalog.Model(id: "vad", role: "vad", title: "VAD", kind: "silero_vad", featureDim: nil, languages: [],
            licence: "MIT", source: source, files: [try file("vad.onnx", "vad")], config: ["model": "vad.onnx"])
        let listen = ListenModelCatalog.Model(id: "giga", role: "listen", title: "Giga", kind: "nemo_ctc", featureDim: 64,
            languages: ["ru"], licence: "MIT", source: source,
            files: [try file("model.onnx", "weights"), try file("tokens.txt", "a 0")], config: ["model": "model.onnx", "tokens": "tokens.txt"])
        var tampered = listen.files[1]; tampered = .init(name: tampered.name, size: tampered.size, url: tampered.url, sha256: String(repeating: "0", count: 64))
        let bad = ListenModelCatalog.Model(id: "bad", role: "listen", title: "Bad", kind: "nemo_ctc", featureDim: 64, languages: ["ru"],
            licence: "MIT", source: source, files: [tampered], config: ["model": "tokens.txt", "tokens": "tokens.txt"])
        let defaults = UserDefaults(suiteName: "listen-\(UUID())")!
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [vad, listen, bad]),
                                     root: temporaryFolder(), defaults: defaults)
        store.selectedID = "giga"; store.enabled = true
        XCTAssertFalse(store.ready)
        store.download(listen)
        for _ in 0..<200 where !(store.state(listen).installed && store.state(vad).installed) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.state(listen), .installed); XCTAssertEqual(store.state(vad), .installed, "The VAD comes with a listen model")
        XCTAssertTrue(store.ready)
        guard case .sherpa(let configuration) = try XCTUnwrap(store.recognizerModel()), case .nemoCTC = configuration.kind else {
            return XCTFail("CTC configuration")
        }
        XCTAssertNotNil(store.vadURL)
        let reloaded = ListenModelStore(catalog: store.catalog, root: store.root, defaults: defaults)
        XCTAssertTrue(reloaded.ready, "Installed state and choice survive a restart")
        store.download(bad)
        for _ in 0..<200 { if case .failed = store.state(bad) { break }; try await Task.sleep(for: .milliseconds(20)) }
        guard case .failed = store.state(bad) else { return XCTFail("A checksum mismatch fails") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(bad).appendingPathComponent("tokens.txt").path))
        store.delete(listen)
        XCTAssertEqual(store.state(listen), .absent); XCTAssertFalse(store.ready)
    }

    func testCancelledDownloadCannotOverwriteImmediateRetry() async throws {
        let source = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let url = source.appendingPathComponent("model.bin")
        let contents = Data("voice model fixture".utf8)
        try contents.write(to: url)
        let file = ListenModelCatalog.File(name: "model.bin", size: Int64(contents.count), url: url,
                                           sha256: try ListenModelStore.sha256(of: url))
        let model = ListenModelCatalog.Model(id: "retry", role: "vad", title: "Retry", kind: "test", featureDim: nil,
                                             languages: [], licence: "test", source: source, files: [file], config: [:])
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [model]),
                                     root: temporaryFolder(), defaults: UserDefaults(suiteName: "listen-\(UUID())")!)
        store.download(model)
        store.cancel(model)
        store.download(model)
        for _ in 0..<200 where !store.state(model).installed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.state(model), .installed)
        XCTAssertEqual(try Data(contentsOf: store.folder(model).appendingPathComponent(file.name)), contents)
    }

    func testModelSwitchKeepsWorkingSelectionAcrossFailureCancelAndRelaunch() async throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func model(_ id: String, role: String = "listen", badHash: Bool = false) throws -> ListenModelCatalog.Model {
            let url = source.appendingPathComponent("\(id).bin")
            let bytes = Data(id.utf8); try bytes.write(to: url)
            let file = ListenModelCatalog.File(name: "\(id).bin", size: Int64(bytes.count), url: url,
                sha256: badHash ? String(repeating: "0", count: 64) : try ListenModelStore.sha256(of: url))
            return .init(id: id, role: role, title: id, kind: role == "vad" ? "silero_vad" : "nemo_ctc", featureDim: nil, languages: [],
                         licence: "test", source: source, files: [file], config: role == "vad" ? ["model": file.name] : ["model": file.name, "tokens": file.name])
        }
        let old = try model("old"), replacement = try model("replacement"), bad = try model("bad", badHash: true)
        let vad = try model("vad", role: "vad")
        let catalog = ListenModelCatalog(schemaVersion: 1, runtime: "test", models: [old, replacement, bad, vad])
        let defaults = UserDefaults(suiteName: "listen-switch-\(UUID())")!
        defaults.set(old.id, forKey: ListenModelStore.modelKey)
        let store = ListenModelStore(catalog: catalog, root: root, defaults: defaults)
        store.enabled = true
        store.download(old)
        for _ in 0..<200 where !store.ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.ready)

        store.selectModel(bad)
        for _ in 0..<200 { if case .failed = store.state(bad) { break }; try await Task.sleep(for: .milliseconds(20)) }
        guard case .failed = store.state(bad) else { return XCTFail("A bad checksum must fail") }
        XCTAssertEqual(store.selectedID, old.id)
        XCTAssertEqual(store.pendingID, bad.id)
        XCTAssertTrue(store.ready, "A failed replacement must not interrupt the installed model")

        let restarted = ListenModelStore(catalog: catalog, root: root, defaults: defaults)
        XCTAssertEqual(restarted.selectedID, old.id)
        XCTAssertEqual(restarted.pendingID, bad.id)
        XCTAssertEqual(restarted.state(bad), .absent, "A relaunch must not silently restart a download")
        restarted.cancelPendingSelection()
        XCTAssertNil(restarted.pendingID)
        XCTAssertEqual(restarted.selectedID, old.id)

        restarted.selectModel(replacement)
        restarted.cancelPendingSelection()
        XCTAssertEqual(restarted.selectedID, old.id)
        XCTAssertNil(restarted.pendingID)
        restarted.selectModel(replacement)
        for _ in 0..<200 where restarted.selectedID != replacement.id { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(restarted.selectedID, replacement.id)
        XCTAssertNil(restarted.pendingID)
        XCTAssertTrue(restarted.state(old).installed)
        XCTAssertTrue(restarted.ready)
    }

    func testPendingModelWaitsForFailedDetectorThenActivatesOnRetry() async throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func model(_ id: String, role: String, available: Bool = true) throws -> ListenModelCatalog.Model {
            let bytes = Data(id.utf8), url = source.appendingPathComponent("\(id).bin")
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            if available { try bytes.write(to: url) }
            let file = ListenModelCatalog.File(name: "\(id).bin", size: Int64(bytes.count), url: url, sha256: digest)
            return .init(id: id, role: role, title: id, kind: role == "vad" ? "silero_vad" : "nemo_ctc", featureDim: nil, languages: [],
                         licence: "test", source: source, files: [file], config: role == "vad" ? ["model": file.name] : ["model": file.name, "tokens": file.name])
        }
        let replacement = try model("new", role: "listen")
        let vad = try model("vad", role: "vad", available: false)
        let defaults = UserDefaults(suiteName: "listen-detector-\(UUID())")!
        defaults.set("previous", forKey: ListenModelStore.modelKey)
        let previous = try model("previous", role: "listen")
        let replacementFolder = root.appendingPathComponent(replacement.id, isDirectory: true)
        try FileManager.default.createDirectory(at: replacementFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: replacement.files[0].url, to: replacementFolder.appendingPathComponent(replacement.files[0].name))
        try "\(replacement.files[0].name) \(replacement.files[0].sha256)".write(
            to: replacementFolder.appendingPathComponent(".verified"), atomically: true, encoding: .utf8)
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [previous, replacement, vad]),
                                     root: root, defaults: defaults)
        XCTAssertTrue(store.state(replacement).installed)
        store.selectModel(replacement)
        for _ in 0..<200 {
            if store.state(replacement).installed, case .failed = store.state(vad) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.state(replacement).installed)
        guard case .failed = store.state(vad) else { return XCTFail("The missing detector must fail") }
        XCTAssertEqual(store.selectedID, previous.id)
        XCTAssertEqual(store.pendingID, replacement.id)
        try Data("vad".utf8).write(to: vad.files[0].url)
        store.download(vad)
        for _ in 0..<200 where store.pendingID != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(store.pendingID)
        XCTAssertEqual(store.selectedID, replacement.id)
    }

    func testInstalledReplacementCannotActivateWithoutDetectorInCatalog() throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data("weights".utf8), url = source.appendingPathComponent("model.bin")
        try bytes.write(to: url)
        let file = ListenModelCatalog.File(name: "model.bin", size: Int64(bytes.count), url: url,
                                           sha256: try ListenModelStore.sha256(of: url))
        func model(_ id: String) -> ListenModelCatalog.Model {
            .init(id: id, role: "listen", title: id, kind: "nemo_ctc", featureDim: nil, languages: [],
                  licence: "test", source: source, files: [file], config: ["model": file.name, "tokens": file.name])
        }
        let previous = model("previous"), replacement = model("replacement")
        let folder = root.appendingPathComponent(replacement.id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: folder.appendingPathComponent(file.name))
        try "\(file.name) \(file.sha256)".write(to: folder.appendingPathComponent(".verified"), atomically: true, encoding: .utf8)
        let defaults = UserDefaults(suiteName: "listen-no-vad-\(UUID())")!
        defaults.set(previous.id, forKey: ListenModelStore.modelKey)
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [previous, replacement]),
                                     root: root, defaults: defaults)
        store.selectModel(replacement)
        XCTAssertEqual(store.selectedID, previous.id)
        XCTAssertEqual(store.pendingID, replacement.id)
        store.refresh()
        XCTAssertEqual(store.selectedID, previous.id)
        XCTAssertEqual(store.pendingID, replacement.id)
    }

    func testReadyReplacementWaitsForSharedRecognizerToBecomeIdle() async throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data("fixture".utf8), url = source.appendingPathComponent("weights")
        try bytes.write(to: url)
        let file = ListenModelCatalog.File(name: "weights", size: Int64(bytes.count), url: url,
                                           sha256: try ListenModelStore.sha256(of: url))
        func model(_ id: String, role: String) -> ListenModelCatalog.Model {
            .init(id: id, role: role, title: id, kind: role == "vad" ? "silero_vad" : "nemo_ctc", featureDim: nil,
                  languages: [], licence: "test", source: source, files: [file],
                  config: role == "vad" ? ["model": file.name] : ["model": file.name, "tokens": file.name])
        }
        let old = model("old", role: "listen"), replacement = model("new", role: "listen"), vad = model("vad", role: "vad")
        for item in [old, replacement, vad] {
            let folder = root.appendingPathComponent(item.id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent(file.name))
            try "\(file.name) \(file.sha256)".write(to: folder.appendingPathComponent(".verified"), atomically: true, encoding: .utf8)
        }
        let defaults = UserDefaults(suiteName: "listen-busy-\(UUID())")!
        defaults.set(old.id, forKey: ListenModelStore.modelKey)
        let users = CurrentValueSubject<Int, Never>(1)
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [old, replacement, vad]),
                                     root: root, defaults: defaults, recognizerUserCount: { users.value },
                                     recognizerUserChanges: users.eraseToAnyPublisher())
        store.enabled = true
        store.selectModel(replacement)
        XCTAssertEqual(store.selectedID, old.id)
        XCTAssertEqual(store.pendingID, replacement.id)
        XCTAssertTrue(store.ready)
        users.send(0)
        for _ in 0..<100 where store.pendingID != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.selectedID, replacement.id)
        XCTAssertNil(store.pendingID)
    }

    func testInvalidDownloadedModelOrDetectorNeverActivates() throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data("fixture".utf8), url = source.appendingPathComponent("weights")
        try bytes.write(to: url)
        let file = ListenModelCatalog.File(name: "weights", size: Int64(bytes.count), url: url,
                                           sha256: try ListenModelStore.sha256(of: url))
        func model(_ id: String, role: String, config: [String: String]) -> ListenModelCatalog.Model {
            .init(id: id, role: role, title: id, kind: role == "vad" ? "silero_vad" : "nemo_ctc", featureDim: nil,
                  languages: [], licence: "test", source: source, files: [file], config: config)
        }
        let old = model("old", role: "listen", config: ["model": "weights", "tokens": "weights"])
        let invalid = model("invalid", role: "listen", config: ["model": "weights", "tokens": "not-pinned"])
        let vad = model("vad", role: "vad", config: ["model": "not-pinned"])
        for item in [old, invalid, vad] {
            let folder = root.appendingPathComponent(item.id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent(file.name))
            try "\(file.name) \(file.sha256)".write(to: folder.appendingPathComponent(".verified"), atomically: true, encoding: .utf8)
        }
        let defaults = UserDefaults(suiteName: "listen-config-\(UUID())")!
        defaults.set(old.id, forKey: ListenModelStore.modelKey)
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [old, invalid, vad]),
                                     root: root, defaults: defaults)
        store.enabled = true
        XCTAssertFalse(store.detectorConfigurationReady)
        XCTAssertFalse(store.ready)
        XCTAssertFalse(store.modelConfigurationReady(invalid))
        store.selectModel(invalid)
        XCTAssertEqual(store.selectedID, old.id)
        XCTAssertEqual(store.pendingID, invalid.id)
    }

    /// Sound off normally stops output; local transcription keeps it running so
    /// WebRTC still decodes remote audio, and the mixer stays at zero.
    func testTranscriptionKeepsOutputAvailableWhileSoundIsOff() {
        XCTAssertFalse(GuestPhysicalAudioAvailability(input: false, playoutRequested: false, sharedNativeOwner: false).output)
        XCTAssertTrue(GuestPhysicalAudioAvailability(input: false, playoutRequested: false, sharedNativeOwner: false, transcription: true).output)
        XCTAssertTrue(GuestPhysicalAudioAvailability(input: false, playoutRequested: false, sharedNativeOwner: true, transcription: true).output)
    }

    func testLocalLinesJoinLiveTextAndCatchUp() async throws {
        let model = NativeDesktopMeetingModel(destination: try .verified(URL(string: "https://example.test/calls/local")!, engine: .guest),
            name: "Local", title: "Fixture", engine: nil)
        let now = Date()
        model.receiveLocalLineForTesting(.init(id: "local-1", trackID: "TR_a", text: "Бюджет утверждён.", start: now.addingTimeInterval(-3), end: now))
        XCTAssertEqual(model.transcript.map(\.text), ["Бюджет утверждён."])
        XCTAssertEqual(model.localTranscript.first?.participantName, L("Participant"), "Unknown speakers get a neutral name")
        guard case .line(_, let time) = try XCTUnwrap(model.liveTextRows().first) else { return XCTFail("line") }
        XCTAssertEqual(time, now.addingTimeInterval(-3), "Live text shows when it was spoken")
        XCTAssertTrue(model.catchUp.timeline.segments.contains { $0.text == "Бюджет утверждён." }, "Catch up keeps local text")
        _ = await model.leave()
    }

    /// Your own lines carry your name and are marked as yours, so Live text and
    /// the judge can tell what you already said.
    func testMicrophoneLinesAreYours() async throws {
        let model = NativeDesktopMeetingModel(destination: try .verified(URL(string: "https://example.test/calls/mic")!, engine: .guest),
            name: "Vitalii", title: "Fixture", engine: nil)
        let now = Date()
        model.receiveLocalLineForTesting(.init(id: "local-2", trackID: MeetingTranscriber.localTrackID, text: "Я подключусь через минуту.",
            start: now.addingTimeInterval(-2), end: now))
        let line = try XCTUnwrap(model.localTranscript.first)
        XCTAssertEqual(line.participantName, "Vitalii"); XCTAssertTrue(line.isOwn)
        XCTAssertFalse(model.transcribesMicrophone, "Nothing is transcribed before the meeting confirms an unmuted microphone")
        _ = await model.leave()
    }

    private var unavailableSpeechModel: ListenRecognizerModel {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return .coreMLGigaAM(.init(encoder: missing, decoder: missing, joint: missing, tokens: missing, cache: missing))
    }

    func testRecognizerDistinguishesOverloadFromMissingModel() async {
        let recognizer = LocalSpeechRecognizer()
        let model = unavailableSpeechModel
        let overloaded: LocalSpeechRecognizer.DropReason? = await withCheckedContinuation { continuation in
            recognizer.transcribe([Float](repeating: 0, count: 16_000 * 91), model: model) { text, _, reason in
                XCTAssertNil(text)
                continuation.resume(returning: reason)
            }
        }
        XCTAssertEqual(overloaded, .recognitionBacklog)
        let unavailable: LocalSpeechRecognizer.DropReason? = await withCheckedContinuation { continuation in
            recognizer.transcribe([Float](repeating: 0, count: 160), model: model) { text, _, reason in
                XCTAssertNil(text)
                continuation.resume(returning: reason)
            }
        }
        XCTAssertEqual(unavailable, .modelUnavailable)
    }

    func testTranscriptCombinesAdjacentGapsWithoutHidingInterveningSpeech() {
        let start = Date(timeIntervalSince1970: 1_000)
        func gap(_ id: String, _ offset: TimeInterval, _ end: TimeInterval, reason: String = "decode") -> MeetingWorkspaceEvent {
            var event = MeetingWorkspaceEvent(id: id, kind: .captureGap, occurredAt: start + offset, source: reason)
            event.endedAt = start + end
            return event
        }
        var session = MeetingWorkspaceSession(id: UUID(), title: "Fixture", startedAt: start,
            calendarSeriesID: nil, roomIdentity: nil)
        session.events = [gap("one", 0, 2), gap("two", 2.5, 4),
            .init(id: "speech", kind: .transcript, occurredAt: start + 4.2, text: "Captured words"),
            gap("three", 4.5, 5), gap("four", 10, 11), gap("five", 11, 12, reason: "modelUnavailable")]
        let projected = session.visibleEvents
        XCTAssertEqual(projected.map(\.id), ["one", "speech", "three", "four", "five"])
        XCTAssertEqual(projected.first?.endedAt, start + 4)
        XCTAssertEqual(session.events.count, 6, "Original capture evidence remains intact")
    }

    func testIncomingAudioSharesOneBoundAcrossTracksAndMicrophone() async throws {
        let worker = DispatchQueue(label: "test.transcription.audio-backlog")
        var gaps: [DateInterval] = []
        let transcriber = MeetingTranscriber(model: unavailableSpeechModel, vadModel: temporaryFolder(), queue: worker,
            onDropped: { start, end, reason in
                XCTAssertEqual(reason, .audioBacklog)
                gaps.append(DateInterval(start: start, end: end))
            }) { _ in }
        var sinks: [MeetingAudioSink] = []
        let sources = ["one", "two", "three"].map { trackID in
            MeetingAudioSource(id: trackID, participantIdentity: trackID,
                attach: { sinks.append($0) }, detach: { _ in })
        }
        transcriber.update(sources)
        XCTAssertEqual(sinks.count, sources.count)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        func buffer(_ frames: Int) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData?[0][0] = 0.5
            return buffer
        }
        let frame = try buffer(160)
        let oversized = try buffer(MeetingTranscriber.maxPendingBytes / MemoryLayout<Float>.size + 1)
        let release = DispatchSemaphore(value: 0)
        worker.async { XCTAssertEqual(release.wait(timeout: .now() + 10), .success) }
        transcriber.feedLocal(oversized)  // Muted input must not consume the budget or register a gap.
        transcriber.setLocalCapture(true)
        sinks[0].render(pcmBuffer: oversized)
        let extraFrames = 32
        for i in 0..<(MeetingTranscriber.maxPendingBuffers + extraFrames) {
            if i.isMultiple(of: 4) { transcriber.feedLocal(frame) }
            else { sinks[i % sinks.count].render(pcmBuffer: frame) }
        }
        transcriber.stop()
        sinks[0].render(pcmBuffer: oversized)  // A callback already in flight at detach.
        release.signal()

        let summary = await transcriber.waitForDelivery()
        let expected = (Double(oversized.frameLength) + Double(extraFrames) * 160) / 16_000
        XCTAssertEqual(summary.droppedSeconds, expected, accuracy: 0.0001)
        XCTAssertEqual(summary.droppedSecondsByReason[.audioBacklog] ?? 0, expected, accuracy: 0.0001)
        XCTAssertNil(summary.droppedSecondsByReason[.decodeFailure])
        XCTAssertEqual(gaps.count, 1, "The journal receives one gap for a burst of dropped buffers")
        XCTAssertEqual(summary.audioSeconds, 0, "Cancelling discards pending raw audio before voice detection")
        XCTAssertEqual(transcriber.trackCount, 0)
    }

    func testHangUpDisconnectsWhileTranscriptionWorkerIsBlocked() async throws {
        let engine = LocalFallbackEngine()
        let preferences = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let listenStore = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: []),
            root: temporaryFolder(), defaults: preferences)
        let meeting = NativeDesktopMeetingModel(destination: try .verified(URL(string: "https://example.test/calls/leave")!, engine: .guest),
            name: "Guest", title: "Hang up", engine: engine, joinReadiness: .init(camera: .off),
            listenStore: listenStore)
        let library = MeetingLibraryController(root: temporaryFolder())
        meeting.meetingLibrary = library
        try await meeting.connect()
        let worker = DispatchQueue(label: "test.transcription.blocked-leave")
        let model = unavailableSpeechModel
        let transcriber = MeetingTranscriber(model: model, vadModel: temporaryFolder(), queue: worker) { _ in }
        meeting.installLocalTranscriberForTesting(transcriber, model: model)

        let release = DispatchSemaphore(value: 0)
        engine.onLeave = { release.signal() }
        worker.async {
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success,
                "Hang Up waited for transcription before disconnecting the engine")
        }
        let clean = await meeting.leave()
        XCTAssertTrue(clean)
        XCTAssertEqual(engine.snapshot.phase, .left)
        _ = await transcriber.waitForDelivery()
        XCTAssertNotNil(library.workspaceJournal.session(id: meeting.workspaceSessionID)?.endedAt)
        await library.close()
    }

    func testFlushingStopDeliversFinalUtteranceBeforeReturningSummary() async throws {
        let (speech, transcriber, lines) = try await speechFixture()
        // Omit the fixture's trailing second of silence and leave immediately.
        transcriber.feedForTesting(trackID: "speaker", samples: Array(speech.dropLast(16_000)))
        transcriber.stop(flushing: true)
        transcriber.stop()
        let summary = await transcriber.waitForDelivery()
        XCTAssertEqual(lines.value.count, 1)
        XCTAssertTrue(lines.value.first?.text.contains("Молдавии") == true)
        XCTAssertEqual(summary.lines, lines.value.count)
    }

    /// Microphone capture is a gate: audio fed while it is off is dropped, and
    /// turning it off ends the open utterance instead of waiting for silence.
    func testMicrophoneCaptureGate() async throws {
        let (speech, transcriber, lines) = try await speechFixture()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        func feed(_ samples: ArraySlice<Float>) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for (i, s) in samples.enumerated() { buffer.floatChannelData![0][i] = s }
            transcriber.feedLocal(buffer)
            transcriber.waitForTesting()
        }
        for offset in stride(from: 0, to: speech.count, by: 160) { feed(speech[offset..<min(speech.count, offset + 160)]) }
        transcriber.waitForTesting()
        XCTAssertEqual(transcriber.currentSummary.microphoneSeconds, 0, "Audio while capture is off is dropped")
        transcriber.setLocalCapture(true)
        for offset in stride(from: 0, to: speech.count, by: 160) { feed(speech[offset..<min(speech.count, offset + 160)]) }
        transcriber.setLocalCapture(false)
        for _ in 0..<300 where lines.value.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let line = try XCTUnwrap(lines.value.first)
        XCTAssertEqual(line.trackID, MeetingTranscriber.localTrackID)
        XCTAssertTrue(line.text.contains("Молдавии"), line.text)
        transcriber.waitForTesting(); try await Task.sleep(for: .milliseconds(300)); transcriber.waitForTesting()
        XCTAssertEqual(lines.value.count, 1, "One spoken sentence is one line")
        XCTAssertGreaterThanOrEqual(transcriber.currentSummary.microphoneUtterances, 1)
        XCTAssertGreaterThan(transcriber.currentSummary.microphoneSeconds, 1)
        transcriber.stop()
    }

    /// Review finding 3: lines were dated from the first buffer plus a sample count, so a
    /// playout stall dated every later line early by the gap and pushed it out of the
    /// judge's three-minute window. Each buffer now re-anchors to its arrival time.
    func testLineTimesFollowTheWallClockAcrossAPlayoutStall() async throws {
        let (audio, transcriber, lines) = try await speechFixture()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let start = Date(timeIntervalSince1970: 1_793_000_000)
        final class Clock: @unchecked Sendable { var value: Date; init(_ value: Date) { self.value = value } }
        let clock = Clock(start)
        transcriber.now = { clock.value }
        transcriber.setLocalCapture(true)
        func feed(_ samples: ArraySlice<Float>) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            for (i, s) in samples.enumerated() { buffer.floatChannelData![0][i] = s }
            transcriber.waitForTesting()
            clock.value += Double(samples.count) / 16_000
            transcriber.feedLocal(buffer)
        }
        for offset in stride(from: 0, to: 16_000, by: 160) { feed(audio[offset..<offset + 160]) }
        transcriber.waitForTesting()
        clock.value += 300   // no audio for five minutes
        for offset in stride(from: 16_000, to: audio.count, by: 160) { feed(audio[offset..<min(audio.count, offset + 160)]) }
        transcriber.setLocalCapture(false)
        for _ in 0..<300 where lines.value.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let line = try XCTUnwrap(lines.value.first)
        XCTAssertGreaterThanOrEqual(line.start.timeIntervalSince(start), 300, "dated after the stall, not before it")
        XCTAssertLessThan(line.end.timeIntervalSince(start), 301 + Double(audio.count) / 16_000)
        transcriber.stop()
    }

    private final class Lines: @unchecked Sendable { var value: [MeetingTranscriber.Line] = [] }
    /// Real models (downloaded by Experiments/ASRBench/asr_bench.py) and the FLEURS sample.
    private func speechFixture() async throws -> ([Float], MeetingTranscriber, Lines) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../.build/asr-bench").standardizedFileURL
        let folder = root.appendingPathComponent("models/gigaam-v3-rnnt-punct")
        let vad = root.appendingPathComponent("models/silero-vad/silero_vad.onnx")
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("encoder.int8.onnx").path),
              FileManager.default.fileExists(atPath: vad.path),
              let file = try? AVAudioFile(forReading: root.appendingPathComponent("sample-ru.wav")),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw XCTSkip("Run Experiments/ASRBench/asr_bench.py --fleurs 1 first")
        }
        try file.read(into: buffer)
        let speech = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        let lines = Lines()
        let transcriber = MeetingTranscriber(model: .sherpa(.init(kind: .nemoTransducer(
            encoder: folder.appendingPathComponent("encoder.int8.onnx"), decoder: folder.appendingPathComponent("decoder.onnx"),
            joiner: folder.appendingPathComponent("joiner.onnx")), tokens: folder.appendingPathComponent("tokens.txt"), featureDimension: 64)),
            vadModel: vad, recognizer: LocalSpeechRecognizer()) { lines.value.append($0) }
        return ([Float](repeating: 0, count: 16_000) + speech + [Float](repeating: 0, count: 16_000), transcriber, lines)
    }

    /// Speech fed in 10 ms pieces becomes one line with the right text and times.
    func testMeetingTranscriberTurnsSpeechIntoALine() async throws {
        let (audio, transcriber, box) = try await speechFixture()
        var lines: [MeetingTranscriber.Line] { box.value }
        for offset in stride(from: 0, to: audio.count, by: 160) {
            transcriber.feedForTesting(trackID: "TR_a", samples: Array(audio[offset..<min(audio.count, offset + 160)]))
        }
        transcriber.feedForTesting(trackID: "TR_a", samples: [], end: true)
        for _ in 0..<300 where lines.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.text.contains("Молдавии"), line.text)
        XCTAssertEqual(line.trackID, "TR_a"); XCTAssertLessThan(line.start, line.end)
        XCTAssertEqual(lines.count, 1, "Silence produces no extra lines")
        XCTAssertEqual(transcriber.currentSummary.droppedSeconds, 0)
        transcriber.stop()
    }

    /// A service that is transcribing, but will not show the transcript, uses this Mac.
    /// An installed model starts even when the Settings switch is off. A missing model
    /// waits for an explicit download and does not change that switch.
    func testHiddenServerTranscriptUsesLocalTranscriptionWithoutTheGlobalSwitch() async throws {
        let source = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func file(_ name: String, _ text: String) throws -> ListenModelCatalog.File {
            let url = source.appendingPathComponent(name); try Data(text.utf8).write(to: url)
            return .init(name: name, size: Int64(text.utf8.count), url: url, sha256: try ListenModelStore.sha256(of: url))
        }
        let vad = ListenModelCatalog.Model(id: "vad", role: "vad", title: "VAD", kind: "silero_vad", featureDim: nil, languages: [],
            licence: "MIT", source: source, files: [try file("vad.onnx", "vad")], config: ["model": "vad.onnx"])
        let listen = ListenModelCatalog.Model(id: "giga", role: "listen", title: "Giga", kind: "nemo_ctc", featureDim: 64,
            languages: ["ru"], licence: "MIT", source: source,
            files: [try file("model.onnx", "weights"), try file("tokens.txt", "a 0")], config: ["model": "model.onnx", "tokens": "tokens.txt"])
        let defaults = UserDefaults(suiteName: "listen-fallback-\(UUID().uuidString)")!
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "test", models: [vad, listen]),
                                     root: temporaryFolder(), defaults: defaults)
        store.selectedID = listen.id
        XCTAssertFalse(store.enabled)
        let engine = LocalFallbackEngine()
        let model = NativeDesktopMeetingModel(destination: try .verified(URL(string: "https://jazz.example/sber-hidden")!, engine: .guest),
            name: "Guest", title: "Hidden transcript", engine: engine, listenStore: store)
        addTeardownBlock { _ = await model.leave() }
        try await model.connect()

        var hidden = GuestMeetingSnapshot()
        hidden.transcriptionStatus = .active
        hidden.transcriptNetworkRestricted = true
        hidden.connected = true
        model.receiveFeaturesForTesting(hidden)
        guard case .ask(let bytes) = model.localTranscriptFallbackPrompt else {
            return XCTFail("A missing model asks before downloading")
        }
        XCTAssertEqual(bytes, listen.size + vad.size)
        XCTAssertFalse(model.transcribingLocally)
        XCTAssertNotEqual(model.transcriptionIndicator, .local)
        model.declineLocalTranscriptFallback()
        XCTAssertNil(model.localTranscriptFallbackPrompt)
        XCTAssertTrue(model.canRestartLocalTranscriptFallback)
        model.reconsiderLocalTranscriptFallback()
        guard case .ask = model.localTranscriptFallbackPrompt else { return XCTFail("The offer returns") }
        model.acceptLocalTranscriptFallback()
        for _ in 0..<200 where !model.transcribingLocally { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.transcribingLocally, "Accepting the download starts local transcription")
        XCTAssertEqual(model.transcriptionIndicator, .local)
        XCTAssertFalse(store.enabled, "This meeting does not change the Settings switch")
        XCTAssertNil(model.localTranscriptFallbackPrompt)
        XCTAssertEqual(model.participationTranscriptSource, .localRoomAudio)

        model.localTranscriptionPaused = true
        XCTAssertFalse(model.transcribingLocally)
        model.localTranscriptionPaused = false
        XCTAssertTrue(model.transcribingLocally, "Pause still belongs to this meeting")

        hidden.permissions.canViewTranscript = true
        model.receiveFeaturesForTesting(hidden)
        XCTAssertFalse(model.transcribingLocally, "A readable service transcript replaces local transcription")
        XCTAssertEqual(model.transcriptionIndicator, .on)
        XCTAssertEqual(model.participationTranscriptSource, .service)

        hidden.permissions.canViewTranscript = false
        store.delete(listen); store.delete(vad)
        model.receiveFeaturesForTesting(hidden)
        XCTAssertFalse(model.transcribingLocally)
        guard case .ask = model.localTranscriptFallbackPrompt else { return XCTFail("Deleting the model asks again") }
        model.declineLocalTranscriptFallback()
        store.download(listen)
        for _ in 0..<200 where !(store.recognizerModel() != nil && store.vadURL != nil) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.recognizerModel())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(model.transcribingLocally, "Declining keeps a later download from starting this meeting")
        XCTAssertTrue(model.canRestartLocalTranscriptFallback)
        model.reconsiderLocalTranscriptFallback()
        XCTAssertTrue(model.transcribingLocally)
    }

    func testSilentRemoteTracksSkipVADAllocation() async throws {
        let transcriber = MeetingTranscriber(model: unavailableSpeechModel, vadModel: temporaryFolder()) { _ in }
        var sinks: [MeetingAudioSink] = []
        let sources = (0..<20).map { index in
            MeetingAudioSource(id: "silent-\(index)", participantIdentity: "p-\(index)",
                attach: { sinks.append($0) }, detach: { _ in })
        }
        transcriber.update(sources)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let silent = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        silent.frameLength = 480
        for _ in 0..<10 {
            for sink in sinks { sink.render(pcmBuffer: silent) }
            transcriber.waitForTesting()
        }
        XCTAssertEqual(transcriber.activeSpeakerCountForTesting, 0, "Digital silence on muted remote tracks must not instantiate per-speaker VADs")
        XCTAssertEqual(transcriber.currentSummary.audioSeconds, 0)
        transcriber.stop()
        _ = await transcriber.waitForDelivery()
    }

    func testOutdatedV3DetectionUpgradePromptEligibilityAndSafeMeetingSwitch() async throws {
        let source = temporaryFolder(), root = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func file(_ name: String) throws -> ListenModelCatalog.File {
            let url = source.appendingPathComponent(UUID().uuidString)
            try Data(name.utf8).write(to: url)
            return .init(name: name, size: Int64(name.utf8.count), url: url, sha256: try ListenModelStore.sha256(of: url))
        }
        let vad = ListenModelCatalog.Model(id: "silero-vad", role: "vad", title: "VAD", kind: "silero_vad",
                                           featureDim: nil, languages: [], licence: "MIT", source: source,
                                           files: [try file("vad.onnx")], config: ["model": "vad.onnx"])
        let v3 = ListenModelCatalog.Model(id: ListenModelStore.previousDefaultModel, role: "listen", title: "GigaAM v3",
                                          kind: "nemo_ctc", featureDim: 64, languages: ["ru"], licence: "MIT", source: source,
                                          files: [try file("v3.onnx"), try file("tokens.txt")],
                                          config: ["model": "v3.onnx", "tokens": "tokens.txt"])
        let v4 = ListenModelCatalog.Model(id: ListenModelStore.defaultModel, role: "listen", title: "GigaAM v4 INT8",
                                          kind: ListenModelStore.coreMLGigaAMV4Kind, featureDim: 64, languages: ["ru", "en"],
                                          licence: "MIT", source: source,
                                          files: [try file("runtime.json"), try file("window.f32"), try file("mel.f32"),
                                                  try file("e2e.f32"), try file("encoder-1024/stage-00.mlpackage/Manifest.json")],
                                          config: ["encoder": "encoder-1024/stage-00.mlpackage", "runtime": "runtime.json",
                                                   "window": "window.f32", "mel": "mel.f32", "head": "e2e.f32"])
        let catalog = ListenModelCatalog(schemaVersion: 1, runtime: "test", models: [vad, v4, v3])
        let defaults = UserDefaults(suiteName: "listen-upgrade-\(UUID())")!
        var activeUsers = 1
        let userChanges = PassthroughSubject<Int, Never>()
        let store = ListenModelStore(catalog: catalog, root: root, defaults: defaults,
                                     recognizerUserCount: { activeUsers },
                                     recognizerUserChanges: userChanges.eraseToAnyPublisher())
        store.download(v3)
        for _ in 0..<200 where !(store.state(v3).installed && store.state(vad).installed) {
            try await Task.sleep(for: .milliseconds(20))
        }
        store.selectModel(v3)
        for _ in 0..<50 where store.selectedID != v3.id {
            userChanges.send(0); activeUsers = 0; break
        }
        activeUsers = 1
        userChanges.send(1)
        let restarted = ListenModelStore(catalog: catalog, root: root, defaults: defaults,
                                         recognizerUserCount: { activeUsers },
                                         recognizerUserChanges: userChanges.eraseToAnyPublisher())
        XCTAssertTrue(restarted.isSelectedModelOutdated)
        XCTAssertTrue(restarted.shouldPresentUpgradePromptOnBoot)

        // Active meeting prevents immediate disruption while background download completes.
        restarted.startRecommendedModelUpgrade()
        for _ in 0..<200 where !restarted.state(v4).installed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(restarted.selectedID, v3.id, "Active meeting keeps v3 running until transcription ends")
        XCTAssertEqual(restarted.pendingID, v4.id)

        activeUsers = 0
        userChanges.send(0)
        for _ in 0..<50 where restarted.selectedID != v4.id {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(restarted.selectedID, v4.id, "Switches seamlessly once no meeting is active")
        XCTAssertFalse(restarted.isSelectedModelOutdated)
        XCTAssertFalse(restarted.shouldPresentUpgradePromptOnBoot)

        // Fresh store with local transcription disabled does not prompt uninvited on boot.
        let freshStore = ListenModelStore(catalog: catalog, root: temporaryFolder(), defaults: UserDefaults(suiteName: "listen-fresh-\(UUID())")!)
        XCTAssertFalse(freshStore.shouldPresentUpgradePromptOnBoot)
        freshStore.enabled = true
        XCTAssertTrue(freshStore.shouldPresentUpgradePromptOnBoot)
    }

    private func stubCoreMLV4Model(computeUnits: MLComputeUnits = .cpuAndNeuralEngine) -> ListenRecognizerModel {
        let base = temporaryFolder()
        return .coreMLGigaAMV4(.init(
            encoder: base.appendingPathComponent("stage-00.mlpackage"),
            runtime: base.appendingPathComponent("runtime.json"),
            window: base.appendingPathComponent("window.f32"),
            mel: base.appendingPathComponent("mel.f32"),
            head: base.appendingPathComponent("e2e.f32"),
            cache: base.appendingPathComponent("compiled"),
            computeUnits: computeUnits
        ))
    }

    func testMeetingInterruptsColdANEWorkerRunsCPUFallbackAndResumesANEWhenIdle() async throws {
        let firstANEStarted = expectation(description: "First ANE warmUp started")
        let allowFirstANEExit = DispatchSemaphore(value: 0)
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var aneAttempts = 0
            var cpuLoads = 0
            func nextANE() -> Int { lock.withLock { aneAttempts += 1; return aneAttempts } }
            func incCPU() { lock.withLock { cpuLoads += 1 } }
        }
        let state = State()
        let model = stubCoreMLV4Model(computeUnits: .cpuAndNeuralEngine)
        let recognizer = LocalSpeechRecognizer(idleUnloadDelay: 0) { requested in
            switch requested {
            case .coreMLGigaAMV4(let cfg) where cfg.computeUnits == .cpuOnly:
                state.incCPU()
                return { _ in "cpu-fallback-text" }
            case .coreMLGigaAMV4:
                let attempt = state.nextANE()
                if attempt == 1 {
                    firstANEStarted.fulfill()
                    allowFirstANEExit.wait()
                }
                return { _ in "ane-text" }
            default:
                XCTFail("Unexpected model: \(requested)")
                return { _ in "" }
            }
        }

        recognizer.warmUp(model)
        await fulfillment(of: [firstANEStarted], timeout: 2)
        XCTAssertEqual(recognizer.runtimeSnapshot.phase, .loading)

        recognizer.acquire(model)
        let firstText: String? = await withCheckedContinuation { cont in
            recognizer.transcribe([Float](repeating: 0.1, count: 1600), model: model) { text, _, _ in
                cont.resume(returning: text)
            }
        }
        XCTAssertEqual(firstText, "cpu-fallback-text", "Meeting during cold ANE compile must interrupt worker and run on CPU immediately")
        XCTAssertTrue(recognizer.runtimeSnapshot.usingFallback)
        XCTAssertEqual(state.cpuLoads, 1)

        allowFirstANEExit.signal()
        recognizer.release()
        for _ in 0..<100 where recognizer.runtimeSnapshot.preparedModel != model {
            try await Task.sleep(for: .milliseconds(10))
        }
        recognizer.waitForIdleForTesting()
        XCTAssertEqual(recognizer.runtimeSnapshot.preparedModel, model, "Deferred ANE preparation must resume once idle")
        XCTAssertGreaterThanOrEqual(state.aneAttempts, 2)

        recognizer.acquire(model)
        let secondText: String? = await withCheckedContinuation { cont in
            recognizer.transcribe([Float](repeating: 0.1, count: 1600), model: model) { text, _, _ in
                cont.resume(returning: text)
            }
        }
        XCTAssertEqual(secondText, "ane-text", "Next meeting uses warm ANE worker")
        XCTAssertFalse(recognizer.runtimeSnapshot.usingFallback)
        recognizer.release()
        recognizer.waitForIdleForTesting()
    }

    func testWarmUpReleasesModelWhenIdle() {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var loads = 0
            func inc() { lock.withLock { loads += 1 } }
        }
        let box = Box()
        let model = stubCoreMLV4Model(computeUnits: .cpuAndNeuralEngine)
        let recognizer = LocalSpeechRecognizer(idleUnloadDelay: 0) { _ in
            box.inc()
            return { _ in "ok" }
        }

        recognizer.warmUp(model)
        recognizer.waitForIdleForTesting()

        XCTAssertEqual(box.loads, 1)
        XCTAssertEqual(recognizer.runtimeSnapshot.preparedModel, model)
        XCTAssertFalse(recognizer.isLoaded)
        XCTAssertEqual(recognizer.runtimeSnapshot.phase, .unloaded)
        XCTAssertEqual(recognizer.unloads, 1)
    }

    func testAcquireAndImmediateReleaseSkipsStaleReload() {
        let queueBusy = DispatchSemaphore(value: 0)
        let releaseQueue = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var targetLoads = 0
            func incTarget() { lock.withLock { targetLoads += 1 } }
        }
        let box = Box()
        let dir = temporaryFolder()
        let blocker = ListenRecognizerModel.sherpa(.init(kind: .nemoCTC(model: dir.appendingPathComponent("b.onnx")),
                                                         tokens: dir.appendingPathComponent("bt.txt"), featureDimension: 80, threads: 1))
        let target = ListenRecognizerModel.sherpa(.init(kind: .nemoCTC(model: dir.appendingPathComponent("t.onnx")),
                                                        tokens: dir.appendingPathComponent("tt.txt"), featureDimension: 80, threads: 1))
        let recognizer = LocalSpeechRecognizer(idleUnloadDelay: 0) { model in
            if model == blocker {
                queueBusy.signal()
                releaseQueue.wait()
            } else if model == target {
                box.incTarget()
            }
            return { _ in "ok" }
        }

        recognizer.prepare(blocker)
        XCTAssertEqual(queueBusy.wait(timeout: .now() + 2), .success)
        recognizer.acquire(target)
        recognizer.release()
        releaseQueue.signal()
        recognizer.waitForIdleForTesting()

        XCTAssertEqual(box.targetLoads, 0, "Immediate release before queued acquire load starts must skip loading target")
        XCTAssertEqual(recognizer.userCount, 0)
        XCTAssertFalse(recognizer.isLoaded)
    }

    func testTranscribeWithoutUsersUnloadsWhenIdle() async {
        let model = stubCoreMLV4Model(computeUnits: .cpuOnly)
        let recognizer = LocalSpeechRecognizer(idleUnloadDelay: 0) { _ in
            { _ in "wake-cmd" }
        }
        let text: String? = await withCheckedContinuation { cont in
            recognizer.transcribe([Float](repeating: 0.1, count: 1600), model: model) { text, _, _ in
                cont.resume(returning: text)
            }
        }
        recognizer.waitForIdleForTesting()
        XCTAssertEqual(text, "wake-cmd")
        XCTAssertFalse(recognizer.isLoaded, "Out-of-meeting transcribe must not permanently pin model memory when users == 0")
        XCTAssertEqual(recognizer.unloads, 1)
    }

    func testListenModelStoreTriggersWarmUpOnEnableSelectAndInstall() async throws {
        let source = temporaryFolder()
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func file(_ name: String) throws -> ListenModelCatalog.File {
            let url = source.appendingPathComponent(UUID().uuidString)
            try Data(name.utf8).write(to: url)
            return .init(name: name, size: Int64(name.utf8.count), url: url, sha256: try ListenModelStore.sha256(of: url))
        }
        let vad = ListenModelCatalog.Model(id: "silero-vad", role: "vad", title: "VAD", kind: "silero_vad",
                                           featureDim: nil, languages: [], licence: "MIT", source: source,
                                           files: [try file("vad.onnx")], config: ["model": "vad.onnx"])
        let m1 = ListenModelCatalog.Model(id: "m1", role: "listen", title: "M1", kind: "nemo_ctc",
                                          featureDim: 80, languages: ["ru"], licence: "MIT", source: source,
                                          files: [try file("m1.onnx"), try file("t1.txt")], config: ["model": "m1.onnx", "tokens": "t1.txt"])
        let m2 = ListenModelCatalog.Model(id: "m2", role: "listen", title: "M2", kind: "nemo_ctc",
                                          featureDim: 80, languages: ["en"], licence: "MIT", source: source,
                                          files: [try file("m2.onnx"), try file("t2.txt")], config: ["model": "m2.onnx", "tokens": "t2.txt"])

        var warmed: [ListenRecognizerModel] = []
        let root = temporaryFolder()
        let defaults = UserDefaults(suiteName: "listen-warmup-\(UUID())")!
        let store = ListenModelStore(catalog: .init(schemaVersion: 1, runtime: "r", models: [vad, m1, m2]),
                                     root: root, defaults: defaults) { warmed.append($0) }
        store.selectedID = m1.id
        store.enabled = true
        XCTAssertTrue(warmed.isEmpty, "Not installed yet")

        // Install VAD + m1 -> install completion triggers warmUp.
        store.download(m1)
        for _ in 0..<200 where !store.state(m1).installed || !store.state(vad).installed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(warmed.count, 1, "Install completion must trigger warmUp when store is enabled")

        // Install m2 -> switching selectedID when enabled & installed triggers warmUp.
        store.download(m2)
        for _ in 0..<200 where !store.state(m2).installed {
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterM2Install = warmed.count
        store.selectModel(m2)
        XCTAssertEqual(warmed.count, afterM2Install + 1, "Selecting an installed model must trigger warmUp")

        // Disabling then re-enabling triggers warmUp.
        store.enabled = false
        XCTAssertEqual(warmed.count, afterM2Install + 1)
        store.enabled = true
        XCTAssertEqual(warmed.count, afterM2Install + 2, "Enabling transcription with ready model must trigger warmUp")
    }

    func testFailedANESpecializationDoesNotMarkModelPrepared() {
        enum TestError: Error { case boom }
        let model = stubCoreMLV4Model(computeUnits: .cpuAndNeuralEngine)
        let recognizer = LocalSpeechRecognizer(idleUnloadDelay: 0) { _ in
            throw TestError.boom
        }

        recognizer.warmUp(model)
        recognizer.waitForIdleForTesting()

        XCTAssertNil(recognizer.runtimeSnapshot.preparedModel)
        XCTAssertEqual(recognizer.runtimeSnapshot.phase, .failed)
    }

    func testWarmANETimeoutEvictsStaleReceiptAndFallsBackToCPU() async throws {
        let base = temporaryFolder()
        let encoder = base.appendingPathComponent("stage-00.mlpackage")
        let spec = encoder.appendingPathComponent("Data/com.apple.CoreML/model.mlmodel")
        try FileManager.default.createDirectory(at: spec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mlmodel".utf8).write(to: spec)
        let cache = base.appendingPathComponent("compiled")
        let model = ListenRecognizerModel.coreMLGigaAMV4(.init(
            encoder: encoder,
            runtime: base.appendingPathComponent("runtime.json"),
            window: base.appendingPathComponent("window.f32"),
            mel: base.appendingPathComponent("mel.f32"),
            head: base.appendingPathComponent("e2e.f32"),
            cache: cache,
            computeUnits: .cpuAndNeuralEngine
        ))
        model.markReceiptReady()
        XCTAssertTrue(model.receiptReady)

        final class HangingWorker: SpeechWorkerConnection, @unchecked Sendable {
            var pid: Int32 { 1 }
            private let lock = NSLock()
            var interrupted = false
            func ping(timeout: TimeInterval) throws {}
            func prepare(_ model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
                Thread.sleep(forTimeInterval: timeout + 0.05)
                throw SpeechWorkerError.timedOut
            }
            func transcribe(_ samples: [Float], model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
                throw SpeechWorkerError.timedOut
            }
            func interrupt() { lock.withLock { interrupted = true } }
            func stop() { interrupt() }
        }
        let worker = HangingWorker()
        let recognizer = LocalSpeechRecognizer(
            idleUnloadDelay: 0,
            warmLoadTimeout: 0.05,
            coldPrepareTimeout: 0.05,
            workerFactory: { worker },
            loader: { requested in
                guard case .coreMLGigaAMV4(let cfg) = requested, cfg.computeUnits == .cpuOnly else {
                    XCTFail("Expected cpuOnly fallback")
                    return { _ in "" }
                }
                return { _ in "fallback-after-eviction" }
            }
        )

        recognizer.acquire(model)
        let text: String? = await withCheckedContinuation { cont in
            recognizer.transcribe([Float](repeating: 0.1, count: 1600), model: model) { text, _, _ in
                cont.resume(returning: text)
            }
        }
        XCTAssertEqual(text, "fallback-after-eviction")
        XCTAssertFalse(model.receiptReady, "Stale ANE receipt must be invalidated after warm-load timeout")
        XCTAssertTrue(recognizer.runtimeSnapshot.usingFallback)
        recognizer.release()
        recognizer.waitForIdleForTesting()
    }

    func testLowDiskSpaceSkipsANESpecializationAndUsesCPUFallback() async {
        final class WorkerSpy: SpeechWorkerConnection, @unchecked Sendable {
            var pid: Int32 { 1 }
            func ping(timeout: TimeInterval) throws {}
            func prepare(_ model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
                XCTFail("ANE worker must not launch when disk space is below threshold")
                return SpeechWorkerOutput(text: nil, loadSeconds: 0, decodeSeconds: 0, memoryBytes: nil)
            }
            func transcribe(_ samples: [Float], model: ListenRecognizerModel, timeout: TimeInterval) throws -> SpeechWorkerOutput {
                XCTFail("ANE worker must not launch when disk space is below threshold")
                return SpeechWorkerOutput(text: nil, loadSeconds: 0, decodeSeconds: 0, memoryBytes: nil)
            }
            func interrupt() {}
            func stop() {}
        }
        let model = stubCoreMLV4Model(computeUnits: .cpuAndNeuralEngine)
        let recognizer = LocalSpeechRecognizer(
            idleUnloadDelay: 0,
            availableDiskBytes: { _ in 500 * 1024 * 1024 },
            workerFactory: { WorkerSpy() },
            loader: { requested in
                guard case .coreMLGigaAMV4(let cfg) = requested, cfg.computeUnits == .cpuOnly else {
                    XCTFail("Expected cpuOnly fallback under low disk space")
                    return { _ in "" }
                }
                return { _ in "low-disk-cpu-text" }
            }
        )

        recognizer.warmUp(model)
        recognizer.waitForIdleForTesting()
        XCTAssertEqual(recognizer.runtimeSnapshot.fallbackReadyModel, model)
        XCTAssertEqual(recognizer.runtimeSnapshot.phase, .unloaded)

        recognizer.acquire(model)
        let text: String? = await withCheckedContinuation { cont in
            recognizer.transcribe([Float](repeating: 0.1, count: 1600), model: model) { text, _, _ in
                cont.resume(returning: text)
            }
        }
        XCTAssertEqual(text, "low-disk-cpu-text")
        recognizer.release()
        recognizer.waitForIdleForTesting()
    }

    func testRealSpeechWorkerProcessPingAndCleanStop() throws {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: SpeechWorkerProcess.name),
              FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("RockSpeechWorker auxiliary executable not embedded in test host")
        }
        let worker = try SpeechWorkerProcess(executable: url)
        try worker.ping(timeout: 5)
        worker.stop()
    }

    func testMeetingTranscriberShortCircuitsInactiveSilentInt16BuffersWithoutCopying() throws {
        let worker = DispatchQueue(label: "test.transcription.silence-shortcircuit")
        let transcriber = MeetingTranscriber(model: unavailableSpeechModel, vadModel: temporaryFolder(), queue: worker) { _ in }
        var sinks: [MeetingAudioSink] = []
        let source = MeetingAudioSource(id: "remote-1", participantIdentity: "remote-1",
            attach: { sinks.append($0) }, detach: { _ in })
        transcriber.update([source])
        let sink = try XCTUnwrap(sinks.first)

        let int16Format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let silent = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 160))
        silent.frameLength = 160
        if let ptr = silent.int16ChannelData?[0] {
            for i in 0..<160 { ptr[i] = 0 }
        }
        XCTAssertFalse(MeetingTranscriber.hasAudibleSignal(silent))

        // Block the worker queue to prove silent buffers on inactive tracks return before
        // taking budget or dispatching to `worker`.
        let release = DispatchSemaphore(value: 0)
        worker.async { XCTAssertEqual(release.wait(timeout: .now() + 10), .success) }
        for _ in 0..<(MeetingTranscriber.maxPendingBuffers * 2) {
            sink.render(pcmBuffer: silent)
        }
        // Audible buffer with Int16.min in the tail (> multiple of 8) must still detect signal and pass gate.
        let audible = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 11))
        audible.frameLength = 11
        let audiblePtr = try XCTUnwrap(audible.int16ChannelData?[0])
        for i in 0..<10 { audiblePtr[i] = 0 }
        audiblePtr[10] = Int16.min
        XCTAssertTrue(MeetingTranscriber.hasAudibleSignal(audible))
        sink.render(pcmBuffer: audible)

        release.signal()
        transcriber.waitForTesting()
        let summary = transcriber.currentSummary
        XCTAssertEqual(summary.droppedSeconds, 0, "Silent buffers on inactive tracks must short-circuit before backlog accounting")
    }
}

@MainActor private final class LocalFallbackEngine: NativeDesktopMeetingEngine {
    var onLeave: (() -> Void)?
    var onState: ((NativeDesktopExternalSnapshot) -> Void)?
    var onVideo: (([NativeDesktopExternalVideo]) -> Void)?
    var onLocalCamera: ((LKRTCVideoTrack?) -> Void)?
    var onTitle: ((String) -> Void)?
    var factory: LKRTCPeerConnectionFactory? { nil }
    var supportsLocalTranscription: Bool { true }
    private(set) var snapshot = NativeDesktopExternalSnapshot()
    var incomingVideo: [NativeDesktopExternalVideo] { [] }
    func connect(invitation: URL, name: String, quiet: Bool) async throws {
        snapshot.phase = .connected
        snapshot.playoutOn = !quiet
        onState?(snapshot)
    }
    func reconnect() async throws {}
    func setMicrophone(_ enabled: Bool) async throws { snapshot.microphoneOn = enabled; onState?(snapshot) }
    func setCamera(_ enabled: Bool) async throws {}
    func setPlayout(_ enabled: Bool) async throws { snapshot.playoutOn = enabled; onState?(snapshot) }
    func setScreenTrack(_ track: LKRTCVideoTrack?) async throws {}
    func leave() async -> Bool {
        snapshot.phase = .left
        onLeave?()
        onState?(snapshot)
        return true
    }
}
