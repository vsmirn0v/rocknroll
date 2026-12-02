import Foundation

public enum MeetingEngineEvidence: Equatable, Sendable {
    case guest(endpoint: URL)
    case community
    case telemost
    case trueconf
    case jitsi
}

public enum MeetingEngineDetection: Equatable, Sendable {
    case verified(MeetingEngineEvidence)
    case ambiguous
    case unknown
}

/// Read-only protocol discovery. Hostname and page text are never proof of an engine.
/// Responses are bounded, HTTPS redirects stay on the origin, and credentials/name
/// are never included in probes. Only positive, unambiguous evidence is cached.
public actor MeetingEngineDetector {
    private let serviceName: String
    private let session: URLSession
    private let timeout: TimeInterval
    private let lifetime: TimeInterval
    private let now: @Sendable () -> Date
    private let allowsAuthenticatedOrigin: @Sendable (URL) -> Bool
    private struct Cached {
        let evidence: MeetingEngineDetection
        let expires: Date
    }
    private var cache: [URL: Cached] = [:]

    public init(serviceName: String, session: URLSession? = nil, timeout: TimeInterval = 3,
                cacheLifetime: TimeInterval = 300,
                allowsAuthenticatedOrigin: @escaping @Sendable (URL) -> Bool = { _ in false },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.serviceName = serviceName
        self.timeout = min(10, max(0.05, timeout))
        self.lifetime = max(0, cacheLifetime)
        self.allowsAuthenticatedOrigin = allowsAuthenticatedOrigin
        self.now = now
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = self.timeout
        self.session = session ?? URLSession(configuration: config)
    }

    public func detect(_ invitation: URL) async throws -> MeetingEngineDetection {
        try Task.checkCancellation()
        if (try? TelemostTarget.parse(invitation.absoluteString)) != nil { return .verified(.telemost) }
        let guest = try JoinTarget.parse(invitation.absoluteString)
        let community = try? JamTarget.parseCompatibleInvitation(invitation.absoluteString)
        let trueconf = try? TrueConfTarget.parse(invitation.absoluteString)
        let jitsi = try? JitsiTarget.parse(invitation.absoluteString)
        // Community/TrueConf evidence is room-specific; subpath Jitsi is base-path-specific; guest-only results are origin-specific.
        let jitsiKey = jitsi.flatMap { $0.basePath.isEmpty ? nil : $0.configBaseURL }
        let key = community?.invitationURL ?? trueconf?.invitationURL ?? jitsiKey ?? guest.originURL
        if let cached = cache[key], cached.expires > now() { return cached.evidence }

        let session = self.session, timeout = self.timeout, serviceName = self.serviceName
        let allowAuthTrueConf = trueconf.map { allowsAuthenticatedOrigin($0.originURL) } ?? false
        // A task group rather than several `async let`s: multiple concurrent async let's
        // crash the Swift 6.3/6.4 runtime on macOS 26/27 ("freed pointer was not the
        // last allocation", swiftlang/swift#87481). The probes still run concurrently.
        let probes = await withTaskGroup(of: MeetingEngineEvidence?.self) { group in
            group.addTask { await Self.probeGuest(guest, serviceName: serviceName,
                                                  session: session, timeout: timeout) }
            group.addTask { await Self.probeCommunity(community,
                                                      session: session, timeout: timeout) }
            group.addTask { await Self.probeTrueConf(trueconf, allowAuthenticated: allowAuthTrueConf,
                                                     session: session, timeout: timeout) }
            group.addTask { await Self.probeJitsi(jitsi, session: session, timeout: timeout) }
            var results: [MeetingEngineEvidence?] = []
            for await result in group { results.append(result) }
            return results
        }
        let proofs = probes.compactMap { $0 }
        try Task.checkCancellation()
        let result: MeetingEngineDetection
        switch proofs.count {
        case 1: result = .verified(proofs[0])
        case 2...: result = .ambiguous
        default: result = .unknown
        }
        if case .verified = result, lifetime > 0 {
            cache = cache.filter { $0.value.expires > now() }
            if cache.count >= 32, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
                cache.removeValue(forKey: oldest)
            }
            cache[key] = Cached(evidence: result, expires: now().addingTimeInterval(lifetime))
        }
        return result
    }

    public func invalidate(_ invitation: URL) {
        guard let target = try? JoinTarget.parse(invitation.absoluteString) else { return }
        cache.removeValue(forKey: target.originURL)
        cache.removeValue(forKey: invitation)
        if let jitsi = try? JitsiTarget.parse(invitation.absoluteString) {
            cache.removeValue(forKey: jitsi.configBaseURL)
        }
    }

    public func invalidateOrigin(_ origin: URL) {
        let canonical = SiteOrigin.canonicalOrigin(for: origin) ?? origin
        cache = cache.filter { key, _ in
            SiteOrigin.canonicalOrigin(for: key) != canonical
        }
    }

    private static func probeGuest(_ target: JoinTarget, serviceName: String,
                                   session: URLSession, timeout: TimeInterval) async -> MeetingEngineEvidence? {
        let deadline = Date().addingTimeInterval(timeout)
        var paths = ["/.well-known/s2b-services.json"]
        let servicePath = "/.well-known/\(serviceName)-services.json"
        if serviceName.lowercased() != "s2b", servicePath != paths[0] {
            paths.append(servicePath)
        }
        for path in paths {
            guard !Task.isCancelled else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else { return nil }
            var components = URLComponents(url: target.originURL, resolvingAgainstBaseURL: false)!
            components.path = path
            do {
                let (data, response) = try await load(components.url!, session: session,
                                                      timeout: remaining, maximumBytes: 65_536)
                let endpoint = try ConferenceEndpointResolver.endpoint(in: data, response: response,
                                                                       origin: target.originURL, serviceName: serviceName)
                return .guest(endpoint: endpoint)
            } catch {
                continue
            }
        }
        return nil
    }

    private static func probeTrueConf(_ target: TrueConfTarget?, allowAuthenticated: Bool,
                                      session: URLSession, timeout: TimeInterval) async -> MeetingEngineEvidence? {
        guard let target else { return nil }
        do {
            let (data, response) = try await load(target.descriptionURL, session: session,
                                                timeout: timeout, maximumBytes: 65_536)
            return response.statusCode == 200 && target.supportsBrowser(in: data, allowAuthenticated: allowAuthenticated) ? .trueconf : nil
        } catch { return nil }
    }

    private struct CommunityDescription: Decodable {
        let id: String
        let title: String
        let community: String
        let description: String
        let engine: String
        let joinProtocol: String
        enum CodingKeys: String, CodingKey {
            case id, title, community, description, engine
            case joinProtocol = "join_protocol"
        }
    }

    private static func probeCommunity(_ target: JamTarget?, session: URLSession,
                                       timeout: TimeInterval) async -> MeetingEngineEvidence? {
        guard let target else { return nil }
        var components = URLComponents(url: target.originURL, resolvingAgainstBaseURL: false)!
        components.path = "/api/jams/\(target.jamID)"
        do {
            let (data, response) = try await load(components.url!, session: session,
                                                timeout: timeout, maximumBytes: 16_384)
            guard response.statusCode == 200,
                  let metadata = try? JSONDecoder().decode(CommunityDescription.self, from: data),
                  metadata.id == target.jamID, metadata.engine == "livekit",
                  metadata.joinProtocol == "rocknroll-v1",
                  !metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  metadata.title.utf8.count <= 1_024 else { return nil }
            return .community
        } catch { return nil }
    }

    private static let jitsiMIMETypes: Set<String> = [
        "application/javascript",
        "text/javascript",
        "application/x-javascript",
        "text/plain"
    ]

    private static func probeJitsi(_ target: JitsiTarget?, session: URLSession,
                                   timeout: TimeInterval) async -> MeetingEngineEvidence? {
        guard let target else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        for candidate in target.configCandidateURLs {
            guard !Task.isCancelled else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else { return nil }
            let baseURL = candidate.deletingLastPathComponent()
            do {
                let (data, response) = try await load(
                    candidate,
                    session: session,
                    timeout: remaining,
                    maximumBytes: 262_144,
                    acceptHeader: "application/javascript, text/javascript, */*;q=0.1",
                    allowedMIMETypes: jitsiMIMETypes
                )
                guard response.statusCode == 200,
                      JitsiServerConfig.parse(configJS: data, baseURL: baseURL) != nil else {
                    continue
                }
                return .jitsi
            } catch {
                continue
            }
        }
        return nil
    }

    private static func load(_ url: URL, session: URLSession, timeout: TimeInterval,
                             maximumBytes: Int,
                             acceptHeader: String = "application/json",
                             allowedMIMETypes: Set<String> = ["application/json"]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask { try await BoundedHTTP.load(request, session: session, maximumBytes: maximumBytes) }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            let mime = result.1.mimeType?.lowercased() ?? ""
            guard allowedMIMETypes.contains(mime) else {
                throw EndpointDiscoveryError.invalidDiscovery
            }
            return result
        }
    }
}
