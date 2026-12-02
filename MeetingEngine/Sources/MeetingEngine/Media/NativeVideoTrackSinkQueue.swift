import Foundation
import LiveKitWebRTC

/// Serializes WebRTC video renderer attachment and removal off the main thread.
/// `LKRTCVideoTrack.add(_:)` and `remove(_:)` perform synchronous blocking calls onto
/// WebRTC's worker thread, which can deadlock `@MainActor` if WebRTC is stalled.
public enum NativeVideoTrackSinkQueue {
    private static let queue = DispatchQueue(label: "RockNRoll.webrtc.video-sink", qos: .userInitiated)
    private static let cacheLock = NSLock()
    private static var latestFrames: [ObjectIdentifier: CachedTrackFrame] = [:]

    private final class CachedTrackFrame {
        weak var track: LKRTCVideoTrack?
        var frame: LKRTCVideoFrame

        init(track: LKRTCVideoTrack, frame: LKRTCVideoFrame) {
            self.track = track
            self.frame = frame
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
#endif
}
