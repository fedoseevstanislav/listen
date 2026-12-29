import Foundation

public enum HistoryFilter: Hashable, Sendable {
    case all, privateOnly

    public static func isVisible(for meetings: [MeetingManifest]) -> Bool {
        meetings.contains(where: \.privacyMode)
    }

    public func apply(to meetings: [MeetingManifest]) -> [MeetingManifest] {
        switch self {
        case .all: meetings
        case .privateOnly: meetings.filter(\.privacyMode)
        }
    }
}

public enum MeetingDateGroup: Hashable, Sendable {
    case today, yesterday, thisWeek, month(Date)

    private static let formatterLock = NSLock()
    nonisolated(unsafe) private static var monthFormatters: [String: DateFormatter] = [:]

    public func title(calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .thisWeek: return "This Week"
        case .month(let start):
            let key = "\(locale.identifier)|\(calendar.identifier)|\(calendar.timeZone.identifier)"
            Self.formatterLock.lock()
            defer { Self.formatterLock.unlock() }
            let formatter: DateFormatter
            if let existing = Self.monthFormatters[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.locale = locale
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.dateFormat = "MMMM yyyy"
                if Self.monthFormatters.count >= 16 {
                    Self.monthFormatters.removeAll(keepingCapacity: true)
                }
                Self.monthFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: start)
        }
    }
}

public struct HistorySection: Identifiable, Sendable {
    public var id: MeetingDateGroup { group }
    public let group: MeetingDateGroup
    public let meetings: [MeetingManifest]

    public static func group(_ meetings: [MeetingManifest], relativeTo now: Date,
                             calendar: Calendar = .current) -> [Self] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let grouped = Dictionary(grouping: meetings) { meeting -> MeetingDateGroup in
            let date = meeting.startedAt
            if calendar.isDate(date, inSameDayAs: today) { return .today }
            if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
            if let week, date >= week.start && date < today { return .thisWeek }
            return .month(calendar.dateInterval(of: .month, for: date)?.start ?? calendar.startOfDay(for: date))
        }
        let months = grouped.keys.compactMap { group -> Date? in
            if case .month(let start) = group { return start }
            return nil
        }.sorted(by: >)
        let orderedGroups = [.today, .yesterday, .thisWeek] + months.map(MeetingDateGroup.month)
        return orderedGroups.compactMap { group in
            grouped[group].map { Self(group: group, meetings: $0) }
        }
    }
}

public enum CaptureSurface: Equatable, Sendable {
    case inWindow, floating

    public init(floatingEnabled: Bool) {
        self = floatingEnabled ? .floating : .inWindow
    }
}

public enum ResolvedVoiceSampleTarget: Equatable, Sendable {
    case me(displayName: String)
    case person(SpeakerProfile)

    public var displayName: String {
        switch self {
        case .me(let displayName): displayName
        case .person(let profile): profile.displayName
        }
    }
}

public enum SpeakerPickerFilter {
    /// Resolves an already-labeled speaker name to an existing People target (`.me` or `.person`)
    /// so adding a voice sample from a labeled turn can be a 1-click action without re-searching.
    public static func resolvedSampleTarget(
        for speaker: String,
        in people: [SpeakerProfile]
    ) -> ResolvedVoiceSampleTarget? {
        let key = VoiceprintStore.nameKey(speaker)
        guard !key.isEmpty else { return nil }
        if key == VoiceprintStore.nameKey("Me") {
            let selfName = people.first(where: \.isSelf)?.displayName ?? "Me"
            return .me(displayName: selfName)
        }
        guard !isGenericNonSelfLabel(key) else { return nil }
        if let match = people.first(where: { VoiceprintStore.nameKey($0.displayName) == key }) {
            return match.isSelf ? .me(displayName: match.displayName) : .person(match)
        }
        return nil
    }

