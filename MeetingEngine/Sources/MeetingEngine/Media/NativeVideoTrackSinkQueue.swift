import Foundation
import LiveKitWebRTC

/// Serializes WebRTC video renderer attachment and removal off the main thread.
/// `LKRTCVideoTrack.add(_:)` and `remove(_:)` perform synchronous blocking calls onto
/// WebRTC's worker thread, which can deadlock `@MainActor` if WebRTC is stalled.
public enum NativeVideoTrackSinkQueue {
    private static let queue = DispatchQueue(label: "RockNRoll.webrtc.video-sink", qos: .userInitiated)

    public static func add(_ sink: any LKRTCVideoRenderer, to track: LKRTCVideoTrack) {
        queue.async { track.add(sink) }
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
