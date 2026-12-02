import Foundation

struct JitsiRemoteMediaTrack: Equatable, Sendable {
    enum MediaKind: String, Sendable { case audio, video }
    let mid: String
    let mediaKind: MediaKind
    let sourceName: String
    let participantID: String
    let isScreenShare: Bool
    let ssrcs: [String]
    let ssrcGroups: [(semantics: String, ssrcs: [String])]
    let cname: String
    let msid: String
    var active: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.mid == rhs.mid &&
        lhs.mediaKind == rhs.mediaKind &&
        lhs.sourceName == rhs.sourceName &&
        lhs.participantID == rhs.participantID &&
        lhs.isScreenShare == rhs.isScreenShare &&
        lhs.ssrcs == rhs.ssrcs &&
        lhs.cname == rhs.cname &&
        lhs.msid == rhs.msid &&
        lhs.active == rhs.active &&
        lhs.ssrcGroups.count == rhs.ssrcGroups.count &&
        zip(lhs.ssrcGroups, rhs.ssrcGroups).allSatisfy { $0.semantics == $1.semantics && $0.ssrcs == $1.ssrcs }
    }
}

struct JitsiLocalVideoSource: Equatable, Sendable {
    let sourceName: String
    let ssrcs: [String]
    let ssrcGroups: [(semantics: String, ssrcs: [String])]
    let cname: String
    let msid: String
    let videoType: String? // "camera" or "desktop"

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sourceName == rhs.sourceName &&
        lhs.ssrcs == rhs.ssrcs &&
        lhs.cname == rhs.cname &&
        lhs.msid == rhs.msid &&
        lhs.videoType == rhs.videoType &&
        lhs.ssrcGroups.count == rhs.ssrcGroups.count &&
        zip(lhs.ssrcGroups, rhs.ssrcGroups).allSatisfy { $0.semantics == $1.semantics && $0.ssrcs == $1.ssrcs }
    }
}

/// Translates Jicofo Jingle XML stanzas <-> WebRTC Unified Plan SDP.
/// Maintains stable m-line ordering so `source-add` appends m-lines and `source-remove`
/// marks removed m-lines `a=inactive` without shifting mids.
final class JitsiJingleSDP {
    struct PayloadType: Sendable {
        let id: String
        let name: String
        let clockrate: String
        let channels: String?
        let parameters: [(String, String)]
        let rtcpFeedbacks: [(String, String?)]
    }

    struct HeaderExtension: Sendable {
        let id: String
        let uri: String
    }

    struct MediaTemplate: Sendable {
        let contentName: String
        let media: String
        let payloadTypes: [PayloadType]
        let headerExtensions: [HeaderExtension]
    }

    struct ICEParams: Sendable {
        var ufrag: String
        var pwd: String
        var fingerprintHash: String
        var fingerprintValue: String
        var setup: String
    }

    struct RemoteOfferResult {
        let sdp: String
        let audioMid: String
        let cameraMid: String
        let shareMid: String
        let colibriWebSocketURL: URL?
        let remoteCandidates: [[String: Any]]
        let trackMap: [String: JitsiRemoteMediaTrack]
    }

    let endpointID: String
    private(set) var jingleSID = ""
    private(set) var initiator = ""
    private(set) var audioContentName = "audio"
    private(set) var videoContentName = "video"
    private(set) var dataContentName: String?

    let localAudioMid = "0"
    let localCameraMid = "1"
    let localShareMid = "2"
    private var dataMid: String?
    private var nextDynamicMid = 3

    private var audioTemplate: MediaTemplate?
    private var videoTemplate: MediaTemplate?
    private var sctpPort = "5000"
    private var iceParams = ICEParams(ufrag: "", pwd: "", fingerprintHash: "sha-256", fingerprintValue: "", setup: "actpass")

    private var remoteTracks: [JitsiRemoteMediaTrack] = []
    private var activeLocalAudioSource: JitsiLocalVideoSource?
    private var activeLocalCameraSource: JitsiLocalVideoSource?
    private var activeLocalShareSource: JitsiLocalVideoSource?

    init(endpointID: String) {
        self.endpointID = endpointID
    }

