import Foundation
import XCTest
@testable import ConferenceCore

final class JitsiTargetTests: XCTestCase {
    func testParsesRootAndSubpathJitsiInvitationsAndParams() throws {
        let speechpro = try JitsiTarget.parse("https://jitsi.speechpro.com/DK5")
        XCTAssertEqual(speechpro.originURL.absoluteString, "https://jitsi.speechpro.com")
        XCTAssertEqual(speechpro.basePath, "")
        XCTAssertEqual(speechpro.roomID, "DK5")
        XCTAssertEqual(speechpro.mucRoomName, "dk5")
        XCTAssertEqual(speechpro.configBaseURL.absoluteString, "https://jitsi.speechpro.com")
        XCTAssertEqual(
            speechpro.configCandidateURLs.map(\.absoluteString),
            ["https://jitsi.speechpro.com/config.js"]
        )

        let kachat = try JitsiTarget.parse("https://kachat.app/jitsi/test?jwt=tok.en.val&psw=roomsec#config.startWithAudioMuted=true")
        XCTAssertEqual(kachat.originURL.absoluteString, "https://kachat.app")
        XCTAssertEqual(kachat.basePath, "/jitsi")
        XCTAssertEqual(kachat.roomID, "test")
        XCTAssertEqual(kachat.mucRoomName, "test")
        XCTAssertEqual(kachat.jwt, "tok.en.val")
        XCTAssertEqual(kachat.invitationPassword, "roomsec")
        XCTAssertEqual(kachat.configBaseURL.absoluteString, "https://kachat.app/jitsi")
        XCTAssertEqual(
            kachat.configCandidateURLs.map(\.absoluteString),
            ["https://kachat.app/jitsi/config.js", "https://kachat.app/config.js"]
        )

        XCTAssertNil(MeetingEngineKind.jitsi.persistenceHint)
        for bad in ["http://jitsi.speechpro.com/DK5", "https://user:pass@jitsi.speechpro.com/DK5", "https://jitsi.speechpro.com/"] {
            XCTAssertThrowsError(try JitsiTarget.parse(bad))
        }
    }

