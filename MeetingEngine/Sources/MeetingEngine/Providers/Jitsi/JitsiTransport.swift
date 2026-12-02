import ConferenceCore
import Foundation

@MainActor protocol JitsiSignalingTransport: AnyObject {
    var fullJID: String { get }
    var onStanza: ((JitsiXMLNode) async throws -> Void)? { get set }
    var onFailure: ((Error) -> Void)? { get set }
    func connect() async throws
    func send(_ node: JitsiXMLNode) async throws
    func sendIQ(_ iq: JitsiXMLNode, timeoutSeconds: TimeInterval) async throws -> JitsiXMLNode
    func close(mucOccupantJID: String?) async
}

extension JitsiSignalingTransport {
    func sendIQ(_ iq: JitsiXMLNode) async throws -> JitsiXMLNode {
        try await sendIQ(iq, timeoutSeconds: 12)
    }
}

enum JitsiTransportFactory {
    @MainActor
    static func make(bootstrap: JitsiBootstrap, session: URLSession) -> any JitsiSignalingTransport {
        let cfg = bootstrap.config
        if let wsURL = cfg.websocketURL, (!cfg.preferBosh || cfg.boshURL == nil) {
            return JitsiHybridTransport(
                bootstrap: bootstrap,
                websocketURL: wsURL,
                boshURL: cfg.boshURL,
                session: session
            )
        }
        if let boshURL = cfg.boshURL {
            return JitsiBOSHTransport(bootstrap: bootstrap, boshURL: boshURL, session: session)
        }
        return JitsiBOSHTransport(bootstrap: bootstrap, boshURL: cfg.configBaseURL, session: session)
    }
}

/// Tries RFC 7395 XMPP over WebSocket first and falls back to XEP-0124 BOSH if WebSocket fails before auth.
@MainActor final class JitsiHybridTransport: JitsiSignalingTransport {
    private let bootstrap: JitsiBootstrap
    private let websocketURL: URL
    private let boshURL: URL?
    private let session: URLSession
    private var active: (any JitsiSignalingTransport)?

    var fullJID: String { active?.fullJID ?? "" }
    var onStanza: ((JitsiXMLNode) async throws -> Void)? {
        didSet { active?.onStanza = onStanza }
    }
    var onFailure: ((Error) -> Void)? {
        didSet { active?.onFailure = onFailure }
    }

    init(bootstrap: JitsiBootstrap, websocketURL: URL, boshURL: URL?, session: URLSession) {
        self.bootstrap = bootstrap
        self.websocketURL = websocketURL
        self.boshURL = boshURL
        self.session = session
    }

    func connect() async throws {
        let ws = JitsiWebSocketTransport(bootstrap: bootstrap, websocketURL: websocketURL, session: session)
        ws.onStanza = onStanza
        ws.onFailure = onFailure
        active = ws
        do {
            try await ws.connect()
        } catch {
            ws.onFailure = nil
            ws.onStanza = nil
            await ws.close(mucOccupantJID: nil)
            guard let boshURL, !Task.isCancelled else { throw error }
            let bosh = JitsiBOSHTransport(bootstrap: bootstrap, boshURL: boshURL, session: session)
            bosh.onStanza = onStanza
            bosh.onFailure = onFailure
            active = bosh
            try await bosh.connect()
        }
    }

    func send(_ node: JitsiXMLNode) async throws {
        guard let active else { throw JitsiError.disconnected }
        try await active.send(node)
    }

    func sendIQ(_ iq: JitsiXMLNode, timeoutSeconds: TimeInterval) async throws -> JitsiXMLNode {
        guard let active else { throw JitsiError.disconnected }
        return try await active.sendIQ(iq, timeoutSeconds: timeoutSeconds)
    }

    func close(mucOccupantJID: String?) async {
        let current = active
        active = nil
        await current?.close(mucOccupantJID: mucOccupantJID)
    }
}

// MARK: - Shared SASL / IQ coordinator helper