    func applySessionInitiate(_ iq: JitsiXMLNode) -> RemoteOfferResult? {
        guard let jingle = iq.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1"),
              let sid = jingle.attributes["sid"], !sid.isEmpty else {
            return nil
        }
        jingleSID = sid
        initiator = jingle.attributes["initiator"] ?? iq.attributes["from"] ?? ""

        remoteTracks = []
        dataContentName = nil
        dataMid = nil
        let hasDataContent = jingle.children(named: "content").contains { content in
            let cname = content.attributes["name"] ?? ""
            let desc = content.firstChild(named: "description")
            let media = desc?.attributes["media"] ?? cname
            return cname == "data" || media == "data" || desc?.xmlns == "urn:xmpp:jingle:apps:sctp:0"
                || content.firstChild(named: "transport")?.firstChild(named: "sctpmap") != nil
        }
        if hasDataContent {
            dataContentName = "data"
            dataMid = "3"
            nextDynamicMid = 4
        } else {
            nextDynamicMid = 3
        }

        var colibriWS: URL?
        var candidates: [[String: Any]] = []

        for content in jingle.children(named: "content") {
            let contentName = content.attributes["name"] ?? ""
            if let transport = content.firstChild(named: "transport", xmlns: "urn:xmpp:jingle:transports:ice-udp:1") {
                if let ufrag = transport.attributes["ufrag"], !ufrag.isEmpty {
                    iceParams.ufrag = ufrag
                }
                if let pwd = transport.attributes["pwd"], !pwd.isEmpty {
                    iceParams.pwd = pwd
                }
                if let fp = transport.firstChild(named: "fingerprint", xmlns: "urn:xmpp:jingle:apps:dtls:0") {
                    iceParams.fingerprintHash = fp.attributes["hash"] ?? "sha-256"
                    iceParams.fingerprintValue = fp.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    iceParams.setup = fp.attributes["setup"] ?? "actpass"
                }
                if let ws = transport.firstChild(named: "web-socket", xmlns: "http://jitsi.org/transport/web-socket"),
                   let raw = ws.attributes["url"], let url = URL(string: raw),
                   url.scheme?.lowercased() == "wss" {
                    colibriWS = url
                }
                if let sctpmap = transport.firstChild(named: "sctpmap") {
                    if let num = sctpmap.attributes["number"], !num.isEmpty { sctpPort = num }
                    dataContentName = contentName
                }
                for cand in transport.children(named: "candidate") {
                    if let line = candidateSDPLine(from: cand) {
                        candidates.append(["candidate": line, "sdpMlineIndex": 0, "sdpMid": localAudioMid])
                    }
                }
            }

            if let desc = content.firstChild(named: "description") {
                let media = desc.attributes["media"] ?? contentName
                if desc.xmlns == "urn:xmpp:jingle:apps:sctp:0" || media == "data" || contentName == "data" {
                    dataContentName = contentName
                    continue
                }
                let template = parseMediaTemplate(contentName: contentName, media: media, desc: desc)
                if media == "audio" {
                    audioContentName = contentName
                    audioTemplate = template
                    appendRemoteSources(from: desc, mediaKind: .audio)
                } else if media == "video" {
                    videoContentName = contentName
                    videoTemplate = template
                    appendRemoteSources(from: desc, mediaKind: .video)
                }
            } else if contentName == "data" {
                dataContentName = "data"
            }
        }

        guard audioTemplate != nil, videoTemplate != nil, !iceParams.ufrag.isEmpty, !iceParams.fingerprintValue.isEmpty else {
            return nil
        }

        return RemoteOfferResult(
            sdp: buildRemoteOfferSDP(),
            audioMid: localAudioMid,
            cameraMid: localCameraMid,
            shareMid: localShareMid,
            colibriWebSocketURL: colibriWS,
            remoteCandidates: candidates,
            trackMap: activeTrackMap()
        )
    }

    func applySourceAdd(_ iq: JitsiXMLNode) -> (sdp: String, trackMap: [String: JitsiRemoteMediaTrack])? {
        guard let jingle = iq.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1") else { return nil }
        var changed = false
        for content in jingle.children(named: "content") {
            let name = content.attributes["name"] ?? ""
            guard let desc = content.firstChild(named: "description") else { continue }
            let media = desc.attributes["media"] ?? name
            if media == "audio" || name == audioContentName {
                if appendRemoteSources(from: desc, mediaKind: .audio) { changed = true }
            } else if media == "video" || name == videoContentName {
                if appendRemoteSources(from: desc, mediaKind: .video) { changed = true }
            }
        }
        guard changed else { return nil }
        return (buildRemoteOfferSDP(), activeTrackMap())
    }