    private static func isGenericNonSelfLabel(_ key: String) -> Bool {
        switch key {
        case "remote", "unknown", "you", "speaker":
            return true
        default:
            return key.hasPrefix("speaker ")
                || key.hasPrefix("mic speaker ")
                || key.hasPrefix("system speaker ")
        }
    }
    /// Filters and ranks non-self profiles for speaker assignment and voice-sample picking.
    /// Prefix matches rank before substring matches while preserving existing relative order within each bucket.
    public static func filter(
        people: [SpeakerProfile],
        query: String,
        excludingSpeaker: String? = nil
    ) -> [SpeakerProfile] {
        let excludedKey = excludingSpeaker.map(VoiceprintStore.nameKey)
        let eligible = people.filter { person in
            guard !person.isSelf else { return false }
            if let excludedKey, VoiceprintStore.nameKey(person.displayName) == excludedKey {
                return false
            }
            return true
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return eligible }

        var prefixMatches: [SpeakerProfile] = []
        var substringMatches: [SpeakerProfile] = []
        for person in eligible {
            guard let range = person.displayName.localizedStandardRange(of: trimmed) else { continue }
            if range.lowerBound == person.displayName.startIndex {
                prefixMatches.append(person)
            } else {
                substringMatches.append(person)
            }
        }
        return prefixMatches + substringMatches
    }

    public static func shouldOfferSelf(
        query: String,
        currentSpeaker: String? = nil,
        selfDisplayName: String? = nil
    ) -> Bool {
        if let currentSpeaker {
            let currentKey = VoiceprintStore.nameKey(currentSpeaker)
            if currentKey == VoiceprintStore.nameKey("Me") { return false }
            if let selfDisplayName, currentKey == VoiceprintStore.nameKey(selfDisplayName) {
                return false
            }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if "Me".localizedStandardContains(trimmed) || "This is Me".localizedStandardContains(trimmed) {
            return true
        }
        if let selfDisplayName, selfDisplayName.localizedStandardContains(trimmed) {
            return true
        }
        return false
    }

    public static func canQuickCreate(query: String, people: [SpeakerProfile]) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let key = VoiceprintStore.nameKey(trimmed)
        guard !key.isEmpty, key != VoiceprintStore.nameKey("Me") else { return false }
        return !people.contains { VoiceprintStore.nameKey($0.displayName) == key }
    }
}

/// Pure LRU eviction policy for keeping open `MeetingDocument` caches bounded in RAM.
public enum DocumentCachePolicy {
    public static let maxCachedDocuments = 5

    public static func touch(_ id: MeetingID, in accessOrder: inout [MeetingID]) {
        accessOrder.removeAll { $0 == id }
        accessOrder.append(id)
    }

    public static func evictableIDs(
        accessOrder: [MeetingID],
        cachedIDs: Set<MeetingID>,
        pinnedIDs: Set<MeetingID>,
        maxCount: Int = maxCachedDocuments
    ) -> [MeetingID] {
        let cap = max(1, maxCount)
        guard cachedIDs.count > cap else { return [] }
        var remaining = cachedIDs.count
        var ordered = accessOrder.filter { cachedIDs.contains($0) }
        let tracked = Set(ordered)
        for id in cachedIDs where !tracked.contains(id) {
            ordered.insert(id, at: 0)
        }
        var toEvict: [MeetingID] = []
        for id in ordered where remaining > cap {
            guard !pinnedIDs.contains(id) else { continue }
            toEvict.append(id)
            remaining -= 1
        }
        return toEvict
    }
}

/// Pure freshness decision for enhancement checkpoints when transcript formatting suspends off-main.
public enum EnhancementTranscriptFreshness {
    public enum Decision: Equatable, Sendable {
        case accept
        case restart
        case rejectStale
    }

    public static func evaluate(
        startedTranscript: String,
        latestTranscript: String,
        generationBeforeFormat: UInt64,
        generationAfterFormat: UInt64,
        attempt: Int,
        maxRestarts: Int
    ) -> Decision {
        let isFresh = latestTranscript == startedTranscript && generationAfterFormat == generationBeforeFormat
        if isFresh { return .accept }
        return attempt < maxRestarts ? .restart : .rejectStale
    }
}