private enum JitsiXMPPAuth {
    static func roomURL(base: URL, mucRoomName: String, jwt: String?) -> URL {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name == "room" }) {
            items.append(URLQueryItem(name: "room", value: mucRoomName))
        }
        if let jwt, !jwt.isEmpty, !items.contains(where: { $0.name == "token" }) {
            items.append(URLQueryItem(name: "token", value: jwt))
        }
        comps.queryItems = items
        return comps.url ?? base
    }

    static func authNode(bootstrap: JitsiBootstrap, mechanisms: [String]) throws -> JitsiXMLNode {
        if let user = bootstrap.authUsername, let pass = bootstrap.authPassword,
           mechanisms.contains("PLAIN") {
            let bareUser = user.split(separator: "@").first.map(String.init) ?? user
            let payload = Data("\0\(bareUser)\0\(pass)".utf8).base64EncodedString()
            return JitsiXMLNode(
                name: "auth",
                attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-sasl", "mechanism": "PLAIN"],
                text: payload
            )
        }
        if mechanisms.contains("ANONYMOUS") {
            return JitsiXMLNode(
                name: "auth",
                attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-sasl", "mechanism": "ANONYMOUS"]
            )
        }
        throw JitsiError.authRequired
    }

    static func mechanisms(in featuresNode: JitsiXMLNode) -> [String] {
        guard let mechs = featuresNode.firstChild(named: "mechanisms") else { return [] }
        return mechs.children(named: "mechanism").map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func bindIQ(id: String, resource: String) -> JitsiXMLNode {
        JitsiXMLNode(
            name: "iq",
            attributes: ["type": "set", "id": id],
            children: [
                JitsiXMLNode(
                    name: "bind",
                    attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-bind"],
                    children: [JitsiXMLNode(name: "resource", text: resource)]
                )
            ]
        )
    }

    static func sessionIQ(id: String) -> JitsiXMLNode {
        JitsiXMLNode(
            name: "iq",
            attributes: ["type": "set", "id": id],
            children: [JitsiXMLNode(name: "session", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-session"])]
        )
    }

    static func pingPongIfPing(_ stanza: JitsiXMLNode, fullJID: String) -> JitsiXMLNode? {
        guard stanza.localName == "iq",
              stanza.attributes["type"] == "get",
              stanza.firstChild(named: "ping", xmlns: "urn:xmpp:ping") != nil,
              let id = stanza.attributes["id"] else {
            return nil
        }
        var attrs: [String: String] = ["type": "result", "id": id]
        if let from = stanza.attributes["from"] { attrs["to"] = from }
        if !fullJID.isEmpty { attrs["from"] = fullJID }
        return JitsiXMLNode(name: "iq", attributes: attrs)
    }
}

// MARK: - RFC 7395 XMPP over WebSocket

@MainActor final class JitsiWebSocketTransport: JitsiSignalingTransport {
    private let bootstrap: JitsiBootstrap
    private let websocketURL: URL
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var readerTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var closed = false

    private(set) var fullJID = ""
    var onStanza: ((JitsiXMLNode) async throws -> Void)?
    var onFailure: ((Error) -> Void)?

    private struct PendingIQ {
        let completion: CheckedContinuation<JitsiXMLNode, Error>
        let timeout: Task<Void, Never>
    }
    private var pendingIQs: [String: PendingIQ] = [:]
    private var incomingWaiter: CheckedContinuation<JitsiXMLNode, Error>?
    private var bufferedHandshakeStanzas: [JitsiXMLNode] = []

    init(bootstrap: JitsiBootstrap, websocketURL: URL, session: URLSession) {
        self.bootstrap = bootstrap
        self.websocketURL = websocketURL
        self.session = session
    }

    func connect() async throws {
        guard !closed else { throw JitsiError.disconnected }
        let url = JitsiXMPPAuth.roomURL(base: websocketURL, mucRoomName: bootstrap.target.mucRoomName, jwt: bootstrap.target.jwt)
        let ws = session.webSocketTask(with: url, protocols: ["xmpp"])
        ws.maximumMessageSize = 4_000_000
        self.socket = ws
        ws.resume()

        readerTask = Task { [weak self] in await self?.readLoop() }

        // 1. Open stream
        try await sendRaw(JitsiXMLNode(
            name: "open",
            attributes: [
                "xmlns": "urn:ietf:params:xml:ns:xmpp-framing",
                "to": bootstrap.xmppDomain,
                "version": "1.0"
            ]
        ))

        let features1 = try await awaitHandshakeNode { $0.localName == "features" }
        let mechs = JitsiXMPPAuth.mechanisms(in: features1)
        let auth = try JitsiXMPPAuth.authNode(bootstrap: bootstrap, mechanisms: mechs)
        try await sendRaw(auth)

        let authReply = try await awaitHandshakeNode { $0.localName == "success" || $0.localName == "failure" }
        if authReply.localName == "failure" {
            throw JitsiError.authRequired
        }

        // 2. Restart stream post-SASL
        try await sendRaw(JitsiXMLNode(
            name: "open",
            attributes: [
                "xmlns": "urn:ietf:params:xml:ns:xmpp-framing",
                "to": bootstrap.xmppDomain,
                "version": "1.0"
            ]
        ))
        let features2 = try await awaitHandshakeNode { $0.localName == "features" }

        // 3. Resource bind
        let bindID = "bind-\(UUID().uuidString.prefix(8))"
        let bindReply = try await sendIQ(JitsiXMPPAuth.bindIQ(id: bindID, resource: bootstrap.endpointID), timeoutSeconds: 10)
        if bindReply.attributes["type"] == "error" {
            throw JitsiError.invalidResponse
        }
        guard let jid = bindReply.firstChild(named: "bind")?.firstChild(named: "jid")?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !jid.isEmpty else {
            throw JitsiError.invalidResponse
        }
        fullJID = jid

        if features2.firstChild(named: "session") != nil {
            let sessID = "sess-\(UUID().uuidString.prefix(8))"
            _ = try? await sendIQ(JitsiXMPPAuth.sessionIQ(id: sessID), timeoutSeconds: 8)
        }

        startHeartbeat()
        // Deliver any stanzas that arrived right after bind
        let queued = bufferedHandshakeStanzas
        bufferedHandshakeStanzas.removeAll()
        for stanza in queued {
            try await dispatchIncoming(stanza)
        }
    }

    func send(_ node: JitsiXMLNode) async throws {
        guard !closed, !fullJID.isEmpty else { throw JitsiError.disconnected }
        try await sendRaw(node)
    }

    func sendIQ(_ iq: JitsiXMLNode, timeoutSeconds: TimeInterval) async throws -> JitsiXMLNode {
        guard !closed else { throw JitsiError.disconnected }
        var outgoing = iq
        let id = outgoing.attributes["id"] ?? "iq-\(UUID().uuidString.prefix(8))"
        outgoing.attributes["id"] = id
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                self?.completeIQ(id, result: .failure(JitsiError.timedOut))
            }
            pendingIQs[id] = PendingIQ(completion: continuation, timeout: timeout)
            Task { [weak self] in
                do { try await self?.sendRaw(outgoing) }
                catch { self?.completeIQ(id, result: .failure(error)) }
            }
        }
    }

    func close(mucOccupantJID: String?) async {
        guard !closed else { return }
        closed = true
        onFailure = nil
        onStanza = nil
        pingTask?.cancel(); pingTask = nil
        if let waiter = incomingWaiter {
            incomingWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
        for id in Array(pendingIQs.keys) { completeIQ(id, result: .failure(CancellationError())) }
        if let ws = socket {
            if let mucOccupantJID, !fullJID.isEmpty {
                let unavail = JitsiXMLNode(
                    name: "presence",
                    attributes: ["from": fullJID, "to": mucOccupantJID, "type": "unavailable"]
                )
                try? await ws.send(.string(unavail.xmlString))
            }
            let closeFrame = JitsiXMLNode(
                name: "close",
                attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-framing"]
            )
            try? await ws.send(.string(closeFrame.xmlString))
            ws.cancel(with: .normalClosure, reason: nil)
        }
        readerTask?.cancel(); readerTask = nil
        socket = nil
        fullJID = ""
    }

    private func sendRaw(_ node: JitsiXMLNode) async throws {
        guard !closed, let socket else { throw JitsiError.disconnected }
        try await socket.send(.string(node.xmlString))
    }

    private func awaitHandshakeNode(matching predicate: @escaping (JitsiXMLNode) -> Bool) async throws -> JitsiXMLNode {
        if let idx = bufferedHandshakeStanzas.firstIndex(where: predicate) {
            return bufferedHandshakeStanzas.remove(at: idx)
        }
        let deadline = Date().addingTimeInterval(12)
        while !closed && !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw JitsiError.timedOut }
            let node: JitsiXMLNode = try await withCheckedThrowingContinuation { cont in
                incomingWaiter = cont
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(remaining))
                    guard let self, let waiter = self.incomingWaiter else { return }
                    self.incomingWaiter = nil
                    waiter.resume(throwing: JitsiError.timedOut)
                }
            }
            if predicate(node) { return node }
            bufferedHandshakeStanzas.append(node)
        }
        throw CancellationError()
    }

    private func readLoop() async {
        guard let socket else { return }
        while !closed && !Task.isCancelled {
            do {
                let message = try await socket.receive()
                let xmlText: String
                switch message {
                case .string(let s): xmlText = s
                case .data(let d): xmlText = String(decoding: d, as: UTF8.self)
                @unknown default: continue
                }
                guard let node = JitsiXMLNode.parse(xmlText) else { continue }
                if node.localName == "close" {
                    if !closed { fail(JitsiError.disconnected) }
                    return
                }
                if let waiter = incomingWaiter {
                    incomingWaiter = nil
                    waiter.resume(returning: node)
                } else if fullJID.isEmpty {
                    if node.localName == "iq", let id = node.attributes["id"],
                       (node.attributes["type"] == "result" || node.attributes["type"] == "error") {
                        completeIQ(id, result: .success(node))
                    } else {
                        bufferedHandshakeStanzas.append(node)
                    }
                } else {
                    try await dispatchIncoming(node)
                }
            } catch {
                if !closed && !Task.isCancelled {
                    fail(error)
                }
                return
            }
        }
    }

    private func dispatchIncoming(_ node: JitsiXMLNode) async throws {
        if let pong = JitsiXMPPAuth.pingPongIfPing(node, fullJID: fullJID) {
            try? await sendRaw(pong)
            return
        }
        if node.localName == "iq",
           let id = node.attributes["id"],
           let type = node.attributes["type"],
           (type == "result" || type == "error"),
           pendingIQs[id] != nil {
            completeIQ(id, result: .success(node))
            return
        }
        try await onStanza?(node)
    }

    private func completeIQ(_ id: String, result: Result<JitsiXMLNode, Error>) {
        guard let pending = pendingIQs.removeValue(forKey: id) else { return }
        pending.timeout.cancel()
        pending.completion.resume(with: result)
    }

    private func startHeartbeat() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while let self, !self.closed, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard !self.closed, !Task.isCancelled else { return }
                let ping = JitsiXMLNode(
                    name: "iq",
                    attributes: ["from": self.fullJID, "to": self.bootstrap.xmppDomain, "type": "get"],
                    children: [JitsiXMLNode(name: "ping", attributes: ["xmlns": "urn:xmpp:ping"])]
                )
                do {
                    _ = try await self.sendIQ(ping, timeoutSeconds: 10)
                } catch {
                    if !self.closed && !Task.isCancelled { self.fail(error) }
                    return
                }
            }
        }
    }

    private func fail(_ error: Error) {
        if let waiter = incomingWaiter {
            incomingWaiter = nil
            waiter.resume(throwing: error)
        }
        for id in Array(pendingIQs.keys) { completeIQ(id, result: .failure(error)) }
        let handler = onFailure
        onFailure = nil
        handler?(error)
    }
}