    func applySourceRemove(_ iq: JitsiXMLNode) -> (sdp: String, trackMap: [String: JitsiRemoteMediaTrack])? {
        guard let jingle = iq.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1") else { return nil }
        var removedSSRCs = Set<String>()
        var removedNames = Set<String>()
        for content in jingle.children(named: "content") {
            guard let desc = content.firstChild(named: "description") else { continue }
            for source in desc.children(named: "source") {
                if let ssrc = source.attributes["ssrc"], !ssrc.isEmpty { removedSSRCs.insert(ssrc) }
                if let name = source.attributes["name"], !name.isEmpty { removedNames.insert(name) }
            }
        }
        guard !removedSSRCs.isEmpty || !removedNames.isEmpty else { return nil }
        var changed = false
        for idx in remoteTracks.indices where remoteTracks[idx].active {
            let track = remoteTracks[idx]
            if removedNames.contains(track.sourceName) || track.ssrcs.contains(where: removedSSRCs.contains) {
                remoteTracks[idx].active = false
                changed = true
            }
        }
        guard changed else { return nil }
        return (buildRemoteOfferSDP(), activeTrackMap())
    }

    func buildSyntheticAnswer(forLocalOfferSDP localOffer: String) -> String {
        let lines = localOffer.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        var out: [String] = []
        var currentMedia = ""
        var currentMid = ""
        for raw in lines {
            let line = raw.trimmingCharacters(in: .newlines)
            if line.isEmpty { continue }
            if line.hasPrefix("m=") {
                currentMedia = line.dropFirst(2).split(separator: " ").first.map(String.init) ?? ""
                currentMid = ""
                out.append(line)
            } else if line.hasPrefix("a=mid:") {
                currentMid = String(line.dropFirst(6))
                out.append(line)
            } else if line.hasPrefix("a=setup:") {
                out.append("a=setup:active")
            } else if line == "a=sendonly" {
                out.append(currentMid == localAudioMid || currentMid == localCameraMid || currentMid == localShareMid ? "a=recvonly" : "a=inactive")
            } else if line == "a=recvonly" {
                out.append("a=sendonly")
            } else if line == "a=sendrecv" {
                out.append("a=sendrecv")
            } else if line.hasPrefix("a=ssrc:") || line.hasPrefix("a=ssrc-group:") || line.hasPrefix("a=msid:") {
                // Keep non-SSRC attributes clean in synthetic remote answer
                continue
            } else {
                _ = currentMedia
                out.append(line)
            }
        }
        return out.joined(separator: "\r\n") + "\r\n"
    }

    func sessionAcceptIQ(fromLocalAnswerSDP sdp: String, to: String) -> JitsiXMLNode {
        let parsed = parseLocalSDPMedia(sdp)
        activeLocalAudioSource = parsed.audioSource
        activeLocalCameraSource = parsed.cameraSource
        activeLocalShareSource = parsed.shareSource

        var bundleNames = [audioContentName, videoContentName]
        if let dataContentName { bundleNames.append(dataContentName) }

        var contents: [JitsiXMLNode] = []
        contents.append(makeAcceptContent(
            name: audioContentName,
            media: "audio",
            template: audioTemplate,
            sources: activeLocalAudioSource.map { [$0] } ?? [],
            ice: parsed.ice
        ))

        var videoSources: [JitsiLocalVideoSource] = []
        if let cam = activeLocalCameraSource { videoSources.append(cam) }
        if let share = activeLocalShareSource { videoSources.append(share) }
        contents.append(makeAcceptContent(
            name: videoContentName,
            media: "video",
            template: videoTemplate,
            sources: videoSources,
            ice: parsed.ice
        ))

        if let dataContentName {
            contents.append(JitsiXMLNode(
                name: "content",
                attributes: ["creator": "initiator", "name": dataContentName, "senders": "both"],
                children: [
                    makeTransportNode(ice: parsed.ice, includeSCTP: true)
                ]
            ))
        }

        let groupNode = JitsiXMLNode(
            name: "group",
            attributes: ["xmlns": "urn:xmpp:jingle:apps:grouping:0", "semantics": "BUNDLE"],
            children: bundleNames.map { JitsiXMLNode(name: "content", attributes: ["name": $0]) }
        )

        return JitsiXMLNode(
            name: "iq",
            attributes: ["to": to, "type": "set", "id": "jingle-accept-\(UUID().uuidString.prefix(8))"],
            children: [
                JitsiXMLNode(
                    name: "jingle",
                    attributes: [
                        "xmlns": "urn:xmpp:jingle:1",
                        "action": "session-accept",
                        "sid": jingleSID,
                        "responder": endpointID
                    ],
                    children: contents + [groupNode]
                )
            ]
        )
    }

