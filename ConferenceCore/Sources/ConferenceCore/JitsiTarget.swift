import Foundation

/// Jitsi Meet invitation target. Any HTTPS origin (at root `/<room>` or subpath
/// `/<prefix>/<room>`) can host Jitsi; protocol identity is verified from `config.js`.
public struct JitsiTarget: Equatable, Sendable {
    public let invitationURL: URL
    public let originURL: URL
    public let basePath: String
    public let roomID: String
    public let jwt: String?
    public let invitationPassword: String?

    public var mucRoomName: String { roomID.lowercased() }

    public var configBaseURL: URL {
        var components = URLComponents(url: originURL, resolvingAgainstBaseURL: false)!
        components.path = basePath
        return components.url!
    }

    public var configCandidateURLs: [URL] {
        var urls: [URL] = []
        if !basePath.isEmpty {
            var sub = URLComponents(url: originURL, resolvingAgainstBaseURL: false)!
            sub.path = basePath + "/config.js"
            if let u = sub.url { urls.append(u) }
        }
        var root = URLComponents(url: originURL, resolvingAgainstBaseURL: false)!
        root.path = "/config.js"
        if let u = root.url, !urls.contains(u) { urls.append(u) }
        return urls
    }

    public static func parse(_ text: String) throws -> Self {
        let target = try JoinTarget.parse(text)
        guard let components = URLComponents(url: target.invitationURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil else {
            throw JoinDestinationError.invalidLink
        }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let room = segments.last,
              isValidPathSegment(room) else {
            throw JoinDestinationError.invalidLink
        }
        for prefixSegment in segments.dropLast() {
            guard isValidPathSegment(prefixSegment) else {
                throw JoinDestinationError.invalidLink
            }
        }
        let basePath = segments.count > 1 ? "/" + segments.dropLast().joined(separator: "/") : ""
        let queryItems = components.queryItems ?? []
        let jwt = queryItems.first(where: { $0.name == "jwt" })?.value.flatMap { $0.isEmpty ? nil : $0 }
        let password = ["password", "psw"].lazy
            .compactMap { key in queryItems.first(where: { $0.name == key })?.value }
            .first(where: { !$0.isEmpty })

        return Self(
            invitationURL: target.invitationURL,
            originURL: target.originURL,
            basePath: basePath,
            roomID: room,
            jwt: jwt,
            invitationPassword: password
        )
    }

    private static func isValidPathSegment(_ segment: String) -> Bool {
        !segment.isEmpty &&
        segment != "." &&
        segment != ".." &&
        segment.utf8.count <= 256 &&
        !segment.contains("/") &&
        !segment.contains("\\") &&
        !segment.contains("%") &&
        !segment.contains("#") &&
        !segment.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

/// Parsed Jitsi Meet `config.js` server discovery metadata (pure Swift, no JS evaluation).
public struct JitsiServerConfig: Equatable, Sendable {
    public let configBaseURL: URL
    public let domain: String
    public let anonymousDomain: String?
    public let mucDomain: String
    public let focusDomain: String
    public let boshURL: URL?
    public let websocketURL: URL?
    public let preferBosh: Bool
    public let conferenceRequestURL: URL?
    public let stunServers: [String]
    public let sourceNameSignaling: Bool
    public let preferSctp: Bool

    public init(
        configBaseURL: URL,
        domain: String,
        anonymousDomain: String? = nil,
        mucDomain: String,
        focusDomain: String,
        boshURL: URL? = nil,
        websocketURL: URL? = nil,
        preferBosh: Bool = false,
        conferenceRequestURL: URL? = nil,
        stunServers: [String] = [],
        sourceNameSignaling: Bool = true,
        preferSctp: Bool = false
    ) {
        self.configBaseURL = configBaseURL
        self.domain = domain
        self.anonymousDomain = anonymousDomain
        self.mucDomain = mucDomain
        self.focusDomain = focusDomain
        self.boshURL = boshURL
        self.websocketURL = websocketURL
        self.preferBosh = preferBosh
        self.conferenceRequestURL = conferenceRequestURL
        self.stunServers = stunServers
        self.sourceNameSignaling = sourceNameSignaling
        self.preferSctp = preferSctp
    }

    public static func parse(configJS: Data, baseURL: URL, subdirHint: String? = nil) -> JitsiServerConfig? {
        guard configJS.count <= 524_288,
              let raw = String(data: configJS, encoding: .utf8) ?? String(data: configJS, encoding: .isoLatin1),
              !raw.isEmpty else {
            return nil
        }

        let stripped = stripCommentsPreservingStrings(raw)
        let parsedSubdir = extractVarString("subdir", in: stripped).map { $0.hasPrefix("<!--") ? "" : $0 }
        let parsedSubdomain = extractVarString("subdomain", in: stripped).map { $0.hasPrefix("<!--") ? "" : $0 }
        let effectiveSubdir: String
        if let subdirHint {
            effectiveSubdir = subdirHint
        } else if let parsedSubdir {
            effectiveSubdir = parsedSubdir
        } else {
            effectiveSubdir = ""
        }

        let vars: [String: String] = [
            "subdir": effectiveSubdir,
            "subdomain": parsedSubdomain ?? ""
        ]

        let configBody = extractConfigObjectBody(in: stripped) ?? ""
        let hostsBody = extractAssignedObject("config.hosts", in: stripped)
            ?? extractSubObject(named: "hosts", in: configBody)
            ?? ""

        let domain = (extractAssignedString("config.hosts.domain", in: stripped, vars: vars)
            ?? extractStringProperty("domain", in: hostsBody, vars: vars)).flatMap(validDomain)
        let mucDomain = (extractAssignedString("config.hosts.muc", in: stripped, vars: vars)
            ?? extractStringProperty("muc", in: hostsBody, vars: vars)).flatMap(validDomain)
        guard let domain, let mucDomain else {
            return nil
        }
        let anonymousDomain = (extractAssignedString("config.hosts.anonymousdomain", in: stripped, vars: vars)
            ?? extractStringProperty("anonymousdomain", in: hostsBody, vars: vars)).flatMap(validDomain)
        let focusDomain = (extractAssignedString("config.hosts.focus", in: stripped, vars: vars)
            ?? extractStringProperty("focus", in: hostsBody, vars: vars)).flatMap(validDomain) ?? "focus.\(domain)"

        let rawBosh = extractAssignedString("config.bosh", in: stripped, vars: vars)
            ?? extractStringProperty("bosh", in: configBody, vars: vars)
        let rawWS = extractAssignedString("config.websocket", in: stripped, vars: vars)
            ?? extractStringProperty("websocket", in: configBody, vars: vars)
        let rawConfReq = extractAssignedString("config.conferenceRequestUrl", in: stripped, vars: vars)
            ?? extractStringProperty("conferenceRequestUrl", in: configBody, vars: vars)

        let boshURL = rawBosh.flatMap { resolveEndpointURL($0, baseURL: baseURL, defaultScheme: "https", allowedSchemes: ["https"]) }
        let websocketURL = rawWS.flatMap { resolveEndpointURL($0, baseURL: baseURL, defaultScheme: "wss", allowedSchemes: ["wss"]) }
        guard boshURL != nil || websocketURL != nil else {
            return nil
        }
        let conferenceRequestURL = rawConfReq.flatMap { resolveEndpointURL($0, baseURL: baseURL, defaultScheme: "https", allowedSchemes: ["https"]) }

        let preferBosh = extractAssignedBool("config.preferBosh", in: stripped)
            ?? extractBoolProperty("preferBosh", in: configBody)
            ?? false

        let bridgeBody = extractAssignedObject("config.bridgeChannel", in: stripped)
            ?? extractSubObject(named: "bridgeChannel", in: configBody)
            ?? ""
        let preferSctp = extractAssignedBool("config.bridgeChannel.preferSctp", in: stripped)
            ?? extractBoolProperty("preferSctp", in: bridgeBody)
            ?? false

        let flagsBody = extractAssignedObject("config.flags", in: stripped)
            ?? extractSubObject(named: "flags", in: configBody)
            ?? ""
        let sourceNameSignaling = extractAssignedBool("config.flags.sourceNameSignaling", in: stripped)
            ?? extractBoolProperty("sourceNameSignaling", in: flagsBody)
            ?? true

        let p2pBody = extractAssignedObject("config.p2p", in: stripped)
            ?? extractSubObject(named: "p2p", in: configBody)
            ?? ""
        let stunServers = extractStunServers(in: p2pBody, vars: vars)

        return JitsiServerConfig(
            configBaseURL: baseURL,
            domain: domain,
            anonymousDomain: anonymousDomain,
            mucDomain: mucDomain,
            focusDomain: focusDomain,
            boshURL: boshURL,
            websocketURL: websocketURL,
            preferBosh: preferBosh,
            conferenceRequestURL: conferenceRequestURL,
            stunServers: stunServers,
            sourceNameSignaling: sourceNameSignaling,
            preferSctp: preferSctp
        )
    }

    // MARK: - Pure Swift config.js scanner

    private static func stripCommentsPreservingStrings(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        var quote: Character? = nil
        var escaped = false

        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == q {
                    quote = nil
                }
                i += 1
                continue
            }

            if c == "'" || c == "\"" {
                quote = c
                out.append(c)
                i += 1
                continue
            }

            if c == "/" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                        i += 1
                    }
                    continue
                } else if next == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                        i += 1
                    }
                    i = min(i + 2, chars.count)
                    out.append(" ")
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func extractConfigObjectBody(in text: String) -> String? {
        let patterns = [
            #"(?:var|let|const)\s+config\s*=\s*\{"#,
            #"\bconfig\s*=\s*\{"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let braceRange = Range(match.range, in: text),
                  let openIdx = text[braceRange].lastIndex(of: "{") else {
                continue
            }
            if let body = extractBalancedBraces(in: text, startingAt: openIdx) {
                return body
            }
        }
        return nil
    }