// MARK: - XEP-0124 / XEP-0206 HTTP BOSH Transport

@MainActor final class JitsiBOSHTransport: JitsiSignalingTransport {
    private let bootstrap: JitsiBootstrap
    private let boshEndpoint: URL
    private let session: URLSession
    private var sid = ""
    private var rid: UInt64 = UInt64.random(in: 100_000_000...999_999_999)
    private var inFlightRequests = 0
    private var outgoingQueue: [JitsiXMLNode] = []
    private var flushScheduled = false
    private var pollLoopTask: Task<Void, Never>?
    private var closed = false

    private(set) var fullJID = ""
    var onStanza: ((JitsiXMLNode) async throws -> Void)?
    var onFailure: ((Error) -> Void)?

    private struct PendingIQ {
        let completion: CheckedContinuation<JitsiXMLNode, Error>
        let timeout: Task<Void, Never>
    }
    private var pendingIQs: [String: PendingIQ] = [:]

    init(bootstrap: JitsiBootstrap, boshURL: URL, session: URLSession) {
        self.bootstrap = bootstrap
        self.boshEndpoint = JitsiXMPPAuth.roomURL(base: boshURL, mucRoomName: bootstrap.target.mucRoomName, jwt: bootstrap.target.jwt)
        self.session = session
    }

