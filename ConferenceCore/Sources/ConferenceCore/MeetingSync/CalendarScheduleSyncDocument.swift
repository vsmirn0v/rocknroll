import Foundation

public struct CalendarScheduleSyncDocument: Codable, Equatable, Sendable {
    public static let pastHorizon: TimeInterval = 48 * 3600
    public static let futureHorizon: TimeInterval = 14 * 86_400
    public static let maxProjectedUpcoming = 250

    private struct LocalOccurrenceRecord: Codable, Equatable, Sendable {
        var canonicalKey: String
        var calendarID: String
    }

    public let device: String
    public private(set) var counter: Int64 = 0
    public private(set) var occurrences: [String: SyncedCalendarOccurrence] = [:]
    private var lastLocalInvitations: [String: URL] = [:]
    private var lastLocalOccurrences: [String: LocalOccurrenceRecord] = [:]
    private var acknowledgedDeletionVersions: [String: SyncVersion] = [:]

    private enum CodingKeys: String, CodingKey {
        case device, counter, occurrences, lastLocalInvitations, lastLocalOccurrences, acknowledgedDeletionVersions
    }

    public init(device: String = UUID().uuidString) {
        self.device = device
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try c.decode(String.self, forKey: .device)
        counter = try c.decodeIfPresent(Int64.self, forKey: .counter) ?? 0
        occurrences = try c.decodeIfPresent([String: SyncedCalendarOccurrence].self, forKey: .occurrences) ?? [:]
        lastLocalInvitations = try c.decodeIfPresent([String: URL].self, forKey: .lastLocalInvitations) ?? [:]
        lastLocalOccurrences = try c.decodeIfPresent([String: LocalOccurrenceRecord].self, forKey: .lastLocalOccurrences) ?? [:]
        acknowledgedDeletionVersions = try c.decodeIfPresent([String: SyncVersion].self, forKey: .acknowledgedDeletionVersions) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(device, forKey: .device)
        try c.encode(counter, forKey: .counter)
        try c.encode(occurrences, forKey: .occurrences)
        if !lastLocalInvitations.isEmpty {
            try c.encode(lastLocalInvitations, forKey: .lastLocalInvitations)
        }
        if !lastLocalOccurrences.isEmpty {
            try c.encode(lastLocalOccurrences, forKey: .lastLocalOccurrences)
        }
        if !acknowledgedDeletionVersions.isEmpty {
            try c.encode(acknowledgedDeletionVersions, forKey: .acknowledgedDeletionVersions)
        }
    }

    public mutating func nextVersion() -> SyncVersion {
        counter += 1
        return SyncVersion(counter: counter, device: device)
    }

