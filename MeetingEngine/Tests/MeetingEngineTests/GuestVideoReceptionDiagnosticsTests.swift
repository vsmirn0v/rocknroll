import Foundation
import XCTest
@testable import MeetingEngine

@MainActor
final class GuestVideoReceptionDiagnosticsTests: XCTestCase {
    func testAudioOnlyReturnsNil() {
        var diagnostics = GuestVideoReceptionDiagnostics()
        XCTAssertNil(
            diagnostics.observe(
                at: 10,
                rows: [],
                expectedCount: 0,
                boundTracks: [],
                connected: true
            )
        )
    }

    func testStatusTransitionsHeartbeatResolutionAndFreezeTrigger() throws {
        var diagnostics = GuestVideoReceptionDiagnostics()
        let screenTrack = GuestVideoStallRecoveryMonitor.BoundTrack(
            trackID: "track-screen-1",
            publicationSID: "TR_screen_1",
            source: "SCREEN_SHARE"
        )
        let cameraTrack = GuestVideoStallRecoveryMonitor.BoundTrack(
            trackID: "track-camera-1",
            publicationSID: "TR_camera_1",
            source: "CAMERA"
        )
        let codecRows: [[String: Any]] = [
            ["type": "codec", "id": "codec-h264", "mimeType": "video/H264"],
            ["type": "codec", "id": "codec-vp9", "mimeType": "video/VP9"]
        ]

        let awaiting = try XCTUnwrap(
            diagnostics.observe(
                at: 0,
                rows: codecRows,
                expectedCount: 1,
                boundTracks: [],
                connected: true
            )
        )
        XCTAssertEqual(awaiting["status"] as? String, "awaiting-receiver")

        let noPackets = try XCTUnwrap(
            diagnostics.observe(
                at: 2,
                rows: codecRows + [[
                    "type": "inbound-rtp",
                    "kind": "video",
                    "trackIdentifier": "track-screen-1",
                    "codecId": "codec-h264",
                    "packetsReceived": 0,
                    "framesDecoded": 0,
                    "frameWidth": 0,
                    "frameHeight": 0,
                    "freezeCount": 0
                ]],
                expectedCount: 1,
                boundTracks: [screenTrack],
                connected: true
            )
        )
        XCTAssertEqual(noPackets["status"] as? String, "no-packets")

        let noDecoded = try XCTUnwrap(
            diagnostics.observe(
                at: 4,
                rows: codecRows + [[
                    "type": "inbound-rtp",
                    "kind": "video",
                    "trackIdentifier": "track-screen-1",
                    "codecId": "codec-h264",
                    "packetsReceived": 15,
                    "framesDecoded": 0,
                    "frameWidth": 0,
                    "frameHeight": 0,
                    "freezeCount": 0
                ]],
                expectedCount: 1,
                boundTracks: [screenTrack],
                connected: true
            )
        )
        XCTAssertEqual(noDecoded["status"] as? String, "no-decoded-frames")

        func receivingRows(width: Int = 2940, height: Int = 1672, freezes: Int = 0, packets: Int = 40, decoded: Int = 5) -> [[String: Any]] {
            codecRows + [
                [
                    "type": "inbound-rtp",
                    "kind": "video",
                    "trackIdentifier": "track-screen-1",
                    "codecId": "codec-h264",
                    "packetsReceived": packets,
                    "framesDecoded": decoded,
                    "frameWidth": width,
                    "frameHeight": height,
                    "freezeCount": freezes
                ],
                [
                    "type": "inbound-rtp",
                    "kind": "video",
                    "trackIdentifier": "track-camera-1",
                    "codecId": "codec-vp9",
                    "packetsReceived": 25,
                    "framesDecoded": 10,
                    "frameWidth": 1280,
                    "frameHeight": 720,
                    "freezeCount": 0
                ]
            ]
        }

        let receiving = try XCTUnwrap(
            diagnostics.observe(
                at: 6,
                rows: receivingRows(),
                expectedCount: 2,
                boundTracks: [screenTrack, cameraTrack],
                connected: true
            )
        )
        XCTAssertEqual(receiving["status"] as? String, "receiving")
        XCTAssertEqual(receiving["expectedTracks"] as? Int, 2)
        XCTAssertEqual(receiving["boundTracks"] as? Int, 2)
        let streams = try XCTUnwrap(receiving["streams"] as? [[String: Any]])
        XCTAssertEqual(streams.count, 2)
        XCTAssertEqual(streams[0]["source"] as? String, "CAMERA")
        XCTAssertEqual(streams[0]["codec"] as? String, "vp9")
        XCTAssertEqual(streams[1]["source"] as? String, "SCREEN_SHARE")
        XCTAssertEqual(streams[1]["codec"] as? String, "h264")
        XCTAssertEqual(streams[1]["width"] as? Int, 2940)
        XCTAssertEqual(streams[1]["height"] as? Int, 1672)

        // Steady state is suppressed until 30s after lastLog (at t=6).
        XCTAssertNil(
            diagnostics.observe(
                at: 35,
                rows: receivingRows(packets: 80, decoded: 15),
                expectedCount: 2,
                boundTracks: [screenTrack, cameraTrack],
                connected: true
            )
        )
        XCTAssertNotNil(
            diagnostics.observe(
                at: 36,
                rows: receivingRows(packets: 90, decoded: 18),
                expectedCount: 2,
                boundTracks: [screenTrack, cameraTrack],
                connected: true
            )
        )

        // Resolution change triggers immediate log.
        let resized = try XCTUnwrap(
            diagnostics.observe(
                at: 38,
                rows: receivingRows(width: 1920, height: 1080, packets: 100, decoded: 20),
                expectedCount: 2,
                boundTracks: [screenTrack, cameraTrack],
                connected: true
            )
        )
        let resizedStreams = try XCTUnwrap(resized["streams"] as? [[String: Any]])
        XCTAssertEqual(resizedStreams[1]["width"] as? Int, 1920)
        XCTAssertEqual(resizedStreams[1]["height"] as? Int, 1080)

        // Freeze increase triggers immediate log.
        let frozen = try XCTUnwrap(
            diagnostics.observe(
                at: 40,
                rows: receivingRows(width: 1920, height: 1080, freezes: 1, packets: 105, decoded: 20),
                expectedCount: 2,
                boundTracks: [screenTrack, cameraTrack],
                connected: true
            )
        )
        let frozenStreams = try XCTUnwrap(frozen["streams"] as? [[String: Any]])
        XCTAssertEqual(frozenStreams[1]["freezeCount"] as? Int, 1)
    }