    func diffLocalVideoSources(fromLocalSDP sdp: String, to: String) -> (addedIQ: JitsiXMLNode?, removedIQ: JitsiXMLNode?) {
        let parsed = parseLocalSDPMedia(sdp)
        let prevSources = [activeLocalCameraSource, activeLocalShareSource].compactMap { $0 }
        let nextSources = [parsed.cameraSource, parsed.shareSource].compactMap { $0 }
        activeLocalCameraSource = parsed.cameraSource
        activeLocalShareSource = parsed.shareSource

        let prevByName = Dictionary(uniqueKeysWithValues: prevSources.map { ($0.sourceName, $0) })
        let nextByName = Dictionary(uniqueKeysWithValues: nextSources.map { ($0.sourceName, $0) })

        let added = nextSources.filter { prevByName[$0.sourceName] != $0 }
        let removed = prevSources.filter { nextByName[$0.sourceName] != $0 }

        let addedIQ = added.isEmpty ? nil : makeSourceChangeIQ(action: "source-add", sources: added, to: to)
        let removedIQ = removed.isEmpty ? nil : makeSourceChangeIQ(action: "source-remove", sources: removed, to: to)
        return (addedIQ, removedIQ)
    }

    func transportInfoIQ(candidate: [String: Any], to: String) -> JitsiXMLNode? {
        guard !jingleSID.isEmpty,
              let candLine = candidate["candidate"] as? String,
              let candNode = parseSDPCandidateLine(candLine) else {
            return nil
        }
        let mid = candidate["sdpMid"] as? String ?? "0"
        let contentName: String
        if mid == localAudioMid { contentName = audioContentName }
        else if mid == dataMid { contentName = dataContentName ?? audioContentName }
        else { contentName = videoContentName }

        let transport = JitsiXMLNode(
            name: "transport",
            attributes: [
                "xmlns": "urn:xmpp:jingle:transports:ice-udp:1",
                "ufrag": iceParams.ufrag,
                "pwd": iceParams.pwd
            ],
            children: [candNode]
        )
        return JitsiXMLNode(
            name: "iq",
            attributes: ["to": to, "type": "set", "id": "jingle-ice-\(UUID().uuidString.prefix(8))"],
            children: [
                JitsiXMLNode(
                    name: "jingle",
                    attributes: ["xmlns": "urn:xmpp:jingle:1", "action": "transport-info", "sid": jingleSID],
                    children: [
                        JitsiXMLNode(name: "content", attributes: ["creator": "initiator", "name": contentName], children: [transport])
                    ]
                )
            ]
        )
    }

    func parseTransportInfo(_ iq: JitsiXMLNode) -> [[String: Any]] {
        guard let jingle = iq.firstChild(named: "jingle", xmlns: "urn:xmpp:jingle:1") else { return [] }
        var out: [[String: Any]] = []
        for content in jingle.children(named: "content") {
            let name = content.attributes["name"] ?? ""
            let mid = (name == audioContentName) ? localAudioMid : (name == dataContentName ? (dataMid ?? localAudioMid) : localCameraMid)
            let mlineIndex = Int(mid) ?? 0
            guard let transport = content.firstChild(named: "transport", xmlns: "urn:xmpp:jingle:transports:ice-udp:1") else { continue }
            for cand in transport.children(named: "candidate") {
                if let line = candidateSDPLine(from: cand) {
                    out.append(["candidate": line, "sdpMlineIndex": mlineIndex, "sdpMid": mid])
                }
            }
        }
        return out
    }

    var localCameraSourceName: String { "\(endpointID)-v0" }
    var localShareSourceName: String { "\(endpointID)-v1" }
    var localAudioSourceName: String { "\(endpointID)-a0" }

    // MARK: - Private SDP / Jingle Builders

    private func activeTrackMap() -> [String: JitsiRemoteMediaTrack] {
        var map: [String: JitsiRemoteMediaTrack] = [:]
        for track in remoteTracks where track.active {
            map[track.mid] = track
        }
        return map
    }

    private func parseMediaTemplate(contentName: String, media: String, desc: JitsiXMLNode) -> MediaTemplate {
        let payloadTypes = desc.children(named: "payload-type").compactMap { pt -> PayloadType? in
            guard let id = pt.attributes["id"], let name = pt.attributes["name"] else { return nil }
            let clockrate = pt.attributes["clockrate"] ?? (media == "audio" ? "48000" : "90000")
            let channels = pt.attributes["channels"]
            let params = pt.children(named: "parameter").compactMap { p -> (String, String)? in
                guard let k = p.attributes["name"], let v = p.attributes["value"] else { return nil }
                return (k, v)
            }
            let fbs = pt.children(named: "rtcp-fb").compactMap { fb -> (String, String?)? in
                guard let t = fb.attributes["type"] else { return nil }
                return (t, fb.attributes["subtype"])
            }
            return PayloadType(id: id, name: name, clockrate: clockrate, channels: channels, parameters: params, rtcpFeedbacks: fbs)
        }
        let exts = desc.children(named: "rtp-hdrext").compactMap { ext -> HeaderExtension? in
            guard let id = ext.attributes["id"], let uri = ext.attributes["uri"] else { return nil }
            return HeaderExtension(id: id, uri: uri)
        }
        return MediaTemplate(contentName: contentName, media: media, payloadTypes: payloadTypes, headerExtensions: exts)
    }

