import Foundation

/// PII-free inbound video reception diagnostics for one Guest subscriber.
/// Never emits participant names, participant IDs, track SIDs, or raw WebRTC IDs.
struct GuestVideoReceptionDiagnostics {
    private var lastSignature: [String] = []
    private var lastLog: TimeInterval = -.infinity
    private var previousFreezes: [String: Int] = [:]

    mutating func reset() {
        lastSignature.removeAll()
        lastLog = -.infinity
        previousFreezes.removeAll()
    }

    mutating func observe(
        at now: TimeInterval,
        rows: [[String: Any]]?,
        expectedCount: Int,
        boundTracks: [GuestVideoStallRecoveryMonitor.BoundTrack],
        connected: Bool
    ) -> [String: Any]? {
        guard expectedCount > 0 else {
            reset()
            return nil
        }

        var codecsByID: [String: String] = [:]
        if let rows {
            for row in rows where (row["type"] as? String) == "codec" {
                guard let id = row["id"] as? String else { continue }
                codecsByID[id] = Self.normalizedCodec(row["mimeType"] as? String)
            }
        }

        let sortedTracks = boundTracks.sorted { lhs, rhs in
            let leftSource = lhs.source ?? "UNKNOWN"
            let rightSource = rhs.source ?? "UNKNOWN"
            if leftSource != rightSource { return leftSource < rightSource }
            return lhs.trackID < rhs.trackID
        }

        var streams: [[String: Any]] = []
        streams.reserveCapacity(min(sortedTracks.count, 6))
        var streamSignatures: [String] = []
        streamSignatures.reserveCapacity(sortedTracks.count)

        var anyPackets = false
        var decodedCount = 0
        var anyFreezeIncreased = false
        var nextFreezes: [String: Int] = [:]

        for bound in sortedTracks {
            let row = rows?.first {
                ($0["type"] as? String) == "inbound-rtp" &&
                ($0["kind"] as? String) == "video" &&
                ($0["trackIdentifier"] as? String) == bound.trackID
            }
            let source = bound.source ?? "UNKNOWN"
            let codec = (row?["codecId"] as? String).flatMap { codecsByID[$0] } ?? "unknown"
            let packets = (row?["packetsReceived"] as? NSNumber)?.intValue ?? 0
            let framesDecoded = (row?["framesDecoded"] as? NSNumber)?.intValue ?? 0
            let width = (row?["frameWidth"] as? NSNumber)?.intValue ?? 0
            let height = (row?["frameHeight"] as? NSNumber)?.intValue ?? 0
            let freezes = (row?["freezeCount"] as? NSNumber)?.intValue ?? 0

            if packets > 0 { anyPackets = true }
            if framesDecoded > 0 { decodedCount += 1 }
            if let prior = previousFreezes[bound.publicationSID], freezes > prior {
                anyFreezeIncreased = true
            }
            nextFreezes[bound.publicationSID] = freezes

            streamSignatures.append("\(source):\(codec):\(width)x\(height):\(framesDecoded > 0 ? 1 : 0):\(packets > 0 ? 1 : 0)")
            if streams.count < 6 {
                streams.append([
                    "source": source,
                    "codec": codec,
                    "packetsReceived": packets,
                    "framesDecoded": framesDecoded,
                    "width": width,
                    "height": height,
                    "freezeCount": freezes
                ])
            }
        }
        previousFreezes = nextFreezes

        let status: String
        if !connected {
            status = "transport-disconnected"
        } else if rows == nil {
            status = "stats-unavailable"
        } else if sortedTracks.isEmpty {
            status = "awaiting-receiver"
        } else if !anyPackets {
            status = "no-packets"
        } else if decodedCount == 0 {
            status = "no-decoded-frames"
        } else if decodedCount < sortedTracks.count {
            status = "partial"
        } else {
            status = "receiving"
        }

        let signature = [status] + streamSignatures
        guard anyFreezeIncreased || signature != lastSignature || now - lastLog >= 30 else {
            return nil
        }
        lastSignature = signature
        lastLog = now

        return [
            "status": status,
            "transportConnected": connected,
            "expectedTracks": expectedCount,
            "boundTracks": sortedTracks.count,
            "streams": streams
        ]
    }

    private static func normalizedCodec(_ mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "video/h264": return "h264"
        case "video/vp8": return "vp8"
        case "video/vp9": return "vp9"
        case "video/av1": return "av1"
        default: return "unknown"
        }
    }
}