    func testEmittedFieldsContainNoRawWebRTCIdentifiersOrPII() throws {
        var diagnostics = GuestVideoReceptionDiagnostics()
        let secretTrackID = "webrtc-track-secret-999"
        let secretPublicationSID = "TR_secret_pub_888"
        let fields = try XCTUnwrap(
            diagnostics.observe(
                at: 1,
                rows: [
                    ["type": "codec", "id": "codec-1", "mimeType": "video/h264"],
                    [
                        "type": "inbound-rtp",
                        "kind": "video",
                        "trackIdentifier": secretTrackID,
                        "codecId": "codec-1",
                        "packetsReceived": 12,
                        "framesDecoded": 3,
                        "frameWidth": 1920,
                        "frameHeight": 1080,
                        "freezeCount": 0
                    ]
                ],
                expectedCount: 1,
                boundTracks: [.init(trackID: secretTrackID, publicationSID: secretPublicationSID, source: "SCREEN_SHARE")],
                connected: true
            )
        )
        let jsonData = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertFalse(jsonString.contains(secretTrackID))
        XCTAssertFalse(jsonString.contains(secretPublicationSID))
    }

    func testPixelBufferResolutionSupportBounds() {
        XCTAssertTrue(NativeVideoPixelBuffer.supports(width: 5120, height: 2880))
        XCTAssertTrue(NativeVideoPixelBuffer.supports(width: 5120, height: 1440))
#if os(macOS)
        XCTAssertTrue(NativeVideoPixelBuffer.supports(width: 6016, height: 3384))
#endif
        XCTAssertFalse(NativeVideoPixelBuffer.supports(width: 8192, height: 8192))
        XCTAssertFalse(NativeVideoPixelBuffer.supports(width: 0, height: 1080))
    }

    func testGuestMeetingFeaturesKeepsSharingScreenWhenMutedAndUnmutedTracksCoexist() {
        var features = GuestMeetingFeatures()
        features.receive([
            "event": "joined",
            "payload": [
                "roomId": "room-1",
                "participant": [
                    "participantId": "local-1",
                    "name": "Local",
                    "permissions": [
                        "canViewParticipants": true
                    ]
                ],
                "participantGroup": [
                    "groupId": "group-1",
                    "name": "Test Room",
                    "participants": [
                        ["participantId": "local-1", "name": "Local"],
                        ["participantId": "remote-1", "name": "Presenter"]
                    ]
                ]
            ]
        ])

        features.updateRTC([[
            "sid": "PA_remote",
            "identity": "remote-1",
            "version": 1,
            "tracks": [
                ["sid": "TR_new", "type": "VIDEO", "source": "SCREEN_SHARE", "muted": false],
                ["sid": "TR_old", "type": "VIDEO", "source": "SCREEN_SHARE", "muted": true]
            ]
        ]])

        let presenter = features.snapshot.participants.first { $0.id == "remote-1" }
        XCTAssertEqual(presenter?.sharingScreen, true)
    }
}