    @discardableResult
    private func appendRemoteSources(from desc: JitsiXMLNode, mediaKind: JitsiRemoteMediaTrack.MediaKind) -> Bool {
        let rawSources = desc.children(named: "source")
        guard !rawSources.isEmpty else { return false }

        let groups = desc.children(named: "ssrc-group").compactMap { g -> (String, [String])? in
            guard let sem = g.attributes["semantics"] else { return nil }
            let ssrcs = g.children(named: "source").compactMap { $0.attributes["ssrc"] }
            guard !ssrcs.isEmpty else { return nil }
            return (sem, ssrcs)
        }

        // Group SSRCs that belong to the same remote stream (via ssrc-group or source name or msid)
        var ssrcToGroupSSRCs: [String: [String]] = [:]
        for (_, groupList) in groups {
            for s in groupList {
                ssrcToGroupSSRCs[s, default: []].append(contentsOf: groupList)
            }
        }

        var consumedSSRCs = Set<String>()
        var addedAny = false

        for src in rawSources {
            guard let ssrc = src.attributes["ssrc"], !ssrc.isEmpty, !consumedSSRCs.contains(ssrc) else { continue }
            var cluster = [ssrc]
            if let linked = ssrcToGroupSSRCs[ssrc] {
                for other in linked where !cluster.contains(other) {
                    cluster.append(other)
                }
            }
            cluster.forEach { consumedSSRCs.insert($0) }

            let name = src.attributes["name"] ?? ""
            let videoType = src.attributes["videoType"]
            let params = src.children(named: "parameter").reduce(into: [String: String]()) { dict, p in
                if let k = p.attributes["name"], let v = p.attributes["value"] { dict[k] = v }
            }
            let ownerJID = src.firstChild(named: "ssrc-info")?.attributes["owner"] ?? ""
            let ownerResource = ownerJID.split(separator: "/").last.map(String.init) ?? ""
            let inferredParticipant = ownerResource.isEmpty
                ? (name.split(separator: "-").first.map(String.init) ?? ssrc)
                : ownerResource

            // Ignore our own echoed sources if Jicofo ever sends them back
            if inferredParticipant == endpointID { continue }

            let sourceName = name.isEmpty ? "\(inferredParticipant)-\(ssrc)" : name
            if remoteTracks.contains(where: { $0.active && ($0.sourceName == sourceName || $0.ssrcs.contains(ssrc)) }) {
                continue
            }

            let isScreen = videoType == "desktop" || sourceName.hasSuffix("-v1") || sourceName.contains("screen")
            let cname = params["cname"] ?? "jitsi-\(inferredParticipant)"
            let msid = params["msid"] ?? "remote-\(inferredParticipant) \(sourceName)"
            let relevantGroups = groups.filter { _, gSSRCs in gSSRCs.contains(where: cluster.contains) }

            let mid = String(nextDynamicMid)
            nextDynamicMid += 1
            remoteTracks.append(JitsiRemoteMediaTrack(
                mid: mid,
                mediaKind: mediaKind,
                sourceName: sourceName,
                participantID: inferredParticipant,
                isScreenShare: isScreen,
                ssrcs: cluster,
                ssrcGroups: relevantGroups,
                cname: cname,
                msid: msid,
                active: true
            ))
            addedAny = true
        }
        return addedAny
    }