    func connect() async throws {
        guard !closed else { throw JitsiError.disconnected }

        // 1. Session creation
        let openBody = JitsiXMLNode(
            name: "body",
            attributes: [
                "rid": nextRID(),
                "xmlns": "http://jabber.org/protocol/httpbind",
                "to": bootstrap.xmppDomain,
                "xml:lang": "en",
                "wait": "60",
                "hold": "1",
                "ver": "1.6",
                "xmpp:version": "1.0",
                "xmlns:xmpp": "urn:xmpp:xbosh"
            ]
        )
        let openReply = try await postBOSH(openBody, timeout: 15)
        guard let sessionID = openReply.attributes["sid"], !sessionID.isEmpty,
              openReply.attributes["type"] != "terminate" else {
            throw JitsiError.invalidResponse
        }
        sid = sessionID

        var features1 = openReply.firstChild(named: "features")
        if features1 == nil {
            let pollReply = try await postBOSH(emptyBody(), timeout: 15)
            features1 = pollReply.firstChild(named: "features")
        }
        guard let features1 else { throw JitsiError.invalidResponse }

        // 2. SASL Auth
        let mechs = JitsiXMPPAuth.mechanisms(in: features1)
        let auth = try JitsiXMPPAuth.authNode(bootstrap: bootstrap, mechanisms: mechs)
        let authReply = try await postBOSH(bodyWith([auth]), timeout: 15)
        var authResult = authReply.children.first { $0.localName == "success" || $0.localName == "failure" }
        if authResult == nil {
            let pollReply = try await postBOSH(emptyBody(), timeout: 15)
            authResult = pollReply.children.first { $0.localName == "success" || $0.localName == "failure" }
        }
        guard let authResult, authResult.localName == "success" else {
            throw JitsiError.authRequired
        }

        // 3. Stream restart
        let restartBody = JitsiXMLNode(
            name: "body",
            attributes: [
                "rid": nextRID(),
                "sid": sid,
                "xmlns": "http://jabber.org/protocol/httpbind",
                "to": bootstrap.xmppDomain,
                "xml:lang": "en",
                "xmpp:restart": "true",
                "xmlns:xmpp": "urn:xmpp:xbosh"
            ]
        )
        let restartReply = try await postBOSH(restartBody, timeout: 15)
        var features2 = restartReply.firstChild(named: "features")
        if features2 == nil {
            let pollReply = try await postBOSH(emptyBody(), timeout: 15)
            features2 = pollReply.firstChild(named: "features")
        }
        guard let features2 else { throw JitsiError.invalidResponse }

        // 4. Bind resource (inline synchronous handshake before starting long-poll loop)
        let bindID = "bind-\(UUID().uuidString.prefix(8))"
        let bindReply = try await postBOSH(bodyWith([JitsiXMPPAuth.bindIQ(id: bindID, resource: bootstrap.endpointID)]), timeout: 15)
        var bindStanza = bindReply.children.first { $0.localName == "iq" && $0.attributes["id"] == bindID }
        if bindStanza == nil {
            let pollReply = try await postBOSH(emptyBody(), timeout: 15)
            bindStanza = pollReply.children.first { $0.localName == "iq" && $0.attributes["id"] == bindID }
        }
        guard let bindStanza, bindStanza.attributes["type"] != "error",
              let jid = bindStanza.firstChild(named: "bind")?.firstChild(named: "jid")?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !jid.isEmpty else {
            throw JitsiError.invalidResponse
        }
        fullJID = jid

        if features2.firstChild(named: "session") != nil {
            let sessID = "sess-\(UUID().uuidString.prefix(8))"
            _ = try? await postBOSH(bodyWith([JitsiXMPPAuth.sessionIQ(id: sessID)]), timeout: 10)
        }

        // Start background long-poll receiver
        pollLoopTask = Task { [weak self] in await self?.runPollLoop() }
    }

