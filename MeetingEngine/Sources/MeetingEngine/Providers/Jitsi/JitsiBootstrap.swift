import ConferenceCore
import Foundation

public enum JitsiError: LocalizedError, Equatable {
    case invalidResponse
    case unavailable
    case authRequired
    case passwordRequired
    case lobbyDenied
    case ended
    case disconnected
    case timedOut

    public var isRetryable: Bool {
        self == .disconnected || self == .timedOut
    }

    public var errorDescription: String? {
        switch self {
        case .authRequired:
            return L("This meeting requires signing in on its website or waiting for a moderator.")
        case .passwordRequired:
            return L("This meeting requires a room password.")
        case .lobbyDenied:
            return L("Access to this meeting was declined by the host.")
        case .unavailable:
            return L("Could not reach the Jitsi meeting configuration.")
        case .ended:
            return L("This meeting has ended.")
        case .timedOut:
            return L("The meeting connection timed out. Check your network and try again.")
        case .invalidResponse, .disconnected:
            return L("Could not connect to the meeting. Check the invitation and your network.")
        }
    }
}

public struct JitsiBootstrap: Equatable, Sendable {
    public let target: JitsiTarget
    public let config: JitsiServerConfig
    public let endpointID: String
    public let xmppDomain: String
    public let authUsername: String?
    public let authPassword: String?
    public let mucRoomJID: String
    public let focusJID: String
    public let displayName: String

    public init(
        target: JitsiTarget,
        config: JitsiServerConfig,
        endpointID: String,
        xmppDomain: String,
        authUsername: String? = nil,
        authPassword: String? = nil,
        displayName: String
    ) {
        self.target = target
        self.config = config
        self.endpointID = endpointID
        self.xmppDomain = xmppDomain
        self.authUsername = authUsername
        self.authPassword = authPassword
        self.mucRoomJID = "\(target.mucRoomName)@\(config.mucDomain)"
        self.focusJID = "\(config.focusDomain)"
        self.displayName = displayName
    }

    public static func makeEndpointID() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return String(hex.prefix(8))
    }

    public static func load(
        _ target: JitsiTarget,
        name: String,
        session: URLSession,
        credentials: ResolvedSiteCredentials? = nil,
        savedPassword: String? = nil
    ) async throws -> JitsiBootstrap {
        var resolvedConfig: JitsiServerConfig?
        for candidate in target.configCandidateURLs {
            var request = URLRequest(url: candidate, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("application/javascript, text/javascript, */*;q=0.1", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            if let credentials {
                for (headerName, value) in credentials.httpHeaders(for: candidate, engine: .jitsi) {
                    request.setValue(value, forHTTPHeaderField: headerName)
                }
            }
            guard let (data, response) = try? await BoundedHTTP.load(request, session: session, maximumBytes: 262_144),
                  response.statusCode == 200 else {
                continue
            }
            let baseURL = candidate.deletingLastPathComponent()
            if let parsed = JitsiServerConfig.parse(configJS: data, baseURL: baseURL) {
                resolvedConfig = parsed
                break
            }
        }
        guard let config = resolvedConfig else {
            throw JitsiError.unavailable
        }

        let cleanUser = credentials?.account.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPasswordAuth = (cleanUser?.isEmpty == false) && (savedPassword?.isEmpty == false)
        let xmppDomain: String
        if hasPasswordAuth || target.jwt != nil {
            xmppDomain = config.domain
        } else {
            xmppDomain = config.anonymousDomain ?? config.domain
        }

        return JitsiBootstrap(
            target: target,
            config: config,
            endpointID: makeEndpointID(),
            xmppDomain: xmppDomain,
            authUsername: hasPasswordAuth ? cleanUser : nil,
            authPassword: hasPasswordAuth ? savedPassword : nil,
            displayName: name
        )
    }
}