    private func buildRemoteOfferSDP() -> String {
        var mids = [localAudioMid, localCameraMid, localShareMid]
        if let dataMid { mids.append(dataMid) }
        for r in remoteTracks { mids.append(r.mid) }

        var lines: [String] = [
            "v=0",
            "o=- 0 2 IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=group:BUNDLE " + mids.joined(separator: " "),
            "a=extmap-allow-mixed",
            "a=msid-semantic: WMS *"
        ]

        // Mid 0: Local Audio (recvonly in remote offer -> we answer sendonly)
        if let audioTemplate {
            lines.append(contentsOf: mediaSectionLines(mid: localAudioMid, template: audioTemplate, direction: "recvonly", remoteTrack: nil))
        }
        // Mid 1: Local Camera (recvonly in remote offer -> we answer sendonly/inactive)
        if let videoTemplate {
            lines.append(contentsOf: mediaSectionLines(mid: localCameraMid, template: videoTemplate, direction: "recvonly", remoteTrack: nil))
            // Mid 2: Local Screen Share (recvonly in remote offer -> we answer sendonly/inactive)
            lines.append(contentsOf: mediaSectionLines(mid: localShareMid, template: videoTemplate, direction: "recvonly", remoteTrack: nil))
        }
        // Optional DataChannel mid
        if let dataMid {
            lines.append(contentsOf: [
                "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
                "c=IN IP4 0.0.0.0",
                "a=ice-ufrag:\(iceParams.ufrag)",
                "a=ice-pwd:\(iceParams.pwd)",
                "a=fingerprint:\(iceParams.fingerprintHash) \(iceParams.fingerprintValue)",
                "a=setup:\(iceParams.setup)",
                "a=mid:\(dataMid)",
                "a=sctp-port:\(sctpPort)",
                "a=max-message-size:262144"
            ])
        }
        // Remote tracks (each gets its own stable m-line)
        for track in remoteTracks {
            let template = track.mediaKind == .audio ? audioTemplate : videoTemplate
            if let template {
                let dir = track.active ? "sendonly" : "inactive"
                lines.append(contentsOf: mediaSectionLines(mid: track.mid, template: template, direction: dir, remoteTrack: track))
            }
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private func mediaSectionLines(
        mid: String,
        template: MediaTemplate,
        direction: String,
        remoteTrack: JitsiRemoteMediaTrack?
    ) -> [String] {
        let ptIDs = template.payloadTypes.map(\.id).joined(separator: " ")
        var lines: [String] = [
            "m=\(template.media) 9 UDP/TLS/RTP/SAVPF \(ptIDs)",
            "c=IN IP4 0.0.0.0",
            "a=rtcp:9 IN IP4 0.0.0.0",
            "a=ice-ufrag:\(iceParams.ufrag)",
            "a=ice-pwd:\(iceParams.pwd)",
            "a=fingerprint:\(iceParams.fingerprintHash) \(iceParams.fingerprintValue)",
            "a=setup:\(iceParams.setup)",
            "a=mid:\(mid)",
            "a=\(direction)",
            "a=rtcp-mux",
            "a=rtcp-rsize"
        ]
        for ext in template.headerExtensions {
            lines.append("a=extmap:\(ext.id) \(ext.uri)")
        }
        for pt in template.payloadTypes {
            let ch = pt.channels.map { "/\($0)" } ?? ""
            lines.append("a=rtpmap:\(pt.id) \(pt.name)/\(pt.clockrate)\(ch)")
            if !pt.parameters.isEmpty {
                let joined = pt.parameters.map { "\($0.0)=\($0.1)" }.joined(separator: ";")
                lines.append("a=fmtp:\(pt.id) \(joined)")
            }
            for fb in pt.rtcpFeedbacks {
                if let sub = fb.1, !sub.isEmpty {
                    lines.append("a=rtcp-fb:\(pt.id) \(fb.0) \(sub)")
                } else {
                    lines.append("a=rtcp-fb:\(pt.id) \(fb.0)")
                }
            }
        }
        if let track = remoteTrack, track.active {
            lines.append("a=msid:\(track.msid)")
            for (sem, ssrcs) in track.ssrcGroups {
                lines.append("a=ssrc-group:\(sem) \(ssrcs.joined(separator: " "))")
            }
            for ssrc in track.ssrcs {
                lines.append("a=ssrc:\(ssrc) cname:\(track.cname)")
                lines.append("a=ssrc:\(ssrc) msid:\(track.msid)")
            }
        }
        return lines
    }

    private func parseLocalSDPMedia(_ sdp: String) -> (
        ice: ICEParams,
        audioSource: JitsiLocalVideoSource?,
        cameraSource: JitsiLocalVideoSource?,
        shareSource: JitsiLocalVideoSource?
    ) {
        let lines = sdp.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        var ice = ICEParams(ufrag: "", pwd: "", fingerprintHash: "sha-256", fingerprintValue: "", setup: "active")
        var currentMid = ""
        var midSSRCs: [String: [String]] = [:]
        var midGroups: [String: [(String, [String])]] = [:]
        var ssrcCname: [String: String] = [:]
        var ssrcMsid: [String: String] = [:]
        var midDir: [String: String] = [:]

        for raw in lines {
            let line = raw.trimmingCharacters(in: .newlines)
            if line.hasPrefix("m=") {
                currentMid = ""
            } else if line.hasPrefix("a=mid:") {
                currentMid = String(line.dropFirst(6))
            } else if line.hasPrefix("a=ice-ufrag:"), ice.ufrag.isEmpty {
                ice.ufrag = String(line.dropFirst(12))
            } else if line.hasPrefix("a=ice-pwd:"), ice.pwd.isEmpty {
                ice.pwd = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fingerprint:"), ice.fingerprintValue.isEmpty {
                let parts = line.dropFirst(14).split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    ice.fingerprintHash = String(parts[0])
                    ice.fingerprintValue = String(parts[1])
                }
            } else if line.hasPrefix("a=setup:") {
                ice.setup = String(line.dropFirst(8))
            } else if line == "a=sendonly" || line == "a=sendrecv" || line == "a=recvonly" || line == "a=inactive" {
                if !currentMid.isEmpty { midDir[currentMid] = String(line.dropFirst(2)) }
            } else if line.hasPrefix("a=ssrc-group:") {
                let parts = line.dropFirst(13).split(separator: " ").map(String.init)
                if parts.count >= 2, !currentMid.isEmpty {
                    midGroups[currentMid, default: []].append((parts[0], Array(parts.dropFirst())))
                }
            } else if line.hasPrefix("a=ssrc:") {
                let body = line.dropFirst(7)
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, !currentMid.isEmpty {
                    let ssrc = String(parts[0])
                    if !(midSSRCs[currentMid]?.contains(ssrc) ?? false) {
                        midSSRCs[currentMid, default: []].append(ssrc)
                    }
                    let kv = String(parts[1])
                    if kv.hasPrefix("cname:") { ssrcCname[ssrc] = String(kv.dropFirst(6)) }
                    else if kv.hasPrefix("msid:") { ssrcMsid[ssrc] = String(kv.dropFirst(5)) }
                }
            }
        }

        func makeSource(mid: String, name: String, videoType: String?) -> JitsiLocalVideoSource? {
            let dir = midDir[mid] ?? ""
            guard dir == "sendonly" || dir == "sendrecv",
                  let ssrcs = midSSRCs[mid], !ssrcs.isEmpty else {
                return nil
            }
            let first = ssrcs[0]
            return JitsiLocalVideoSource(
                sourceName: name,
                ssrcs: ssrcs,
                ssrcGroups: midGroups[mid] ?? [],
                cname: ssrcCname[first] ?? endpointID,
                msid: ssrcMsid[first] ?? "stream \(name)",
                videoType: videoType
            )
        }

        let audio = makeSource(mid: localAudioMid, name: localAudioSourceName, videoType: nil)
        let camera = makeSource(mid: localCameraMid, name: localCameraSourceName, videoType: "camera")
        let share = makeSource(mid: localShareMid, name: localShareSourceName, videoType: "desktop")
        return (ice, audio, camera, share)
    }

    private func makeAcceptContent(
        name: String,
        media: String,
        template: MediaTemplate?,
        sources: [JitsiLocalVideoSource],
        ice: ICEParams
    ) -> JitsiXMLNode {
        var descChildren: [JitsiXMLNode] = []
        if let template {
            for pt in template.payloadTypes {
                var attrs: [String: String] = ["id": pt.id, "name": pt.name, "clockrate": pt.clockrate]
                if let ch = pt.channels { attrs["channels"] = ch }
                var ptChildren: [JitsiXMLNode] = []
                for (k, v) in pt.parameters {
                    ptChildren.append(JitsiXMLNode(name: "parameter", attributes: ["name": k, "value": v]))
                }
                for (t, s) in pt.rtcpFeedbacks {
                    var fbAttrs = ["type": t]
                    if let s { fbAttrs["subtype"] = s }
                    ptChildren.append(JitsiXMLNode(name: "rtcp-fb", attributes: fbAttrs))
                }
                descChildren.append(JitsiXMLNode(name: "payload-type", attributes: attrs, children: ptChildren))
            }
            for ext in template.headerExtensions {
                descChildren.append(JitsiXMLNode(name: "rtp-hdrext", attributes: ["id": ext.id, "uri": ext.uri]))
            }
        }
        descChildren.append(JitsiXMLNode(name: "rtcp-mux"))
        for src in sources {
            descChildren.append(contentsOf: jingleSourceNodes(for: src))
        }

        let desc = JitsiXMLNode(
            name: "description",
            attributes: ["xmlns": "urn:xmpp:jingle:apps:rtp:1", "media": media],
            children: descChildren
        )
        return JitsiXMLNode(
            name: "content",
            attributes: ["creator": "initiator", "name": name, "senders": "both"],
            children: [desc, makeTransportNode(ice: ice, includeSCTP: false)]
        )
    }

    private func makeTransportNode(ice: ICEParams, includeSCTP: Bool) -> JitsiXMLNode {
        var children: [JitsiXMLNode] = [
            JitsiXMLNode(
                name: "fingerprint",
                attributes: ["xmlns": "urn:xmpp:jingle:apps:dtls:0", "hash": ice.fingerprintHash, "setup": ice.setup],
                text: ice.fingerprintValue
            )
        ]
        if includeSCTP {
            children.append(JitsiXMLNode(name: "sctpmap", attributes: ["number": sctpPort, "protocol": "webrtc-datachannel"]))
        }
        return JitsiXMLNode(
            name: "transport",
            attributes: ["xmlns": "urn:xmpp:jingle:transports:ice-udp:1", "ufrag": ice.ufrag, "pwd": ice.pwd],
            children: children
        )
    }

    private func jingleSourceNodes(for src: JitsiLocalVideoSource) -> [JitsiXMLNode] {
        var nodes: [JitsiXMLNode] = []
        for ssrc in src.ssrcs {
            var attrs: [String: String] = [
                "xmlns": "urn:xmpp:jingle:apps:rtp:ssma:0",
                "ssrc": ssrc,
                "name": src.sourceName
            ]
            if let videoType = src.videoType {
                attrs["videoType"] = videoType
            }
            nodes.append(JitsiXMLNode(
                name: "source",
                attributes: attrs,
                children: [
                    JitsiXMLNode(name: "parameter", attributes: ["name": "cname", "value": src.cname]),
                    JitsiXMLNode(name: "parameter", attributes: ["name": "msid", "value": src.msid])
                ]
            ))
        }
        for (sem, groupSSRCs) in src.ssrcGroups {
            nodes.append(JitsiXMLNode(
                name: "ssrc-group",
                attributes: ["xmlns": "urn:xmpp:jingle:apps:rtp:ssma:0", "semantics": sem],
                children: groupSSRCs.map { JitsiXMLNode(name: "source", attributes: ["ssrc": $0]) }
            ))
        }
        return nodes
    }

    private func makeSourceChangeIQ(action: String, sources: [JitsiLocalVideoSource], to: String) -> JitsiXMLNode {
        let children = sources.flatMap { jingleSourceNodes(for: $0) }
        return JitsiXMLNode(
            name: "iq",
            attributes: ["to": to, "type": "set", "id": "jingle-\(action)-\(UUID().uuidString.prefix(8))"],
            children: [
                JitsiXMLNode(
                    name: "jingle",
                    attributes: ["xmlns": "urn:xmpp:jingle:1", "action": action, "sid": jingleSID],
                    children: [
                        JitsiXMLNode(
                            name: "content",
                            attributes: ["creator": "initiator", "name": videoContentName],
                            children: [
                                JitsiXMLNode(
                                    name: "description",
                                    attributes: ["xmlns": "urn:xmpp:jingle:apps:rtp:1", "media": "video"],
                                    children: children
                                )
                            ]
                        )
                    ]
                )
            ]
        )
    }

    private func candidateSDPLine(from cand: JitsiXMLNode) -> String? {
        guard let foundation = cand.attributes["foundation"],
              let component = cand.attributes["component"],
              let proto = cand.attributes["protocol"],
              let priority = cand.attributes["priority"],
              let ip = cand.attributes["ip"],
              let port = cand.attributes["port"],
              let type = cand.attributes["type"] else {
            return nil
        }
        var parts = ["candidate:\(foundation)", component, proto, priority, ip, port, "typ", type]
        if let relAddr = cand.attributes["rel-addr"], let relPort = cand.attributes["rel-port"] {
            parts.append(contentsOf: ["raddr", relAddr, "rport", relPort])
        }
        if let tcptype = cand.attributes["tcptype"] {
            parts.append(contentsOf: ["tcptype", tcptype])
        }
        return parts.joined(separator: " ")
    }

    private func parseSDPCandidateLine(_ line: String) -> JitsiXMLNode? {
        let stripped = line.hasPrefix("a=") ? String(line.dropFirst(2)) : line
        guard stripped.hasPrefix("candidate:") else { return nil }
        let parts = stripped.dropFirst("candidate:".count).split(separator: " ").map(String.init)
        guard parts.count >= 8, parts[6] == "typ" else { return nil }
        var attrs: [String: String] = [
            "foundation": parts[0],
            "component": parts[1],
            "protocol": parts[2].lowercased(),
            "priority": parts[3],
            "ip": parts[4],
            "port": parts[5],
            "type": parts[7],
            "generation": "0"
        ]
        var i = 8
        while i + 1 < parts.count {
            let key = parts[i], val = parts[i + 1]
            if key == "raddr" { attrs["rel-addr"] = val }
            else if key == "rport" { attrs["rel-port"] = val }
            else if key == "tcptype" { attrs["tcptype"] = val }
            i += 2
        }
        return JitsiXMLNode(name: "candidate", attributes: attrs)
    }
}
