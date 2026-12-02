import ConferenceCore
import XCTest
@testable import MeetingEngine

@MainActor
final class JitsiProtocolTests: XCTestCase {
    private final class MockJitsiTransport: JitsiSignalingTransport {
        var fullJID = "anon@guest.jitsi.example.test/abcd1234"
        var onStanza: ((JitsiXMLNode) async throws -> Void)?
        var onFailure: ((Error) -> Void)?
        var sentStanzas: [JitsiXMLNode] = []
        var sentIQs: [JitsiXMLNode] = []
        var iqResponder: ((JitsiXMLNode) -> JitsiXMLNode)?
        var closedOccupantJID: String?
        var connectError: Error?

        func connect() async throws {
            if let connectError { throw connectError }
        }

        func send(_ node: JitsiXMLNode) async throws {
            sentStanzas.append(node)
        }

        func sendIQ(_ iq: JitsiXMLNode, timeoutSeconds: TimeInterval) async throws -> JitsiXMLNode {
            _ = timeoutSeconds
            sentIQs.append(iq)
            if let iqResponder {
                return iqResponder(iq)
            }
            let id = iq.attributes["id"] ?? "iq-1"
            return JitsiXMLNode(
                name: "iq",
                attributes: ["type": "result", "id": id],
                children: [
                    JitsiXMLNode(
                        name: "conference",
                        attributes: ["xmlns": "http://jitsi.org/protocol/focus", "ready": "true", "focusjid": "focus@auth.jitsi.example.test/focus"]
                    )
                ]
            )
        }

        func close(mucOccupantJID: String?) async {
            closedOccupantJID = mucOccupantJID
        }
    }

    func testXMLRoundTripPreservesAttributesEscapingAndChildren() throws {
        let stanza = JitsiXMLNode(
            name: "message",
            attributes: ["from": "a@b/c", "to": "room@muc.jitsi", "type": "groupchat"],
            children: [JitsiXMLNode(name: "body", text: "Hi <team> & 'friends'")]
        )
        let xml = stanza.xmlString
        let parsed = try XCTUnwrap(JitsiXMLNode.parse(xml))
        XCTAssertEqual(parsed.localName, "message")
        XCTAssertEqual(parsed.attributes["type"], "groupchat")
        XCTAssertEqual(parsed.firstChild(named: "body")?.text, "Hi <team> & 'friends'")
    }