    public mutating func updateLocalMeetings(
        _ localMeetings: [CalendarMeeting],
        bindings: [String: URL],
        suppressed: [String: Date],
        reminderStates: [String: (override: ReminderOverride?, skipped: Bool, snooze: Date?, snoozeScope: ReminderDeliveryScope?, attended: Bool)],
        activeCalendarIDs: Set<String>? = nil,
        now: Date = Date()
    ) {
        let lower = now.addingTimeInterval(-Self.pastHorizon)
        let upper = now.addingTimeInterval(Self.futureHorizon)
        let allInWindow = localMeetings
            .filter { !$0.isRemoteSynced && $0.end >= lower && $0.start <= upper }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        let eligible = Array(allInWindow.prefix(Self.maxProjectedUpcoming))
        let capCutoffStart: Date? = allInWindow.count > Self.maxProjectedUpcoming ? eligible.last?.start : nil

        let localDevice = device
        let ackedVersions = acknowledgedDeletionVersions
        var activeFingerprintsBySlot: [CalendarOccurrenceSemanticFingerprint.SlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
        var nonDeletedBySlot: [CalendarOccurrenceSemanticFingerprint.SlotKey: [(key: String, occ: SyncedCalendarOccurrence, fp: CalendarOccurrenceSemanticFingerprint)]] = [:]
        var remoteTombstonesBySlot: [CalendarOccurrenceSemanticFingerprint.SlotKey: [(occ: SyncedCalendarOccurrence, fp: CalendarOccurrenceSemanticFingerprint)]] = [:]
        for occ in occurrences.values {
            let fp = occ.semanticFingerprint
            let slot = fp.slotKey
            if !occ.isDeleted.value {
                nonDeletedBySlot[slot, default: []].append((occ.occurrenceKey, occ, fp))
                if !occ.sourceDevices.isEmpty {
                    activeFingerprintsBySlot[slot, default: []].append(fp)
                }
            } else if occ.isDeleted.version.device != localDevice &&
                ackedVersions[occ.occurrenceKey] != occ.isDeleted.version {
                remoteTombstonesBySlot[slot, default: []].append((occ, fp))
            }
        }

        var seenKeys: Set<String> = []
        var seenLocalKeys: Set<String> = []
        var suppressedTombstoneKeys: Set<String> = []
        for meeting in eligible {
            let fp = meeting.semanticFingerprint
            let slot = fp.slotKey
            let localKey = meeting.occurrenceSyncKey
            seenLocalKeys.insert(localKey)

            if activeFingerprintsBySlot[slot]?.contains(where: { $0.matches(fp) }) != true {
                func isUnacknowledgedRemoteTombstone(_ occ: SyncedCalendarOccurrence) -> Bool {
                    occ.isDeleted.value &&
                        occ.isDeleted.version.device != localDevice &&
                        occ.semanticFingerprint.matches(fp) &&
                        ackedVersions[occ.occurrenceKey] != occ.isDeleted.version
                }
                let remoteTombstone: SyncedCalendarOccurrence? = {
                    if let mapped = lastLocalOccurrences[localKey].flatMap({ occurrences[$0.canonicalKey] }),
                       isUnacknowledgedRemoteTombstone(mapped) {
                        return mapped
                    }
                    if let direct = occurrences[localKey],
                       isUnacknowledgedRemoteTombstone(direct) {
                        return direct
                    }
                    return (remoteTombstonesBySlot[slot] ?? [])
                        .filter { $0.fp.matches(fp) }
                        .map(\.occ)
                        .max { ($0.isDeleted.version, $0.occurrenceKey) < ($1.isDeleted.version, $1.occurrenceKey) }
                }()
                if let dead = remoteTombstone {
                    suppressedTombstoneKeys.insert(dead.occurrenceKey)
                    lastLocalOccurrences[localKey] = LocalOccurrenceRecord(
                        canonicalKey: dead.occurrenceKey,
                        calendarID: meeting.calendarID
                    )
                    continue
                }
            }
            let slotNonDeleted = nonDeletedBySlot[slot] ?? []
            var candidates = slotNonDeleted
                .filter { $0.fp.matches(fp) }
                .map(\.key)
            if candidates.isEmpty, (occurrences[localKey] == nil || occurrences[localKey]?.isDeleted.value == true) {
                let slotMatches = slotNonDeleted.filter {
                    !seenKeys.contains($0.key) &&
                        $0.occ.sourceDevices[device] != nil &&
                        $0.fp.matchesScheduleSlot(fp)
                }
                if slotMatches.count == 1, let matched = slotMatches.first {
                    candidates.append(matched.key)
                }
            }
            if !candidates.contains(localKey) {
                candidates.append(localKey)
            }
            let key = candidates.min() ?? localKey
            seenKeys.insert(key)

            let rawExisting = occurrences[key]
            var existing = rawExisting
            var migratedDuplicate = false
            for dupKey in candidates where dupKey != key {
                if let dup = occurrences[dupKey], !dup.isDeleted.value {
                    existing = existing?.coalescingSemanticDuplicate(dup) ?? dup
                    migratedDuplicate = true
                }
            }
            if existing == rawExisting {
                // Keep exact uncoalesced record reference unless a distinct duplicate contributed new info
                migratedDuplicate = false
            }

            let boundURL = bindings[meeting.id] ?? bindings[meeting.seriesID]
            let reminder = reminderStates[localKey]
            let isSuppressed = suppressed[meeting.id] != nil || (reminder?.skipped ?? false)

            let localInvitation = boundURL ?? meeting.invitation
            let localResolved = localInvitation != nil && meeting.engine != nil && !meeting.requiresChoice
            let previousLocalInvitation = lastLocalInvitations[key] ?? (localKey != key ? lastLocalInvitations[localKey] : nil)
            if let localInvitation, localResolved || boundURL != nil {
                lastLocalInvitations[key] = localInvitation
            }
            if localKey != key {
                lastLocalInvitations.removeValue(forKey: localKey)
            }
            let localEndpoint = MeetingRoomIdentity.normalizedEndpoint(meeting.endpoint)
            let hasOtherDevice = existing?.sourceDevices.keys.contains(where: { $0 != device }) ?? false

            let resolvedSeriesKey: String
            let resolvedTitle: String
            let resolvedCalendarTitle: String
            let resolvedStart: Date
            let resolvedEnd: Date
            let resolvedAllDay: Bool
            let resolvedTentative: Bool
            let resolvedLinks: [URL]
            let resolvedInvitation: URL?
            let resolvedEngine: MeetingEngineKind?
            let resolvedEndpoint: String?
            let resolvedRequiresChoice: Bool
            let resolvedInvitationVersion: SyncVersion?
            var metadataChanged = false

            if let existing, hasOtherDevice {
                resolvedSeriesKey = existing.seriesKey
                resolvedCalendarTitle = existing.calendarTitle.isEmpty ? meeting.calendarTitle : existing.calendarTitle

                let titleChanged = meeting.title != existing.title
                let timingChanged = existing.allDay != meeting.allDay
                    || existing.tentative != meeting.tentative
                    || abs(meeting.start.timeIntervalSince(existing.start)) >= 1
                    || abs(meeting.end.timeIntervalSince(existing.end)) >= 1
                resolvedTitle = meeting.title
                resolvedStart = timingChanged ? meeting.start : existing.start
                resolvedEnd = timingChanged ? meeting.end : existing.end
                resolvedAllDay = meeting.allDay
                resolvedTentative = meeting.tentative

                let existingResolved = existing.invitation != nil && existing.engine != nil && !existing.requiresChoice
                let localChangedFromPrevious = previousLocalInvitation != nil && localInvitation != previousLocalInvitation
                let legacyUpgradeChange = previousLocalInvitation == nil && existing.invitationVersion == nil && localResolved && localInvitation != existing.invitation
                let shouldAdoptLocalInvitation = boundURL != nil
                    || (!existingResolved && localResolved)
                    || (existing.invitation == nil && localInvitation != nil)
                    || (localResolved && (localChangedFromPrevious || legacyUpgradeChange))

                if shouldAdoptLocalInvitation {
                    resolvedInvitation = localInvitation ?? existing.invitation
                    resolvedEngine = meeting.engine ?? existing.engine
                    let sameRoom = resolvedInvitation.flatMap { MeetingRoomIdentity($0, engine: resolvedEngine) }
                        == existing.invitation.flatMap { MeetingRoomIdentity($0, engine: existing.engine) }
                    resolvedEndpoint = localEndpoint ?? (sameRoom ? existing.endpoint : nil)
                    resolvedRequiresChoice = (boundURL != nil || localResolved) ? false : meeting.requiresChoice
                    if sameRoom {
                        var mergedLinks = existing.links
                        var seenLinks = Set(existing.links)
                        for url in meeting.links where seenLinks.insert(url).inserted {
                            mergedLinks.append(url)
                        }
                        resolvedLinks = mergedLinks
                    } else {
                        resolvedLinks = meeting.links.isEmpty ? (resolvedInvitation.map { [$0] } ?? []) : meeting.links
                    }
                } else {
                    resolvedInvitation = existing.invitation
                    resolvedEngine = existing.engine
                    resolvedEndpoint = existing.endpoint ?? (existing.invitation == localInvitation ? localEndpoint : nil)
                    resolvedRequiresChoice = existing.requiresChoice
                    if existingResolved && localInvitation != nil && localInvitation != existing.invitation {
                        resolvedLinks = existing.links
                    } else {
                        var mergedLinks = existing.links
                        var seenLinks = Set(existing.links)
                        for url in meeting.links where seenLinks.insert(url).inserted {
                            mergedLinks.append(url)
                        }
                        resolvedLinks = mergedLinks
                    }
                }

                let invitationChanged = resolvedInvitation != existing.invitation
                    || resolvedEngine != existing.engine
                    || resolvedEndpoint != existing.endpoint
                    || resolvedRequiresChoice != existing.requiresChoice
                resolvedInvitationVersion = (shouldAdoptLocalInvitation && invitationChanged) ? nextVersion() : existing.invitationVersion

                metadataChanged = titleChanged
                    || timingChanged
                    || resolvedCalendarTitle != existing.calendarTitle
                    || resolvedLinks != existing.links
                    || invitationChanged
                    || resolvedInvitationVersion != existing.invitationVersion
            } else {
                resolvedSeriesKey = existing?.seriesKey ?? (meeting.externalSeriesID ?? meeting.seriesID)
                resolvedTitle = meeting.title
                resolvedCalendarTitle = meeting.calendarTitle
                resolvedStart = meeting.start
                resolvedEnd = meeting.end
                resolvedAllDay = meeting.allDay
                resolvedTentative = meeting.tentative
                resolvedLinks = meeting.links
                resolvedInvitation = localInvitation
                resolvedEngine = meeting.engine
                resolvedEndpoint = localEndpoint
                resolvedRequiresChoice = meeting.requiresChoice

                if let existing {
                    let invitationChanged = resolvedInvitation != existing.invitation
                        || resolvedEngine != existing.engine
                        || resolvedEndpoint != existing.endpoint
                        || resolvedRequiresChoice != existing.requiresChoice
                    resolvedInvitationVersion = invitationChanged ? nextVersion() : existing.invitationVersion
                    metadataChanged = resolvedTitle != existing.title
                        || resolvedCalendarTitle != existing.calendarTitle
                        || abs(resolvedStart.timeIntervalSince(existing.start)) >= 1
                        || abs(resolvedEnd.timeIntervalSince(existing.end)) >= 1
                        || resolvedAllDay != existing.allDay
                        || resolvedTentative != existing.tentative
                        || resolvedLinks != existing.links
                        || invitationChanged
                        || resolvedInvitationVersion != existing.invitationVersion
                } else {
                    resolvedInvitationVersion = nil
                    metadataChanged = true
                }
            }

            var crdtChanged = false
            let nextBoundInvitation: SyncValue<URL?>?
            if let boundURL {
                let res = reusingSyncValue(Optional(boundURL), existing: existing?.boundInvitation)
                nextBoundInvitation = res.value
                crdtChanged = crdtChanged || res.changed
            } else {
                nextBoundInvitation = existing?.boundInvitation
            }

            let nextReminderOverride: SyncValue<ReminderOverride?>?
            if let override = reminder?.override {
                let res = reusingSyncValue(Optional(override), existing: existing?.reminderOverride)
                nextReminderOverride = res.value
                crdtChanged = crdtChanged || res.changed
            } else {
                nextReminderOverride = existing?.reminderOverride
            }

            let nextSkipped: SyncValue<Bool>?
            if isSuppressed {
                let res = reusingSyncValue(true, existing: existing?.skipped)
                nextSkipped = res.value
                crdtChanged = crdtChanged || res.changed
            } else {
                nextSkipped = existing?.skipped
            }

            let nextSnoozeUntil: SyncValue<Date?>?
            if let snooze = reminder?.snooze {
                let res = reusingSyncValue(Optional(snooze), existing: existing?.snoozeUntil)
                nextSnoozeUntil = res.value
                crdtChanged = crdtChanged || res.changed
            } else {
                nextSnoozeUntil = existing?.snoozeUntil
            }

            let nextSnoozeScope: SyncValue<ReminderDeliveryScope?>?
            if let scope = reminder?.snoozeScope {
                let res = reusingSyncValue(Optional(scope), existing: existing?.snoozeScope)
                nextSnoozeScope = res.value
                crdtChanged = crdtChanged || res.changed
            } else {
                nextSnoozeScope = existing?.snoozeScope
            }

            let deletedRes = reusingSyncValue(false, existing: existing?.isDeleted)
            crdtChanged = crdtChanged || deletedRes.changed

            var attended = existing?.attendedDevices ?? []
            var attendedChanged = false
            if reminder?.attended == true && !attended.contains(device) {
                attended.insert(device)
                attendedChanged = true
            }

            if meeting.originalOccurrenceStart != nil && existing?.originalOccurrenceStart != meeting.originalOccurrenceStart {
                metadataChanged = true
            }
            let missingLocalSource = existing?.sourceDevices[device] == nil
            var deviceStates = existing?.sourceDeviceStates ?? [:]
            var deviceStateChanged = false
            if missingLocalSource || deviceStates[device]?.value == false {
                deviceStates[device] = SyncValue(true, version: nextVersion())
                deviceStateChanged = true
            }
            let shouldWrite = existing == nil
                || migratedDuplicate
                || missingLocalSource
                || deviceStateChanged
                || metadataChanged
                || crdtChanged
                || attendedChanged

            lastLocalOccurrences[localKey] = LocalOccurrenceRecord(canonicalKey: key, calendarID: meeting.calendarID)
            if existing?.isDeleted.value == true {
                acknowledgedDeletionVersions.removeValue(forKey: key)
            }

            guard shouldWrite else { continue }

            var sources = existing?.sourceDevices ?? [:]
            sources[device] = now

            let updated = SyncedCalendarOccurrence(
                occurrenceKey: key,
                seriesKey: resolvedSeriesKey,
                title: resolvedTitle,
                calendarTitle: resolvedCalendarTitle,
                start: resolvedStart,
                end: resolvedEnd,
                originalOccurrenceStart: meeting.originalOccurrenceStart ?? existing?.originalOccurrenceStart,
                allDay: resolvedAllDay,
                tentative: resolvedTentative,
                links: resolvedLinks,
                invitation: resolvedInvitation,
                engine: resolvedEngine,
                endpoint: resolvedEndpoint,
                requiresChoice: resolvedRequiresChoice,
                invitationVersion: resolvedInvitationVersion,
                sourceDevices: sources,
                sourceDeviceStates: deviceStates.isEmpty ? nil : deviceStates,
                boundInvitation: nextBoundInvitation,
                reminderOverride: nextReminderOverride,
                skipped: nextSkipped,
                snoozeUntil: nextSnoozeUntil,
                snoozeScope: nextSnoozeScope,
                attendedDevices: attended,
                linkedSessionID: existing?.linkedSessionID,
                isDeleted: deletedRes.value,
                updatedAt: now
            )
            let previousSlot = rawExisting.flatMap { $0.isDeleted.value ? nil : $0.semanticFingerprint.slotKey }
            occurrences[key] = updated
            if !updated.isDeleted.value {
                let updatedFP = updated.semanticFingerprint
                let updatedSlot = updatedFP.slotKey
                if let previousSlot, previousSlot != updatedSlot {
                    nonDeletedBySlot[previousSlot]?.removeAll { $0.key == key }
                }
                var bucket = nonDeletedBySlot[updatedSlot] ?? []
                if let idx = bucket.firstIndex(where: { $0.key == key }) {
                    bucket[idx] = (key, updated, updatedFP)
                } else {
                    bucket.append((key, updated, updatedFP))
                }
                nonDeletedBySlot[updatedSlot] = bucket
            } else if let previousSlot {
                nonDeletedBySlot[previousSlot]?.removeAll { $0.key == key }
            }
        }

        if let activeCals = activeCalendarIDs, !activeCals.isEmpty {
            for (key, occ) in occurrences
            where occ.isDeleted.value &&
                occ.isDeleted.version.device != device &&
                !seenKeys.contains(key) &&
                !suppressedTombstoneKeys.contains(key) {
                if occ.end >= lower && occ.start <= upper && (capCutoffStart.map { occ.start < $0 } ?? true) {
                    acknowledgedDeletionVersions[key] = occ.isDeleted.version
                }
            }
        }

        var previousCalendarIDByCanonicalKey: [String: String] = [:]
        for (localKey, record) in lastLocalOccurrences where !seenLocalKeys.contains(localKey) {
            previousCalendarIDByCanonicalKey[record.canonicalKey] = record.calendarID
        }
        lastLocalOccurrences = lastLocalOccurrences.filter { seenLocalKeys.contains($0.key) }

        var cancelledFingerprintsBySlot: [CalendarOccurrenceSemanticFingerprint.SlotKey: [CalendarOccurrenceSemanticFingerprint]] = [:]
        for (key, var occurrence) in occurrences where !seenKeys.contains(key) && !occurrence.isDeleted.value {
            guard occurrence.sourceDevices[device] != nil else { continue }
            let inObservedWindow = occurrence.end >= lower &&
                occurrence.start <= upper &&
                (capCutoffStart.map { occurrence.start < $0 } ?? true)
            let isCancellation: Bool
            if inObservedWindow, let activeCals = activeCalendarIDs, !activeCals.isEmpty {
                isCancellation = previousCalendarIDByCanonicalKey[key].map { activeCals.contains($0) } ?? true
            } else {
                isCancellation = false
            }
            occurrence.sourceDevices.removeValue(forKey: device)
            var deviceStates = occurrence.sourceDeviceStates ?? [:]
            deviceStates[device] = SyncValue(false, version: nextVersion())
            occurrence.sourceDeviceStates = deviceStates
            if isCancellation {
                occurrence.sourceDevices = [:]
                let deletedRes = reusingSyncValue(true, existing: occurrence.isDeleted)
                occurrence.isDeleted = deletedRes.value
                let cancelledFP = occurrence.semanticFingerprint
                cancelledFingerprintsBySlot[cancelledFP.slotKey, default: []].append(cancelledFP)
            } else if occurrence.sourceDevices.isEmpty {
                let deletedRes = reusingSyncValue(true, existing: occurrence.isDeleted)
                occurrence.isDeleted = deletedRes.value
            }
            occurrence.updatedAt = now
            occurrences[key] = occurrence
            lastLocalInvitations.removeValue(forKey: key)
        }

        if !cancelledFingerprintsBySlot.isEmpty {
            for (key, var occurrence) in occurrences where !seenKeys.contains(key) && !occurrence.isDeleted.value {
                let occFP = occurrence.semanticFingerprint
                if cancelledFingerprintsBySlot[occFP.slotKey]?.contains(where: { $0.matches(occFP) }) == true {
                    occurrence.sourceDevices = [:]
                    var deviceStates = occurrence.sourceDeviceStates ?? [:]
                    deviceStates[device] = SyncValue(false, version: nextVersion())
                    occurrence.sourceDeviceStates = deviceStates
                    let deletedRes = reusingSyncValue(true, existing: occurrence.isDeleted)
                    occurrence.isDeleted = deletedRes.value
                    occurrence.updatedAt = now
                    occurrences[key] = occurrence
                    lastLocalInvitations.removeValue(forKey: key)
                }
            }
        }
    }

    private mutating func reusingSyncValue<V: Equatable>(
        _ newValue: V,
        existing: SyncValue<V>?
    ) -> (value: SyncValue<V>, changed: Bool) {
        if let existing, existing.value == newValue {
            return (existing, false)
        }
        return (SyncValue(newValue, version: nextVersion()), true)
    }

    public mutating func setOccurrenceState(
        occurrenceKey: String,
        matchingFingerprint: CalendarOccurrenceSemanticFingerprint? = nil,
        reminderOverride: ReminderOverride? = nil,
        skipped: Bool? = nil,
        snoozeUntil: Date?? = nil,
        snoozeScope: ReminderDeliveryScope?? = nil,
        attended: Bool? = nil,
        linkedSessionID: UUID? = nil,
        boundInvitation: URL? = nil,
        now: Date = Date()
    ) {
        let targetKey: String?
        if let direct = occurrences[occurrenceKey], !direct.isDeleted.value {
            targetKey = occurrenceKey
        } else if let matchingFingerprint {
            targetKey = occurrences.values
                .filter { !$0.isDeleted.value && $0.semanticFingerprint.matches(matchingFingerprint) }
                .min(by: { $0.occurrenceKey < $1.occurrenceKey })?
                .occurrenceKey ?? (occurrences[occurrenceKey] != nil ? occurrenceKey : nil)
        } else {
            targetKey = occurrences[occurrenceKey] != nil ? occurrenceKey : nil
        }
        guard let targetKey, var occurrence = occurrences[targetKey] else { return }

        var changed = false
        if let reminderOverride {
            let res = reusingSyncValue(Optional(reminderOverride), existing: occurrence.reminderOverride)
            occurrence.reminderOverride = res.value
            changed = changed || res.changed
        }
        if let skipped {
            let res = reusingSyncValue(skipped, existing: occurrence.skipped)
            occurrence.skipped = res.value
            changed = changed || res.changed
        }
        if let snoozeUntil {
            let res = reusingSyncValue(snoozeUntil, existing: occurrence.snoozeUntil)
            occurrence.snoozeUntil = res.value
            changed = changed || res.changed
        }
        if let snoozeScope {
            let res = reusingSyncValue(snoozeScope, existing: occurrence.snoozeScope)
            occurrence.snoozeScope = res.value
            changed = changed || res.changed
        }
        if attended == true && !occurrence.attendedDevices.contains(device) {
            occurrence.attendedDevices.insert(device)
            changed = true
        }
        if let linkedSessionID {
            let res = reusingSyncValue(Optional(linkedSessionID), existing: occurrence.linkedSessionID)
            occurrence.linkedSessionID = res.value
            changed = changed || res.changed
        }
        if let boundInvitation {
            let res = reusingSyncValue(Optional(boundInvitation), existing: occurrence.boundInvitation)
            occurrence.boundInvitation = res.value
            if occurrence.invitation != boundInvitation {
                occurrence.invitation = boundInvitation
                occurrence.invitationVersion = nextVersion()
                changed = true
            }
            changed = changed || res.changed
        }
        guard changed else { return }
        occurrence.updatedAt = now
        occurrences[targetKey] = occurrence
    }

    @discardableResult
    public mutating func merge(_ records: [MeetingScheduleSyncRecord]) -> Bool {
        var changed = false
        for record in records {
            counter = max(counter, record.maximumSyncCounter)
            switch record {
            case .occurrence(let incoming):
                let merged = occurrences[incoming.occurrenceKey]?.merging(incoming) ?? incoming
                if occurrences[incoming.occurrenceKey] != merged {
                    occurrences[incoming.occurrenceKey] = merged
                    changed = true
                }
            }
        }
        return changed
    }

    /// Removes expired calendar occurrences beyond the past horizon and returns their
    /// CloudKit record IDs for zone cleanup.
    public mutating func pruneExpired(now: Date = Date()) -> [String] {
        let cutoff = now.addingTimeInterval(-Self.pastHorizon)
        let expiredKeys = occurrences.values.filter { $0.end < cutoff }.map(\.occurrenceKey)
        let expiredSet = Set(expiredKeys)
        for key in expiredKeys {
            occurrences.removeValue(forKey: key)
            lastLocalInvitations.removeValue(forKey: key)
            acknowledgedDeletionVersions.removeValue(forKey: key)
        }
        lastLocalOccurrences = lastLocalOccurrences.filter { !expiredSet.contains($0.value.canonicalKey) }
        return expiredKeys.map { "cal:" + $0 }
    }

    public func activeRemoteTombstones(now: Date = Date()) -> [SyncedCalendarOccurrence] {
        let lower = now.addingTimeInterval(-Self.pastHorizon)
        let upper = now.addingTimeInterval(Self.futureHorizon)
        let activeFingerprints = projectedOccurrences(now: now).map(\.semanticFingerprint)
        return occurrences.values
            .filter { occ in
                occ.isDeleted.value &&
                    occ.isDeleted.version.device != device &&
                    occ.end >= lower &&
                    occ.start <= upper &&
                    acknowledgedDeletionVersions[occ.occurrenceKey] != occ.isDeleted.version &&
                    !activeFingerprints.contains(where: { $0.matches(occ.semanticFingerprint) })
            }
            .sorted { ($0.start, $0.occurrenceKey) < ($1.start, $1.occurrenceKey) }
    }

    public func projectedOccurrences(now: Date = Date()) -> [SyncedCalendarOccurrence] {
        let lower = now.addingTimeInterval(-Self.pastHorizon)
        let upper = now.addingTimeInterval(Self.futureHorizon)
        let active = occurrences.values
            .filter { !$0.isDeleted.value && !$0.sourceDevices.isEmpty && $0.end >= lower && $0.start <= upper }
            .sorted { ($0.start, $0.occurrenceKey) < ($1.start, $1.occurrenceKey) }
        var result: [SyncedCalendarOccurrence] = []
        var fingerprints: [CalendarOccurrenceSemanticFingerprint] = []
        for occ in active {
            let fp = occ.semanticFingerprint
            if let index = fingerprints.firstIndex(where: { $0.matches(fp) }) {
                result[index] = result[index].coalescingSemanticDuplicate(occ)
                fingerprints[index] = result[index].semanticFingerprint
            } else {
                result.append(occ)
                fingerprints.append(fp)
            }
        }
        return result
    }

    public var records: [MeetingScheduleSyncRecord] {
        occurrences.values.map { .occurrence($0) }
    }
}
