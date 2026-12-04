import ConferenceCore
import Foundation
import LiveKitWebRTC
import XCTest
@testable import MeetingEngine

@MainActor
final class GuestSoftSignalingRecoveryTests: XCTestCase {
    private func makeOfferSDP(videoStreamID: String? = nil) async throws -> String {
        let factory = LKRTCPeerConnectionFactory()
        let config = LKRTCConfiguration()
        config.iceServers = []
        let peer = factory.peerConnection(with: config, constraints: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: nil)!
        defer { peer.close() }
        let initConfig = LKRTCRtpTransceiverInit()
        initConfig.direction = .recvOnly
        _ = peer.addTransceiver(of: .audio, init: initConfig)
        if let videoStreamID {
            let videoInit = LKRTCRtpTransceiverInit()
            videoInit.direction = .sendRecv
            videoInit.streamIds = [videoStreamID]
            let source = factory.videoSource()
            let track = factory.videoTrack(with: source, trackId: videoStreamID.split(separator: "|").last.map(String.init) ?? "video-1")
            _ = peer.addTransceiver(with: track, init: videoInit)
        }
        let offer = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<LKRTCSessionDescription, Error>) in
            peer.offer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, err in
                if let err { cont.resume(throwing: err) }
                else if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: GuestPeerError.malformed) }
            }
        }
        return offer.sdp
    }

    private func makeAnswerSDP(forOffer sdp: String) async throws -> String {
        let factory = LKRTCPeerConnectionFactory()
        let config = LKRTCConfiguration()
        config.iceServers = []
        let peer = factory.peerConnection(with: config, constraints: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: nil)!
        defer { peer.close() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: sdp)) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        let answer = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<LKRTCSessionDescription, Error>) in
            peer.answer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, err in
                if let err { cont.resume(throwing: err) }
                else if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: GuestPeerError.malformed) }
            }
        }
        return answer.sdp
    }

    private final class ProbeEventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[String: Any]] = []

        func append(line: String) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            lock.lock()
            items.append(obj)
            lock.unlock()
        }

        var events: [[String: Any]] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private func makeMockTransport(
        url: URL,
        roomID: String = "room-1",
        origin: URL? = nil,
        additionalHeaders: [String: String] = [:],
        offerSDP: String,
        groupID: String = "group-1",
        sessionID: String = "sess-1",
        otherParticipants: [[String: Any]] = [],
        onConnect: @escaping () async throws -> Void = {},
        onJoinPayload: (@MainActor ([String: Any]) -> Void)? = nil,
        onMediaIn: (@Sendable (GuestTransport, String, [String: Any]) async throws -> Void)? = nil
    ) -> GuestTransport {
        GuestTransport(
            url: url,
            roomID: roomID,
            origin: origin,
            additionalHeaders: additionalHeaders,
            mockConnectForTesting: onConnect,
            mockSendForTesting: { transport, frame in
                let event = frame["event"] as? String ?? ""
                let reqID = frame["requestId"] as? String ?? ""
                let payload = frame["payload"] as? [String: Any] ?? [:]
                if event == "join" {
                    await MainActor.run { onJoinPayload?(payload) }
                    await transport.injectIncomingEventForTesting([
                        "event": "join-response",
                        "requestId": reqID,
                        "payload": [:]
                    ])
                    await transport.injectIncomingEventForTesting([
                        "event": "joined",
                        "payload": [
                            "roomId": roomID,
                            "participant": [
                                "participantId": "local-1",
                                "sessionId": sessionID,
                                "name": "Tester",
                                "role": "PARTICIPANT",
                                "permissions": [
                                    "canShareMicrophone": true,
                                    "canShareCamera": true,
                                    "canViewParticipants": true,
                                    "canViewChat": true
                                ]
                            ],
                            "participantGroup": [
                                "groupId": groupID,
                                "name": "Room",
                                "participants": []
                            ]
                        ]
                    ])
                    await transport.injectIncomingEventForTesting([
                        "event": "media-out",
                        "roomId": roomID,
                        "groupId": groupID,
                        "payload": [
                            "method": "rtc:config",
                            "configuration": ["iceServers": []]
                        ]
                    ])
                    await transport.injectIncomingEventForTesting([
                        "event": "media-out",
                        "roomId": roomID,
                        "groupId": groupID,
                        "payload": [
                            "method": "rtc:join",
                            "join": [
                                "pingInterval": 30,
                                "pingTimeout": 60,
                                "participant": [
                                    "sid": "PA_local",
                                    "identity": "local-rtc",
                                    "version": 1,
                                    "tracks": []
                                ],
                                "otherParticipants": otherParticipants
                            ]
                        ]
                    ])
                    await transport.injectIncomingEventForTesting([
                        "event": "media-out",
                        "roomId": roomID,
                        "groupId": groupID,
                        "payload": [
                            "method": "rtc:offer",
                            "description": ["type": "offer", "sdp": offerSDP]
                        ]
                    ])
                } else if event == "media-in" {
                    let method = payload["method"] as? String ?? ""
                    if let onMediaIn {
                        try await onMediaIn(transport, method, payload)
                    }
                    if method == "rtc:track:add", let req = payload["addTrackRequest"] as? [String: Any],
                       let cid = req["cid"] as? String, let type = req["type"] as? String {
                        let sid = type == "AUDIO" ? "TR_audio_\(cid.prefix(6))" : "TR_video_\(cid.prefix(6))"
                        await transport.injectIncomingEventForTesting([
                            "event": "media-out",
                            "roomId": roomID,
                            "groupId": groupID,
                            "payload": [
                                "method": "rtc:track:published",
                                "trackPublishedResponse": [
                                    "cid": cid,
                                    "track": ["sid": sid, "type": type, "muted": true]
                                ]
                            ]
                        ])
                    } else if method == "rtc:offer", let desc = payload["description"] as? [String: Any],
                              let sdp = desc["sdp"] as? String {
                        let answerSDP = try await self.makeAnswerSDP(forOffer: sdp)
                        await transport.injectIncomingEventForTesting([
                            "event": "media-out",
                            "roomId": roomID,
                            "groupId": groupID,
                            "payload": [
                                "method": "rtc:answer",
                                "description": ["type": "answer", "sdp": answerSDP]
                            ]
                        ])
                    }
                } else if event == "leave" {
                    await transport.injectIncomingEventForTesting([
                        "event": "leave-response",
                        "requestId": reqID,
                        "payload": [:]
                    ])
                }
            }
        )
    }

    func testSoftRecoveryPreservesSessionAndMediaAcrossSocketDrop() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP()
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-soft")
        let engine = NativeGuestEngine(label: "SoftRecoveryHappy", verifyReceivedPixels: false)
        var failures: [Error] = []
        engine.onFailure = { failures.append($0) }

        var prepareCount = 0
        let cachedConnector = URL(string: "wss://connector1.example.test/ws")!
        engine.prepareRoomForTesting = { inv, _, _ in
            prepareCount += 1
            return GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: cachedConnector,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryHappy", "isSilent": false],
                roomTitle: "Soft Room",
                roomType: "MEETING"
            )
        }

        var createdTransports: [GuestTransport] = []
        var joinedPayloads: [[String: Any]] = []
        engine.makeTransportForTesting = { url, roomID, origin, headers in
            let transport = self.makeMockTransport(
                url: url,
                roomID: roomID,
                origin: origin,
                additionalHeaders: headers,
                offerSDP: offerSDP,
                onJoinPayload: { joinedPayloads.append($0) }
            )
            createdTransports.append(transport)
            return transport
        }

        try await engine.join(invitation, sessionID: nil)
        XCTAssertEqual(prepareCount, 1)
        XCTAssertEqual(engine.sessionID, "sess-1")
        let initialSubscriber = try XCTUnwrap(engine.subscriber)
        initialSubscriber.setTransportConnectedForTesting(true)
        try await engine.publishPattern(codec: "h264", camera: false, audioMuted: true, videoMuted: true)

        // Wait for offer to complete on initial subscriber
        let offerDeadline = ProcessInfo.processInfo.systemUptime + 3
        while !initialSubscriber.hasNegotiatedRemoteOffer && ProcessInfo.processInfo.systemUptime < offerDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(initialSubscriber.hasNegotiatedRemoteOffer)

        // Drop the WebSocket mid-call
        await createdTransports[0].failForTesting(.networkFailure, source: "test-drop")

        let recoveryDeadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < recoveryDeadline {
            let completed = probeBox.events.contains {
                $0["event"] as? String == "guest-soft-recovery" && $0["stage"] as? String == "complete"
            }
            if completed { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertTrue(failures.isEmpty, "Soft recovery must not trigger onFailure")
        XCTAssertNil(engine.failure)
        XCTAssertEqual(prepareCount, 1, "Fast path must reuse cached connectorURL without re-running HTTP preconnect")
        XCTAssertEqual(createdTransports.count, 2)
        XCTAssertEqual(joinedPayloads.count, 2)
        XCTAssertEqual(joinedPayloads[1]["sessionId"] as? String, "sess-1")
        XCTAssertTrue(engine.subscriber !== initialSubscriber)
        XCTAssertEqual(engine.subscriber?.hasNegotiatedRemoteOffer, true)

        let softEvents = probeBox.events.filter { $0["event"] as? String == "guest-soft-recovery" }.compactMap { $0["stage"] as? String }
        XCTAssertEqual(softEvents, ["start", "complete"])

        let left = await engine.leave(sendLeave: true)
        XCTAssertTrue(left)
    }

    func testSoftRecoveryFallsBackToPreconnectWhenCachedConnectorFails() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP()
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-fallback")
        let engine = NativeGuestEngine(label: "SoftRecoveryFallback", verifyReceivedPixels: false)
        var failures: [Error] = []
        engine.onFailure = { failures.append($0) }

        var prepareCount = 0
        engine.prepareRoomForTesting = { inv, _, _ in
            prepareCount += 1
            let connector = prepareCount == 1
                ? URL(string: "wss://stale-pod.example.test/ws")!
                : URL(string: "wss://fresh-pod.example.test/ws")!
            return GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: connector,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryFallback", "isSilent": false],
                roomTitle: "Fallback Room",
                roomType: "MEETING"
            )
        }

        var transportIndex = 0
        var firstTransport: GuestTransport?
        engine.makeTransportForTesting = { url, roomID, origin, headers in
            transportIndex += 1
            let idx = transportIndex
            let transport: GuestTransport
            if idx == 2 {
                transport = GuestTransport(
                    url: url,
                    roomID: roomID,
                    origin: origin,
                    additionalHeaders: headers,
                    mockConnectForTesting: { throw GuestTransportError.networkFailure },
                    mockSendForTesting: { _, _ in }
                )
            } else {
                transport = self.makeMockTransport(
                    url: url,
                    roomID: roomID,
                    origin: origin,
                    additionalHeaders: headers,
                    offerSDP: offerSDP
                )
            }
            if idx == 1 { firstTransport = transport }
            return transport
        }

        try await engine.join(invitation, sessionID: nil)
        engine.subscriber?.setTransportConnectedForTesting(true)
        await firstTransport?.failForTesting(.networkFailure, source: "test-drop")

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if probeBox.events.contains(where: { $0["event"] as? String == "guest-soft-recovery" && $0["stage"] as? String == "complete" }) {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(prepareCount, 2, "Failed fast-path connector must fall back to fresh HTTP preconnect")
        XCTAssertEqual(transportIndex, 3)
        _ = await engine.leave(sendLeave: false)
    }

    func testEvictedAndMuteAndLeaveBehaviorDuringSoftRecovery() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP()
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-ctrl")

        // 1. Evicted event bypasses soft recovery and triggers onFailure immediately.
        let evictedEngine = NativeGuestEngine(label: "SoftRecoveryEvicted", verifyReceivedPixels: false)
        var evictedFailure: Error?
        evictedEngine.onFailure = { evictedFailure = $0 }
        evictedEngine.prepareRoomForTesting = { inv, _, _ in
            GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: URL(string: "wss://c1.example.test/ws")!,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryEvicted", "isSilent": false],
                roomTitle: "Evicted Room",
                roomType: "MEETING"
            )
        }
        var t1: GuestTransport?
        evictedEngine.makeTransportForTesting = { url, roomID, origin, headers in
            let transport = self.makeMockTransport(
                url: url,
                roomID: roomID,
                origin: origin,
                additionalHeaders: headers,
                offerSDP: offerSDP
            )
            t1 = transport
            return transport
        }
        try await evictedEngine.join(invitation, sessionID: nil)
        evictedEngine.subscriber?.setTransportConnectedForTesting(true)
        await t1?.injectIncomingEventForTesting(["event": "evicted", "roomId": "room-ctrl", "groupId": "group-1"])
        let evDeadline = ProcessInfo.processInfo.systemUptime + 2
        while evictedFailure == nil && ProcessInfo.processInfo.systemUptime < evDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(evictedFailure as? GuestEngineError, .evicted)
        XCTAssertTrue(probeBox.events.filter { $0["event"] as? String == "guest-soft-recovery" }.isEmpty)
        _ = await evictedEngine.leave(sendLeave: false)

        // 2. mute(true) succeeds locally while soft recovery is blocked in connect, and leave() cancels cleanly.
        let blockedEngine = NativeGuestEngine(label: "SoftRecoveryBlocked", verifyReceivedPixels: false)
        blockedEngine.prepareRoomForTesting = evictedEngine.prepareRoomForTesting
        var count = 0
        var firstBlockedTransport: GuestTransport?
        var releaseConnect: CheckedContinuation<Void, Error>?
        blockedEngine.makeTransportForTesting = { url, roomID, origin, headers in
            count += 1
            let idx = count
            let transport: GuestTransport
            if idx == 1 {
                transport = self.makeMockTransport(
                    url: url,
                    roomID: roomID,
                    origin: origin,
                    additionalHeaders: headers,
                    offerSDP: offerSDP
                )
                firstBlockedTransport = transport
            } else {
                transport = GuestTransport(
                    url: url,
                    roomID: roomID,
                    origin: origin,
                    additionalHeaders: headers,
                    mockConnectForTesting: {
                        try await withCheckedThrowingContinuation { cont in
                            Task { @MainActor in releaseConnect = cont }
                        }
                    },
                    mockSendForTesting: { _, _ in }
                )
            }
            return transport
        }
        try await blockedEngine.join(invitation, sessionID: nil)
        blockedEngine.subscriber?.setTransportConnectedForTesting(true)
        await firstBlockedTransport?.failForTesting(.networkFailure, source: "test-drop")
        let startDeadline = ProcessInfo.processInfo.systemUptime + 2
        while releaseConnect == nil && ProcessInfo.processInfo.systemUptime < startDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(releaseConnect)
        blockedEngine.setLocalMuteIntent(true, video: false)
        try await blockedEngine.mute(true, video: false)
        releaseConnect?.resume(throwing: CancellationError())
        let cleanLeave = await blockedEngine.leave(sendLeave: true)
        XCTAssertTrue(cleanLeave)
    }

    func testSoftRecoveryReconcilesVideoDemandChangedDuringRecovery() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP()
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-demand")
        let engine = NativeGuestEngine(label: "SoftRecoveryDemand", verifyReceivedPixels: false)
        engine.prepareRoomForTesting = { inv, _, _ in
            GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: URL(string: "wss://c1.example.test/ws")!,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryDemand", "isSilent": false],
                roomTitle: "Demand Room",
                roomType: "MEETING"
            )
        }
        let remotePresenter: [[String: Any]] = [[
            "sid": "PA_remote",
            "identity": "remote-1",
            "name": "Presenter",
            "version": 1,
            "tracks": [[
                "sid": "TR_screen_1",
                "type": "VIDEO",
                "source": "SCREEN_SHARE",
                "muted": false
            ]]
        ]]

        var createdTransports: [GuestTransport] = []
        var pausedTrackAdd = false
        var releaseTrackAdd: CheckedContinuation<Void, Never>?
        var subscribedIDs: [String] = []
        engine.makeTransportForTesting = { url, roomID, origin, headers in
            let idx = createdTransports.count
            let transport = self.makeMockTransport(
                url: url,
                roomID: roomID,
                origin: origin,
                additionalHeaders: headers,
                offerSDP: offerSDP,
                otherParticipants: remotePresenter,
                onMediaIn: { _, method, payload in
                    if idx == 1 && method == "rtc:track:add" {
                        let shouldPause = await MainActor.run { !pausedTrackAdd }
                        if shouldPause {
                            await MainActor.run { pausedTrackAdd = true }
                            await withCheckedContinuation { cont in
                                Task { @MainActor in releaseTrackAdd = cont }
                            }
                        }
                    } else if idx == 1 && method == "rtc:track:subscription:change",
                              let sub = payload["subscription"] as? [String: Any],
                              sub["subscribe"] as? Bool == true,
                              let trackSids = sub["trackSids"] as? [String] {
                        await MainActor.run { subscribedIDs.append(contentsOf: trackSids) }
                    }
                }
            )
            createdTransports.append(transport)
            return transport
        }

        // Start with empty viewport so TR_screen_1 is NOT subscribed on initial join or rtc:join.
        try await engine.setVisibleParticipantIDs([], preferredScreenParticipantID: nil, cameras: false)
        try await engine.join(invitation, sessionID: nil)
        try await engine.publishPattern(codec: "h264", camera: false, audioMuted: true, videoMuted: true)
        engine.subscriber?.setTransportConnectedForTesting(true)

        await createdTransports[0].failForTesting(.networkFailure, source: "test-drop")
        let pauseDeadline = ProcessInfo.processInfo.systemUptime + 3
        while releaseTrackAdd == nil && ProcessInfo.processInfo.systemUptime < pauseDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(releaseTrackAdd)

        // While soft recovery is mid-publishTracks, user brings video demand back to foreground.
        try await engine.setVisibleParticipantIDs(["remote-1"], preferredScreenParticipantID: "remote-1", cameras: false)
        XCTAssertFalse(subscribedIDs.contains("TR_screen_1"))

        releaseTrackAdd?.resume()
        let doneDeadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < doneDeadline {
            if probeBox.events.contains(where: { $0["event"] as? String == "guest-soft-recovery" && $0["stage"] as? String == "complete" }) {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(subscribedIDs.contains("TR_screen_1"), "Soft recovery must reconcile video demand updated mid-recovery")
        _ = await engine.leave(sendLeave: false)
    }

    func testSoftRecoveryHandlesReplacementTransportFailureDuringRecovery() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP()
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-midfail")
        let engine = NativeGuestEngine(label: "SoftRecoveryMidFail", verifyReceivedPixels: false)
        var failures: [Error] = []
        engine.onFailure = { failures.append($0) }
        engine.prepareRoomForTesting = { inv, _, _ in
            GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: URL(string: "wss://c1.example.test/ws")!,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryMidFail", "isSilent": false],
                roomTitle: "MidFail Room",
                roomType: "MEETING"
            )
        }

        var createdTransports: [GuestTransport] = []
        var pausedAtTrackAdd = false
        var releaseTrackAdd: CheckedContinuation<Void, Never>?
        var shouldFailReplacementAtTrackAdd: Set<Int> = [1]
        var midDropRelease: CheckedContinuation<Void, Never>?
        engine.makeTransportForTesting = { url, roomID, origin, headers in
            let idx = createdTransports.count
            let transport = self.makeMockTransport(
                url: url,
                roomID: roomID,
                origin: origin,
                additionalHeaders: headers,
                offerSDP: offerSDP,
                onMediaIn: { _, method, _ in
                    if method == "rtc:track:add" {
                        let pauseForIdx = await MainActor.run { () -> Bool in
                            guard shouldFailReplacementAtTrackAdd.contains(idx) else { return false }
                            if idx == 1 {
                                guard !pausedAtTrackAdd else { return false }
                                pausedAtTrackAdd = true
                                return true
                            }
                            return false
                        }
                        if pauseForIdx {
                            await withCheckedContinuation { cont in
                                Task { @MainActor in releaseTrackAdd = cont }
                            }
                        } else if await MainActor.run(body: { shouldFailReplacementAtTrackAdd.contains(idx) && idx >= 3 }) {
                            await withCheckedContinuation { cont in
                                Task { @MainActor in midDropRelease = cont }
                            }
                        }
                    }
                }
            )
            createdTransports.append(transport)
            return transport
        }

        try await engine.join(invitation, sessionID: nil)
        try await engine.publishPattern(codec: "h264", camera: false, audioMuted: true, videoMuted: true)
        engine.subscriber?.setTransportConnectedForTesting(true)

        await createdTransports[0].failForTesting(.networkFailure, source: "initial-drop")
        let pauseDeadline = ProcessInfo.processInfo.systemUptime + 3
        while releaseTrackAdd == nil && ProcessInfo.processInfo.systemUptime < pauseDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(releaseTrackAdd)

        // Replacement socket drops during soft recovery -> must retry cleanly, never finish with dead reader.
        await createdTransports[1].failForTesting(.networkFailure, source: "replacement-drop")
        releaseTrackAdd?.resume()

        let retryDeadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < retryDeadline {
            if probeBox.events.contains(where: { $0["event"] as? String == "guest-soft-recovery" && $0["stage"] as? String == "complete" }) {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(failures.isEmpty)
        let stages = probeBox.events
            .filter { $0["event"] as? String == "guest-soft-recovery" }
            .compactMap { $0["stage"] as? String }
        XCTAssertEqual(stages, ["start", "retry", "start", "complete"])
        XCTAssertGreaterThanOrEqual(createdTransports.count, 3)

        // Within 15s (consecutiveSoftRecoveries == 2 already), a 3rd recovery that also loses its replacement
        // socket must exhaust the budget and escalate to onFailure rather than hanging.
        engine.subscriber?.setTransportConnectedForTesting(true)
        shouldFailReplacementAtTrackAdd.insert(3)
        let baselineFailures = failures.count
        await createdTransports[2].failForTesting(.networkFailure, source: "third-drop")
        let midDeadline = ProcessInfo.processInfo.systemUptime + 3
        while midDropRelease == nil && ProcessInfo.processInfo.systemUptime < midDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(midDropRelease)
        await createdTransports[3].failForTesting(.networkFailure, source: "budget-exhausted-drop")
        midDropRelease?.resume()

        let failDeadline = ProcessInfo.processInfo.systemUptime + 5
        while failures.count == baselineFailures && ProcessInfo.processInfo.systemUptime < failDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(failures.count, baselineFailures + 1, "Exhausting soft recovery budget mid-recovery must escalate to onFailure")
        _ = await engine.leave(sendLeave: false)
    }

    func testSoftRecoveryBridgesRetiringVideoUntilReplacementHasFirstFrame() async throws {
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let offerSDP = try await makeOfferSDP(videoStreamID: "PA_remote|TR_screen_1")
        let invitation = try GuestInvitation.parse("https://guest.example.test/calls/room-bridge")
        let engine = NativeGuestEngine(label: "SoftRecoveryBridge", verifyReceivedPixels: false)
        var latestVideos: [GuestRemoteVideo] = []
        engine.onIncomingVideoChange = { latestVideos = $0 }
        engine.prepareRoomForTesting = { inv, _, _ in
            GuestPreparedRoom(
                invitation: inv,
                serverURL: URL(string: "https://api.example.test")!,
                connectorURL: URL(string: "wss://c1.example.test/ws")!,
                roomID: inv.roomID,
                password: inv.password,
                joinPayload: ["password": inv.password, "participantName": "SoftRecoveryBridge", "isSilent": false],
                roomTitle: "Bridge Room",
                roomType: "MEETING"
            )
        }
        let remotePresenter: [[String: Any]] = [[
            "sid": "PA_remote",
            "identity": "remote-1",
            "name": "Presenter",
            "version": 1,
            "tracks": [[
                "sid": "TR_screen_1",
                "type": "VIDEO",
                "source": "SCREEN_SHARE",
                "muted": false
            ]]
        ]]

        var createdTransports: [GuestTransport] = []
        engine.makeTransportForTesting = { url, roomID, origin, headers in
            let transport = self.makeMockTransport(
                url: url,
                roomID: roomID,
                origin: origin,
                additionalHeaders: headers,
                offerSDP: offerSDP,
                otherParticipants: remotePresenter
            )
            createdTransports.append(transport)
            return transport
        }

        try await engine.join(invitation, sessionID: nil)
        let initialSubscriber = try XCTUnwrap(engine.subscriber)
        initialSubscriber.setTransportConnectedForTesting(true)

        let bindDeadline = ProcessInfo.processInfo.systemUptime + 3
        while latestVideos.isEmpty && ProcessInfo.processInfo.systemUptime < bindDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let oldVideo = try XCTUnwrap(latestVideos.first)

        // Pause soft recovery after join/offer by holding retiringDrainTask: keep replacement transport unconnected briefly,
        // or inspect bridged track right as soft recovery runs and switches over when first frame arrives.
        await createdTransports[0].failForTesting(.networkFailure, source: "bridge-drop")

        let replacementTrackDeadline = ProcessInfo.processInfo.systemUptime + 5
        while (engine.subscriber === initialSubscriber || (engine.subscriber?.receivedVideo.isEmpty ?? true)) &&
                ProcessInfo.processInfo.systemUptime < replacementTrackDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let nextSubscriber = try XCTUnwrap(engine.subscriber)
        XCTAssertTrue(nextSubscriber !== initialSubscriber)
        let newVideo = try XCTUnwrap(nextSubscriber.receivedVideo.first)
        XCTAssertFalse(oldVideo.track.isEqual(newVideo.track))

        // While replacement track has 0 frames, incomingVideo must continue surfacing oldVideo.track.
        XCTAssertEqual(latestVideos.first?.track.trackId, oldVideo.track.trackId)
        XCTAssertTrue(latestVideos.first?.track.isEqual(oldVideo.track) == true)

        // Simulate first decoded frame arriving on replacement track -> incomingVideo cuts over immediately.
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: try XCTUnwrap(pixelBuffer))
        let frame = LKRTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: 123_456)
        NativeVideoTrackSinkQueue.cacheLatestFrame(frame, for: newVideo.track)
        nextSubscriber.onFirstVideoFrame?()

        XCTAssertTrue(engine.incomingVideo.first?.track.isEqual(newVideo.track) == true)
        XCTAssertTrue(latestVideos.first?.track.isEqual(newVideo.track) == true)

        NativeVideoTrackSinkQueue.clearLatestFrame(for: newVideo.track)
        _ = await engine.leave(sendLeave: false)
    }

    func testLiveSaluteJazzSoftSignalingRecovery() async throws {
        guard let rawURL = ProcessInfo.processInfo.environment["RNR_LIVE_SALUTEJAZZ_URL"], !rawURL.isEmpty else {
            throw XCTSkip("Set RNR_LIVE_SALUTEJAZZ_URL to run live SaluteJazz soft recovery verification")
        }
        let invitation = try GuestInvitation.parse(rawURL)
        let probeBox = ProbeEventBox()
        setProbeLogSink { probeBox.append(line: $0) }
        defer { setProbeLogSink(nil) }

        let systemAudio = try await GuestSystemAudio.create(
            microphoneEnabled: false,
            playoutEnabled: true,
            concurrent: true,
            manualRendering: false,
            keepOutputAvailableWithInput: true
        )
        do {
            let engine = NativeGuestEngine(
                label: "LiveSoftRecovery",
                systemAudio: systemAudio,
                icePolicy: .automatic,
                verifyReceivedPixels: false
            )
            var failures: [Error] = []
            engine.onFailure = { failures.append($0) }

            try await engine.join(invitation, sessionID: nil)
            try await engine.publishPattern(codec: "h264", camera: false, audioMuted: true, videoMuted: true)
            try await engine.setPlayoutEnabled(true)

            let connectDeadline = ProcessInfo.processInfo.systemUptime + 15
            while ProcessInfo.processInfo.systemUptime < connectDeadline {
                if engine.subscriber?.transportConnected == true, engine.sessionID != nil { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(engine.subscriber?.transportConnected, true, "Subscriber ICE must connect before interrupting signaling")
            let initialSessionID = try XCTUnwrap(engine.sessionID)
            let initialSubscriber = try XCTUnwrap(engine.subscriber)
            let releasedBefore = systemAudio.snapshot["enginesReleased"] as? Int ?? 0

            let baselineEventCount = probeBox.events.count
            await engine.interruptTransportForTesting()

            let recoveryDeadline = ProcessInfo.processInfo.systemUptime + 15
            while ProcessInfo.processInfo.systemUptime < recoveryDeadline {
                let recent = probeBox.events.dropFirst(baselineEventCount)
                let softDone = recent.contains {
                    $0["event"] as? String == "guest-soft-recovery" && $0["stage"] as? String == "complete"
                }
                if softDone && engine.subscriber?.transportConnected == true { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }

            let allEvents = probeBox.events
            let recent = Array(allEvents.dropFirst(baselineEventCount))
            let softStages = recent.filter { $0["event"] as? String == "guest-soft-recovery" }.compactMap { $0["stage"] as? String }
            let releasedDuringRecovery = recent.filter {
                $0["event"] as? String == "audio-engine-lifecycle" && $0["kind"] as? String == "engine-released"
            }
            let releasedAfter = systemAudio.snapshot["enginesReleased"] as? Int ?? 0

            XCTAssertTrue(failures.isEmpty, "Live soft recovery must not emit onFailure: \(failures)")
            XCTAssertNil(engine.failure)
            XCTAssertEqual(softStages, ["start", "complete"])
            XCTAssertEqual(engine.sessionID, initialSessionID)
            XCTAssertTrue(engine.subscriber !== initialSubscriber)
            XCTAssertEqual(engine.subscriber?.transportConnected, true)
            XCTAssertTrue(releasedDuringRecovery.isEmpty, "Soft recovery must not release AVAudioEngine")
            XCTAssertEqual(releasedAfter, releasedBefore, "AVAudioEngine enginesReleased must remain unchanged across soft recovery")

            let left = await engine.leave(sendLeave: true)
            XCTAssertTrue(left)
            let hasLeaveAck = probeBox.events.contains { $0["event"] as? String == "leave-ack" }
            XCTAssertTrue(hasLeaveAck)
        } catch {
            _ = await systemAudio.shutdown()
            throw error
        }
        let stopped = await systemAudio.shutdown()
        XCTAssertTrue(stopped)
    }
}
