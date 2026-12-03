import Foundation

/// Keeps identity and order independent of rapidly changing media state.
struct ParticipantRoster {
    private(set) var orderedIDs: [String] = []
    private(set) var participants: [String: ParticipantStatus] = [:]
    var query = ""

    mutating func update(_ statuses: [ParticipantStatus]) {
        var incoming: [String: ParticipantStatus] = [:]
        var incomingIDs: [String] = []
        for status in statuses {
            if incoming[status.id] == nil { incomingIDs.append(status.id) }
            incoming[status.id] = status
        }
        let retained = orderedIDs.filter { incoming[$0] != nil }
        let existing = Set(retained)
        orderedIDs = retained + incomingIDs.filter { !existing.contains($0) }
        participants = incoming
    }

    var visibleIDs: [String] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map { Self.folded(String($0)) }
        return orderedIDs.filter { id in
            guard let participant = participants[id] else { return false }
            let name = Self.folded(participant.name)
            return tokens.allSatisfy(name.contains)
        }
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}

extension ParticipantStatus {
    var displayName: String { name + (isLocal ? L(" (you)") : "") }
    var speaking: Bool { ParticipantAudioState(microphoneOn: microphoneOn, speaking: isSpeaking).speaking }
    var mediaDescription: String {
        L("Mic %@ · Video %@", microphoneOn ? L("on") : L("off"), cameraOn ? L("on") : L("off")) +
            (screenShareOn ? L(" · Sharing screen") : "")
    }
    var initials: String {
        name.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    func volumeAnnotation(_ volume: Double?) -> String? {
        guard !isLocal, let volume, volume != 1 else { return nil }
        return volume == 0 ? L("Muted for you") : L("%@ for you", volume.formatted(.percent.precision(.fractionLength(0))))
    }
}
