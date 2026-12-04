import Foundation
@preconcurrency import LiveKitWebRTC

/// Serializes WebRTC video renderer attachment and removal off the main thread.
/// `LKRTCVideoTrack.add(_:)` and `remove(_:)` perform synchronous blocking calls onto
/// WebRTC's worker thread, which can deadlock `@MainActor` if WebRTC is stalled.
public enum NativeVideoTrackSinkQueue {
    private static let queue = DispatchQueue(label: "RockNRoll.webrtc.video-sink", qos: .userInitiated)
    private static let trackControlQueue = DispatchQueue(label: "RockNRoll.webrtc.track-control", qos: .userInitiated)
    private static let cacheLock = NSLock()
    private static var latestFrames: [ObjectIdentifier: CachedTrackFrame] = [:]
    private static let trackEnableQueue = CoalescingControlQueue<LKRTCMediaStreamTrack, Bool>(queue: trackControlQueue) {
        $0.isEnabled = $1
    }
    private static let audioVolumeQueue = CoalescingControlQueue<LKRTCAudioTrack, Double>(queue: trackControlQueue) {
        $0.source.volume = $1
    }

    private final class CachedTrackFrame {
        weak var track: LKRTCVideoTrack?
        var frame: LKRTCVideoFrame

        init(track: LKRTCVideoTrack, frame: LKRTCVideoFrame) {
            self.track = track
            self.frame = frame
        }
    }

    private final class CoalescingControlQueue<Target: AnyObject, Value: Equatable>: @unchecked Sendable {
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var states: [ObjectIdentifier: Entry] = [:]
        private let apply: (Target, Value) -> Void

        private final class Entry {
            weak var target: Target?
            var desired: Value
            var scheduled = false

            init(target: Target, desired: Value) {
                self.target = target
                self.desired = desired
            }
        }

        init(queue: DispatchQueue, apply: @escaping (Target, Value) -> Void) {
            self.queue = queue
            self.apply = apply
        }

        func set(_ value: Value, for target: Target) {
            let key = ObjectIdentifier(target)
            lock.lock()
            states = states.filter { $0.value.target != nil }
            let entry: Entry
            if let existing = states[key], existing.target === target {
                entry = existing
                entry.desired = value
            } else {
                entry = Entry(target: target, desired: value)
                states[key] = entry
            }
            let shouldSchedule = !entry.scheduled
            if shouldSchedule { entry.scheduled = true }
            lock.unlock()

            guard shouldSchedule else { return }
            queue.async { [self] in
                while true {
                    lock.lock()
                    guard let target = entry.target else {
                        entry.scheduled = false
                        if states[key] === entry { states.removeValue(forKey: key) }
                        lock.unlock()
                        return
                    }
                    let latest = entry.desired
                    lock.unlock()

                    apply(target, latest)

                    lock.lock()
                    if entry.desired == latest || entry.target == nil {
                        entry.scheduled = false
                        if entry.target == nil, states[key] === entry { states.removeValue(forKey: key) }
                        lock.unlock()
                        return
                    }
                    lock.unlock()
                }
            }
        }
    }

    public static func cacheLatestFrame(_ frame: LKRTCVideoFrame, for track: LKRTCVideoTrack) {
        let key = ObjectIdentifier(track)
        cacheLock.lock()
        latestFrames = latestFrames.filter { $0.value.track != nil }
        latestFrames[key] = CachedTrackFrame(track: track, frame: frame)
        cacheLock.unlock()
    }

    public static func clearLatestFrame(for track: LKRTCVideoTrack) {
        let key = ObjectIdentifier(track)
        cacheLock.lock()
        latestFrames.removeValue(forKey: key)
        latestFrames = latestFrames.filter { $0.value.track != nil }
        cacheLock.unlock()
    }

    public static func latestFrame(for track: LKRTCVideoTrack) -> LKRTCVideoFrame? {
        let key = ObjectIdentifier(track)
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let entry = latestFrames[key], entry.track === track else { return nil }
        return entry.frame
    }

    public static func add(_ sink: any LKRTCVideoRenderer, to track: LKRTCVideoTrack) {
        queue.async {
            let cachedBefore = latestFrame(for: track)
            if let cachedBefore { sink.renderFrame(cachedBefore) }
            track.add(sink)
            let cachedAfter = latestFrame(for: track)
            if let cachedAfter, cachedBefore == nil || cachedAfter.timeStampNs != cachedBefore?.timeStampNs {
                sink.renderFrame(cachedAfter)
            }
        }
    }

    public static func remove(_ sink: any LKRTCVideoRenderer, from track: LKRTCVideoTrack) {
        queue.async { track.remove(sink) }
    }

    public static func setTrackEnabled(_ enabled: Bool, on track: LKRTCMediaStreamTrack) {
        trackEnableQueue.set(enabled, for: track)
    }

    public static func setAudioSourceVolume(_ volume: Double, on track: LKRTCAudioTrack) {
        audioVolumeQueue.set(volume.isFinite ? max(0, volume) : 0, for: track)
    }

    public static func makeVideoSource(factory: LKRTCPeerConnectionFactory, screenCast: Bool = false) async -> LKRTCVideoSource {
        await withCheckedContinuation { continuation in
            trackControlQueue.async {
                let source = screenCast ? factory.videoSource(forScreenCast: true) : factory.videoSource()
                continuation.resume(returning: source)
            }
        }
    }

    public static func makeVideoTrack(factory: LKRTCPeerConnectionFactory, source: LKRTCVideoSource, trackId: String) async -> LKRTCVideoTrack {
        await withCheckedContinuation { continuation in
            trackControlQueue.async {
                continuation.resume(returning: factory.videoTrack(with: source, trackId: trackId))
            }
        }
    }

    public static func makeVideoTrack(factory: LKRTCPeerConnectionFactory, screenCast: Bool, trackId: String) async -> (source: LKRTCVideoSource, track: LKRTCVideoTrack) {
        await withCheckedContinuation { continuation in
            trackControlQueue.async {
                let source = screenCast ? factory.videoSource(forScreenCast: true) : factory.videoSource()
                let track = factory.videoTrack(with: source, trackId: trackId)
                continuation.resume(returning: (source, track))
            }
        }
    }

#if DEBUG
    public static func enqueueForTesting(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    public static func blockForTesting() -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        return { gate.signal() }
    }

    public static func drainForTesting() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    public static func blockTrackControlForTesting() -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        trackControlQueue.async { gate.wait() }
        return { gate.signal() }
    }

    public static func drainTrackControlForTesting() async {
        await withCheckedContinuation { continuation in
            trackControlQueue.async { continuation.resume() }
        }
    }
#endif
}