    private static func extractSubObject(named name: String, in text: String) -> String? {
        let pattern = "(?:^|[,{\\s])" + NSRegularExpression.escapedPattern(for: name) + "\\s*:\\s*\\{"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text),
              let openIdx = text[range].lastIndex(of: "{") else {
            return nil
        }
        return extractBalancedBraces(in: text, startingAt: openIdx)
    }

    private static func extractAssignedObject(_ lhs: String, in text: String) -> String? {
        let pattern = "(?:^|[;\\s])" + NSRegularExpression.escapedPattern(for: lhs) + "\\s*=\\s*\\{"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range, in: text),
              let openIdx = text[range].lastIndex(of: "{") else {
            return nil
        }
        return extractBalancedBraces(in: text, startingAt: openIdx)
    }

    private static func extractVarString(_ name: String, in text: String) -> String? {
        let pattern = "(?:^|[;\\s])(?:var|let|const)\\s+" + NSRegularExpression.escapedPattern(for: name) + "\\s*=\\s*"
        return extractExpressionValue(pattern: pattern, in: text, vars: [:])
    }

    private static func extractBalancedBraces(in text: String, startingAt openIndex: String.Index) -> String? {
        var idx = openIndex
        var depth = 0
        var quote: Character? = nil
        var escaped = false

        while idx < text.endIndex {
            let c = text[idx]
            if let q = quote {
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == q {
                    quote = nil
                }
            } else {
                if c == "'" || c == "\"" {
                    quote = c
                } else if c == "{" {
                    depth += 1
                } else if c == "}" {
                    depth -= 1
                    if depth == 0 {
                        let innerStart = text.index(after: openIndex)
                        return String(text[innerStart..<idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func extractStringProperty(_ key: String, in text: String, vars: [String: String]) -> String? {
        let pattern = "(?:^|[,{\\s])" + NSRegularExpression.escapedPattern(for: key) + "\\s*:\\s*"
        return extractExpressionValue(pattern: pattern, in: text, vars: vars)
    }

    private static func extractAssignedString(_ lhs: String, in text: String, vars: [String: String]) -> String? {
        let pattern = "(?:^|[;\\s])" + NSRegularExpression.escapedPattern(for: lhs) + "\\s*=\\s*"
        return extractExpressionValue(pattern: pattern, in: text, vars: vars)
    }

    private static func extractExpressionValue(pattern: String, in text: String, vars: [String: String]) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let match = matches.last,
              let range = Range(match.range, in: text) else {
            return nil
        }
        let tail = text[range.upperBound...]
        return evaluateStringExpression(tail, vars: vars)
    }

    private static func evaluateStringExpression(_ slice: Substring, vars: [String: String]) -> String? {
        var idx = slice.startIndex
        var result = ""
        var parsedAny = false

        while idx < slice.endIndex {
            while idx < slice.endIndex && slice[idx].isWhitespace {
                idx = slice.index(after: idx)
            }
            guard idx < slice.endIndex else { break }
            let ch = slice[idx]
            if ch == "'" || ch == "\"" {
                let quote = ch
                idx = slice.index(after: idx)
                var escaped = false
                var part = ""
                while idx < slice.endIndex {
                    let c = slice[idx]
                    idx = slice.index(after: idx)
                    if escaped {
                        part.append(c)
                        escaped = false
                    } else if c == "\\" {
                        escaped = true
                    } else if c == quote {
                        break
                    } else {
                        part.append(c)
                    }
                }
                result += part
                parsedAny = true
            } else if ch.isLetter || ch == "_" {
                let start = idx
                while idx < slice.endIndex && (slice[idx].isLetter || slice[idx].isNumber || slice[idx] == "_") {
                    idx = slice.index(after: idx)
                }
                let ident = String(slice[start..<idx])
                if let replacement = vars[ident] {
                    result += replacement
                    parsedAny = true
                } else {
                    return nil
                }
            } else {
                return parsedAny ? result : nil
            }

            while idx < slice.endIndex && slice[idx].isWhitespace {
                idx = slice.index(after: idx)
            }
            if idx < slice.endIndex && slice[idx] == "+" {
                idx = slice.index(after: idx)
                continue
            }
            break
        }
        return parsedAny ? result : nil
    }

    private static func extractBoolProperty(_ key: String, in text: String) -> Bool? {
        let pattern = "(?:^|[,{\\s])" + NSRegularExpression.escapedPattern(for: key) + "\\s*:\\s*(true|false)\\b"
        return extractBoolMatch(pattern: pattern, in: text)
    }

    private static func extractAssignedBool(_ lhs: String, in text: String) -> Bool? {
        let pattern = "(?:^|[;\\s])" + NSRegularExpression.escapedPattern(for: lhs) + "\\s*=\\s*(true|false)\\b"
        return extractBoolMatch(pattern: pattern, in: text)
    }

    private static func extractBoolMatch(pattern: String, in text: String) -> Bool? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return text[range] == "true"
    }

    private static func extractStunServers(in p2pBody: String, vars: [String: String]) -> [String] {
        guard !p2pBody.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"urls\s*:\s*"#) else {
            return []
        }
        var results: [String] = []
        for match in regex.matches(in: p2pBody, range: NSRange(p2pBody.startIndex..., in: p2pBody)) {
            guard let range = Range(match.range, in: p2pBody),
                  let value = evaluateStringExpression(p2pBody[range.upperBound...], vars: vars) else {
                continue
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("stun:") || trimmed.hasPrefix("stuns:") || trimmed.hasPrefix("turn:") || trimmed.hasPrefix("turns:")),
               !results.contains(trimmed) {
                results.append(trimmed)
            }
        }
        return results
    }

    private static func validDomain(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.utf8.count <= 253,
              trimmed.contains("."),
              !trimmed.contains(where: { $0.isWhitespace || "/?#@:\\".contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func resolveEndpointURL(
        _ raw: String,
        baseURL: URL,
        defaultScheme: String,
        allowedSchemes: Set<String>
    ) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2048 else { return nil }

        let candidateString: String
        if trimmed.hasPrefix("//") {
            candidateString = "\(defaultScheme):\(trimmed)"
        } else if trimmed.hasPrefix("/") {
            var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
            comps.scheme = defaultScheme
            comps.path = trimmed
            comps.query = nil
            comps.fragment = nil
            candidateString = comps.string ?? trimmed
        } else if !trimmed.contains("://") {
            var baseComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
            baseComps.scheme = defaultScheme
            let prefix = baseComps.path.hasSuffix("/") ? baseComps.path : baseComps.path + "/"
            baseComps.path = prefix + trimmed
            baseComps.query = nil
            baseComps.fragment = nil
            candidateString = baseComps.string ?? trimmed
        } else {
            candidateString = trimmed
        }

        guard let comps = URLComponents(string: candidateString),
              let scheme = comps.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil else {
            return nil
        }
        return comps.url
    }
}