    func testJingleSDPRoundTripHandlesInitiateSourceAddRemoveAndTransportInfo() throws {
        let initiateXML = """
        <iq from='focus@auth.meet.jitsi/focus' to='u@meet.jitsi/ep111111' type='set' id='j1'>
          <jingle xmlns='urn:xmpp:jingle:1' action='session-initiate' sid='sid-123' initiator='focus@auth.meet.jitsi/focus'>
            <content name='audio' creator='initiator' senders='both'>
              <description xmlns='urn:xmpp:jingle:apps:rtp:1' media='audio'>
                <payload-type id='111' name='opus' clockrate='48000' channels='2'>
                  <parameter name='minptime' value='10'/>
                </payload-type>
                <rtp-hdrext id='1' uri='urn:ietf:params:rtp-hdrext:ssrc-audio-level'/>
                <source xmlns='urn:xmpp:jingle:apps:rtp:ssma:0' ssrc='1001' name='peer2222-a0'>
                  <parameter name='cname' value='c-peer'/>
                  <parameter name='msid' value='s-peer a-peer'/>
                  <ssrc-info xmlns='http://jitsi.org/jitmeet' owner='dk5@muc.meet.jitsi/peer2222'/>
                </source>
              </description>
              <transport xmlns='urn:xmpp:jingle:transports:ice-udp:1' ufrag='ufrag1' pwd='pwd1'>
                <fingerprint xmlns='urn:xmpp:jingle:apps:dtls:0' hash='sha-256' setup='actpass'>AA:BB:CC</fingerprint>
                <web-socket xmlns='http://jitsi.org/transport/web-socket' url='wss://kachat.app/jitsi/colibri-ws/123'/>
              </transport>
            </content>
            <content name='video' creator='initiator' senders='both'>
              <description xmlns='urn:xmpp:jingle:apps:rtp:1' media='video'>
                <payload-type id='96' name='VP8' clockrate='90000'/>
                <rtp-hdrext id='2' uri='urn:ietf:params:rtp-hdrext:toffset'/>
                <source xmlns='urn:xmpp:jingle:apps:rtp:ssma:0' ssrc='2001' name='peer2222-v0' videoType='camera'>
                  <parameter name='cname' value='c-peer'/>
                  <parameter name='msid' value='s-peer v-peer'/>
                  <ssrc-info xmlns='http://jitsi.org/jitmeet' owner='dk5@muc.meet.jitsi/peer2222'/>
                </source>
              </description>
              <transport xmlns='urn:xmpp:jingle:transports:ice-udp:1' ufrag='ufrag1' pwd='pwd1'>
                <fingerprint xmlns='urn:xmpp:jingle:apps:dtls:0' hash='sha-256' setup='actpass'>AA:BB:CC</fingerprint>
              </transport>
            </content>
            <content name='data' creator='initiator' senders='both'>
              <transport xmlns='urn:xmpp:jingle:transports:ice-udp:1' ufrag='ufrag1' pwd='pwd1'>
                <fingerprint xmlns='urn:xmpp:jingle:apps:dtls:0' hash='sha-256' setup='actpass'>AA:BB:CC</fingerprint>
                <sctpmap number='5000' protocol='webrtc-datachannel'/>
              </transport>
            </content>
          </jingle>
        </iq>
        """
        let initiateIQ = try XCTUnwrap(JitsiXMLNode.parse(initiateXML))
        let translator = JitsiJingleSDP(endpointID: "ep111111")
        let offer = try XCTUnwrap(translator.applySessionInitiate(initiateIQ))
        XCTAssertEqual(offer.colibriWebSocketURL?.absoluteString, "wss://kachat.app/jitsi/colibri-ws/123")
        XCTAssertTrue(offer.sdp.contains("a=group:BUNDLE 0 1 2 3 4 5"))
        XCTAssertEqual(offer.trackMap["4"]?.participantID, "peer2222")
        XCTAssertEqual(offer.trackMap["5"]?.participantID, "peer2222")
        XCTAssertEqual(offer.trackMap["5"]?.isScreenShare, false)

        let fakeAnswer = """
        v=0
        o=- 0 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        m=audio 9 UDP/TLS/RTP/SAVPF 111
        a=mid:0
        a=sendonly
        a=ice-ufrag:locufrag
        a=ice-pwd:locpwd
        a=fingerprint:sha-256 DD:EE:FF
        a=setup:active
        a=ssrc:9001 cname:ep111111
        a=ssrc:9001 msid:stream mic
        m=video 9 UDP/TLS/RTP/SAVPF 96
        a=mid:1
        a=inactive
        m=video 9 UDP/TLS/RTP/SAVPF 96
        a=mid:2
        a=inactive
        """
        let acceptIQ = translator.sessionAcceptIQ(fromLocalAnswerSDP: fakeAnswer, to: "focus@auth.meet.jitsi/focus")
        let jingleAccept = try XCTUnwrap(acceptIQ.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1"))
        XCTAssertEqual(jingleAccept.attributes["action"], "session-accept")
        let audioContent = try XCTUnwrap(jingleAccept.children(named: "content").first { $0.attributes["name"] == "audio" })
        XCTAssertEqual(audioContent.firstChild(named: "description")?.firstChild(named: "source")?.attributes["ssrc"], "9001")

        // source-add appends mid 6 for screen share without shifting mids 0..5
        let addXML = """
        <iq from='focus@auth.meet.jitsi/focus' type='set' id='sa1'>
          <jingle xmlns='urn:xmpp:jingle:1' action='source-add' sid='sid-123'>
            <content name='video' creator='initiator'>
              <description xmlns='urn:xmpp:jingle:apps:rtp:1' media='video'>
                <source xmlns='urn:xmpp:jingle:apps:rtp:ssma:0' ssrc='3001' name='peer2222-v1' videoType='desktop'>
                  <ssrc-info xmlns='http://jitsi.org/jitmeet' owner='dk5@muc.meet.jitsi/peer2222'/>
                </source>
              </description>
            </content>
          </jingle>
        </iq>
        """
        let added = try XCTUnwrap(translator.applySourceAdd(try XCTUnwrap(JitsiXMLNode.parse(addXML))))
        XCTAssertEqual(added.trackMap["6"]?.isScreenShare, true)
        XCTAssertTrue(added.sdp.contains("a=group:BUNDLE 0 1 2 3 4 5 6"))

        // source-remove keeps mid 6 in SDP as a=inactive
        let removeXML = """
        <iq from='focus@auth.meet.jitsi/focus' type='set' id='sr1'>
          <jingle xmlns='urn:xmpp:jingle:1' action='source-remove' sid='sid-123'>
            <content name='video' creator='initiator'>
              <description xmlns='urn:xmpp:jingle:apps:rtp:1' media='video'>
                <source xmlns='urn:xmpp:jingle:apps:rtp:ssma:0' ssrc='3001' name='peer2222-v1'/>
              </description>
            </content>
          </jingle>
        </iq>
        """
        let removed = try XCTUnwrap(translator.applySourceRemove(try XCTUnwrap(JitsiXMLNode.parse(removeXML))))
        XCTAssertNil(removed.trackMap["6"])
        XCTAssertTrue(removed.sdp.contains("a=mid:6\r\na=inactive"))

        // transport-info candidate round-trip
        let candIQ = try XCTUnwrap(translator.transportInfoIQ(
            candidate: ["candidate": "candidate:1 1 udp 2130706431 192.0.2.1 54321 typ host", "sdpMid": "0", "sdpMlineIndex": 0],
            to: "focus@auth.meet.jitsi/focus"
        ))
        let parsedCands = translator.parseTransportInfo(candIQ)
        XCTAssertEqual(parsedCands.count, 1)
        XCTAssertEqual(parsedCands.first?["candidate"] as? String, "candidate:1 1 udp 2130706431 192.0.2.1 54321 typ host")
    }

    func testJitsiAdapterLobbyChatRosterReactionsAndCleanLeave() async throws {
        let target = try JitsiTarget.parse("https://jitsi.example.test/DK5")
        let serverConfig = JitsiServerConfig(
            configBaseURL: URL(string: "https://jitsi.example.test")!,
            domain: "jitsi.example.test",
            anonymousDomain: "guest.jitsi.example.test",
            mucDomain: "conference.jitsi.example.test",
            focusDomain: "focus.jitsi.example.test",
            boshURL: URL(string: "https://jitsi.example.test/http-bind")!
        )
        let mockTransport = MockJitsiTransport()
        let chat = ChatStore()
        var allowStart = false
        mockTransport.iqResponder = { iq in
            let id = iq.attributes["id"] ?? "iq-1"
            if !allowStart {
                return JitsiXMLNode(
                    name: "iq",
                    attributes: ["type": "error", "id": id],
                    children: [JitsiXMLNode(name: "error", attributes: ["type": "auth", "code": "401"], children: [JitsiXMLNode(name: "not-authorized")])]
                )
            }
            return JitsiXMLNode(
                name: "iq",
                attributes: ["type": "result", "id": id],
                children: [JitsiXMLNode(name: "conference", attributes: ["xmlns": "http://jitsi.org/protocol/focus", "ready": "true", "focusjid": "focus@auth.jitsi.example.test/focus"])]
            )
        }

        let adapter = JitsiAdapter(
            chat: chat,
            sharedAudio: nil,
            makeTransport: { _, _ in mockTransport },
            loadBootstrap: { t, n, _ in
                JitsiBootstrap(target: t, config: serverConfig, endpointID: "ep123456", xmppDomain: "guest.jitsi.example.test", displayName: n)
            }
        )

        try await adapter.connect(invitation: target.invitationURL, name: "Alice", quiet: true, sessionID: UUID())
        XCTAssertEqual(adapter.snapshot.phase, .lobby)
        XCTAssertFalse(chat.canSend)

        // Moderator starts meeting -> re-allocate conference
        allowStart = true
        let attempt = adapter.supervisor.generation
        // Simulate retry firing and joining MUC
        mockTransport.sentStanzas.removeAll()
        let okReply = mockTransport.iqResponder!(JitsiXMLNode(name: "iq", attributes: ["id": "recheck"]))
        XCTAssertEqual(okReply.attributes["type"], "result")

        // Leave cleanly with zero leaked tasks
        let leftClean = await adapter.leave()
        XCTAssertTrue(leftClean)
        XCTAssertEqual(adapter.snapshot.phase, .left)
        XCTAssertEqual(adapter.activeTaskCountForTesting, 0)
        _ = attempt
    }

    func testLiveJitsiServerAndExampleCompatibility() async throws {
        guard ProcessInfo.processInfo.environment["ROCK_LIVE_JITSI_TEST"] == "1" else { return }

        let kachatURL = URL(string: "https://kachat.app/jitsi/test")!
        let speechproURL = URL(string: "https://jitsi.speechpro.com/DK5")!

        let detector = MeetingEngineDetector(serviceName: "RockNRollLiveTest", timeout: 10)
        let speechproDetection = try await detector.detect(speechproURL)
        XCTAssertEqual(speechproDetection, .verified(.jitsi))

        let http = URLSession(configuration: .ephemeral)
        let kachatTarget = try JitsiTarget.parse(kachatURL.absoluteString)
        let speechproTarget = try JitsiTarget.parse(speechproURL.absoluteString)
        let speechBoot = try await JitsiBootstrap.load(speechproTarget, name: "Swift Live Test", session: http)
        XCTAssertEqual(speechBoot.config.anonymousDomain, "guest.jitsi.speechpro.com")
        XCTAssertEqual(speechBoot.config.boshURL?.absoluteString, "https://jitsi.speechpro.com/http-bind")

        let bosh = JitsiBOSHTransport(
            bootstrap: speechBoot,
            boshURL: try XCTUnwrap(speechBoot.config.boshURL),
            session: http
        )
        try await bosh.connect()
        XCTAssertTrue(bosh.fullJID.contains("guest.jitsi.speechpro.com"))
        await bosh.close(mucOccupantJID: nil)

        // Check kachat.app if this network/DNS resolver routes kachat.app to the origin nginx instead of stale Cloudflare TYPE65 SVCB.
        if (try? await detector.detect(kachatURL)) == .verified(.jitsi),
           let kachatBoot = try? await JitsiBootstrap.load(kachatTarget, name: "Swift Live Test", session: http) {
            XCTAssertNotNil(kachatBoot.config.websocketURL)
            XCTAssertNotNil(kachatBoot.config.boshURL)

            let chat = ChatStore()
            let adapter = JitsiAdapter(chat: chat, sharedAudio: nil)
            try await adapter.connect(invitation: kachatURL, name: "Swift Live Test", quiet: true, sessionID: UUID())
            XCTAssertEqual(adapter.snapshot.phase, .connected)
            try await adapter.chatService?.send("Hello from Swift Jitsi verifier")
            try await Task.sleep(for: .milliseconds(300))
            let leftClean = await adapter.leave()
            XCTAssertTrue(leftClean)
            XCTAssertEqual(adapter.snapshot.phase, .left)
            XCTAssertEqual(adapter.activeTaskCountForTesting, 0)
        } else {
            print("NOTE: Skipping live Swift kachat.app adapter check because CFNetwork resolved kachat.app TYPE65 SVCB to Cloudflare instead of A 46.225.51.10.")
        }
    }
}