    func testParsesSpeechproBoshConfigJSWithoutEvaluatingJS() throws {
        let sample = #"""
        /* eslint-disable */
        var subdir = '';
        var subdomain = '';
        if (subdir.startsWith('<!--')) { subdir = ''; }
        var config = {
            hosts: {
                domain: 'jitsi.speechpro.com',
                anonymousdomain: 'guest.jitsi.speechpro.com',
                muc: 'conference.' + subdomain + 'jitsi.speechpro.com',
            },
            bosh: 'https://jitsi.speechpro.com/' + subdir + 'http-bind',
            // websocket: 'wss://jitsi.speechpro.com/' + subdir + 'xmpp-websocket',
            p2p: {
                enabled: true,
                stunServers: [
                    { urls: 'stun:jitsi.speechpro.com:3478' },
                ],
            },
        };
        config.flags = config.flags || {};
        config.flags.sourceNameSignaling = true;
        """#
        let base = URL(string: "https://jitsi.speechpro.com")!
        let parsed = try XCTUnwrap(JitsiServerConfig.parse(configJS: Data(sample.utf8), baseURL: base))
        XCTAssertEqual(parsed.domain, "jitsi.speechpro.com")
        XCTAssertEqual(parsed.anonymousDomain, "guest.jitsi.speechpro.com")
        XCTAssertEqual(parsed.mucDomain, "conference.jitsi.speechpro.com")
        XCTAssertEqual(parsed.focusDomain, "focus.jitsi.speechpro.com")
        XCTAssertEqual(parsed.boshURL?.absoluteString, "https://jitsi.speechpro.com/http-bind")
        XCTAssertNil(parsed.websocketURL)
        XCTAssertEqual(parsed.stunServers, ["stun:jitsi.speechpro.com:3478"])
        XCTAssertTrue(parsed.sourceNameSignaling)
    }

    func testParsesSubpathWebsocketAndBoshConfigJS() throws {
        let sample = #"""
        var config = {
            hosts: {
                domain: 'meet.jitsi',
                muc: 'muc.meet.jitsi',
                focus: 'focus.meet.jitsi',
            },
            bosh: 'https://kachat.app/jitsi/http-bind',
            websocket: 'wss://kachat.app/jitsi/xmpp-websocket',
            bridgeChannel: {
                preferSctp: true
            }
        };
        """#
        let base = URL(string: "https://kachat.app/jitsi")!
        let parsed = try XCTUnwrap(JitsiServerConfig.parse(configJS: Data(sample.utf8), baseURL: base))
        XCTAssertEqual(parsed.domain, "meet.jitsi")
        XCTAssertEqual(parsed.mucDomain, "muc.meet.jitsi")
        XCTAssertEqual(parsed.focusDomain, "focus.meet.jitsi")
        XCTAssertEqual(parsed.boshURL?.absoluteString, "https://kachat.app/jitsi/http-bind")
        XCTAssertEqual(parsed.websocketURL?.absoluteString, "wss://kachat.app/jitsi/xmpp-websocket")
        XCTAssertTrue(parsed.preferSctp)

        let dockerGeneratedSample = #"""
        var config = {};
        config.hosts = {};
        config.hosts.domain = 'meet.jitsi';
        var subdir = '';
        var subdomain = '';
        config.hosts.muc = 'muc.' + subdomain + 'meet.jitsi';
        config.bosh = 'https://kachat.app/jitsi/' + subdir + 'http-bind';
        config.websocket = 'wss://kachat.app/jitsi/' + subdir + 'xmpp-websocket';
        config.bridgeChannel = { preferSctp: true };
        config.hosts.focus = 'focus.meet.jitsi';
        """#
        let parsedDocker = try XCTUnwrap(JitsiServerConfig.parse(configJS: Data(dockerGeneratedSample.utf8), baseURL: base))
        XCTAssertEqual(parsedDocker.domain, "meet.jitsi")
        XCTAssertEqual(parsedDocker.mucDomain, "muc.meet.jitsi")
        XCTAssertEqual(parsedDocker.focusDomain, "focus.meet.jitsi")
        XCTAssertEqual(parsedDocker.boshURL?.absoluteString, "https://kachat.app/jitsi/http-bind")
        XCTAssertEqual(parsedDocker.websocketURL?.absoluteString, "wss://kachat.app/jitsi/xmpp-websocket")
        XCTAssertTrue(parsedDocker.preferSctp)
    }

    func testDetectorVerifiesJitsiSubpathAndRootWithoutLeakingQueryParams() async throws {
        let subpathConfig = #"""
        var config = {
            hosts: { domain: 'meet.jitsi', muc: 'muc.meet.jitsi' },
            websocket: 'wss://jitsi.example.test/jitsi/xmpp-websocket',
            bosh: 'https://jitsi.example.test/jitsi/http-bind'
        };
        """#
        MeetingEngineDetectorTests.Fixture.reset { request in
            if request.url?.path == "/jitsi/config.js" {
                return .init(status: 200, mime: "application/javascript", body: Data(subpathConfig.utf8))
            }
            return .init(status: 404, mime: "application/json", body: Data())
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MeetingEngineDetectorTests.Fixture.self]
        let detector = MeetingEngineDetector(serviceName: "fixture", session: URLSession(configuration: cfg))

        let invitation = URL(string: "https://jitsi.example.test/jitsi/DK5?jwt=secret-jwt")!
        let detected = try await detector.detect(invitation)
        XCTAssertEqual(detected, .verified(.jitsi))
        XCTAssertFalse(MeetingEngineDetectorTests.Fixture.received.contains { $0.url?.query?.contains("secret-jwt") == true })

        // Non-Jitsi JS does not falsely detect Jitsi
        MeetingEngineDetectorTests.Fixture.reset { _ in
            .init(status: 200, mime: "application/javascript", body: Data("console.log('not jitsi');".utf8))
        }
        let nonJitsi = try await detector.detect(URL(string: "https://other.example.test/room1")!)
        XCTAssertEqual(nonJitsi, .unknown)
    }
}