    func send(_ node: JitsiXMLNode) async throws {
        guard !closed, !sid.isEmpty, !fullJID.isEmpty else { throw JitsiError.disconnected }
        outgoingQueue.append(node)
        scheduleFlush()
    }

    func sendIQ(_ iq: JitsiXMLNode, timeoutSeconds: TimeInterval) async throws -> JitsiXMLNode {
        guard !closed, !sid.isEmpty else { throw JitsiError.disconnected }
        var outgoing = iq
        let id = outgoing.attributes["id"] ?? "iq-\(UUID().uuidString.prefix(8))"
        outgoing.attributes["id"] = id
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                self?.completeIQ(id, result: .failure(JitsiError.timedOut))
            }
            pendingIQs[id] = PendingIQ(completion: continuation, timeout: timeout)
            outgoingQueue.append(outgoing)
            scheduleFlush()
        }
    }

    func close(mucOccupantJID: String?) async {
        guard !closed else { return }
        closed = true
        onFailure = nil
        onStanza = nil
        pollLoopTask?.cancel(); pollLoopTask = nil
        for id in Array(pendingIQs.keys) { completeIQ(id, result: .failure(CancellationError())) }
        if !sid.isEmpty {
            var children: [JitsiXMLNode] = []
            if let mucOccupantJID, !fullJID.isEmpty {
                children.append(JitsiXMLNode(
                    name: "presence",
                    attributes: ["from": fullJID, "to": mucOccupantJID, "type": "unavailable"]
                ))
            }
            let term = JitsiXMLNode(
                name: "body",
                attributes: [
                    "rid": nextRID(),
                    "sid": sid,
                    "type": "terminate",
                    "xmlns": "http://jabber.org/protocol/httpbind"
                ],
                children: children
            )
            _ = try? await postBOSH(term, timeout: 3)
        }
        outgoingQueue.removeAll()
        sid = ""
        fullJID = ""
    }

    private func nextRID() -> String {
        rid &+= 1
        return String(rid)
    }

    private func emptyBody() -> JitsiXMLNode {
        JitsiXMLNode(
            name: "body",
            attributes: [
                "rid": nextRID(),
                "sid": sid,
                "xmlns": "http://jabber.org/protocol/httpbind"
            ]
        )
    }

    private func bodyWith(_ children: [JitsiXMLNode]) -> JitsiXMLNode {
        JitsiXMLNode(
            name: "body",
            attributes: [
                "rid": nextRID(),
                "sid": sid,
                "xmlns": "http://jabber.org/protocol/httpbind"
            ],
            children: children
        )
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            await self.flushOutgoing()
        }
    }

    private func flushOutgoing() async {
        guard !closed, !sid.isEmpty, !outgoingQueue.isEmpty else { return }
        guard inFlightRequests < 2 else { return }
        let batch = outgoingQueue
        outgoingQueue.removeAll()
        await sendBOSHAndHandle(bodyWith(batch), timeout: 65)
        if !outgoingQueue.isEmpty && !closed {
            scheduleFlush()
        }
    }

    private func runPollLoop() async {
        while !closed && !Task.isCancelled && !sid.isEmpty {
            if !outgoingQueue.isEmpty {
                await flushOutgoing()
                continue
            }
            if inFlightRequests == 0 {
                await sendBOSHAndHandle(emptyBody(), timeout: 65)
            } else {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func sendBOSHAndHandle(_ body: JitsiXMLNode, timeout: TimeInterval) async {
        inFlightRequests += 1
        defer { inFlightRequests = max(0, inFlightRequests - 1) }
        do {
            let reply = try await postBOSH(body, timeout: timeout)
            guard !closed else { return }
            if reply.attributes["type"] == "terminate" {
                fail(JitsiError.disconnected)
                return
            }
            for child in reply.children {
                if closed { return }
                try await dispatchIncoming(child)
            }
        } catch {
            if !closed && !Task.isCancelled {
                fail(error)
            }
        }
    }

    private func dispatchIncoming(_ node: JitsiXMLNode) async throws {
        if let pong = JitsiXMPPAuth.pingPongIfPing(node, fullJID: fullJID) {
            outgoingQueue.append(pong)
            scheduleFlush()
            return
        }
        if node.localName == "iq",
           let id = node.attributes["id"],
           let type = node.attributes["type"],
           (type == "result" || type == "error"),
           pendingIQs[id] != nil {
            completeIQ(id, result: .success(node))
            return
        }
        try await onStanza?(node)
    }

    private func completeIQ(_ id: String, result: Result<JitsiXMLNode, Error>) {
        guard let pending = pendingIQs.removeValue(forKey: id) else { return }
        pending.timeout.cancel()
        pending.completion.resume(with: result)
    }

    private func postBOSH(_ body: JitsiXMLNode, timeout: TimeInterval) async throws -> JitsiXMLNode {
        var request = URLRequest(url: boshEndpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.xmlString.utf8)
        let (data, response) = try await BoundedHTTP.load(request, session: session, maximumBytes: 4_000_000)
        guard response.statusCode == 200, let parsed = JitsiXMLNode.parse(data) else {
            throw JitsiError.invalidResponse
        }
        return parsed
    }

    private func fail(_ error: Error) {
        for id in Array(pendingIQs.keys) { completeIQ(id, result: .failure(error)) }
        let handler = onFailure
        onFailure = nil
        handler?(error)
    }
}
