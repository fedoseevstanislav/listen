import Foundation

public struct PreviousMeetingBrief: Equatable, Sendable {
    public let meetingID: MeetingID
    public let title: String
    public let startedAt: Date
    public let openActionItems: [String]
    public let summaryBullets: [String]
}

public enum MeetingSeriesMatcher {
    public static func seriesPrefix(from calendarEventID: String?) -> String? {
        guard let id = calendarEventID, !id.isEmpty else { return nil }
        guard let separator = id.lastIndex(of: "#"), separator != id.startIndex else { return id }
        let suffix = id[id.index(after: separator)...]
        guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }) else { return id }
        return String(id[..<separator])
    }

    public static func findPreviousMeeting(for current: MeetingManifest, among candidates: [MeetingManifest])
        -> MeetingManifest? {
        let older = candidates.filter {
            $0.meetingID != current.meetingID && $0.startedAt < current.startedAt
                && (current.privacyMode || !$0.privacyMode)
        }
        if let prefix = seriesPrefix(from: current.calendarEventID),
           let matched = older.filter({ seriesPrefix(from: $0.calendarEventID) == prefix })
            .max(by: { $0.startedAt < $1.startedAt }) {
            return matched
        }

        guard let title = titleWords(current.title) else { return nil }
        let people = participantNames(current)
        return older.filter { candidate in
            guard let other = titleWords(candidate.title) else { return false }
            if title == other { return true }
            let first = Set(title)
            let second = Set(other)
            let common = first.intersection(second).count
            return common >= 2 && common * 3 >= first.union(second).count * 2
                && !people.isDisjoint(with: participantNames(candidate))
        }.max { $0.startedAt < $1.startedAt }
    }

    public static func extractBrief(from previous: MeetingDetails) -> PreviousMeetingBrief? {
        extractBrief(notes: previous.notes, manifest: previous.manifest)
    }

    static func extractBrief(notes: String, manifest: MeetingManifest) -> PreviousMeetingBrief? {
        guard !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var actions: [String] = []
        var summaries: [String] = []
        for rawLine in notes.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let isBullet = line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
            let content = isBullet ? line.dropFirst(2).trimmingCharacters(in: .whitespaces) : line
            if isBullet && content.hasPrefix("[ ] ") {
                if actions.count < 6 { actions.append(String(content.dropFirst(4))) }
            } else if summaries.count < 4, !content.isEmpty, !content.hasPrefix("#"),
                      !content.hasPrefix("["), !["---", "***", "___"].contains(content) {
                summaries.append(content)
            }
            if actions.count == 6 && summaries.count == 4 { break }
        }
        return PreviousMeetingBrief(meetingID: manifest.meetingID, title: manifest.title, startedAt: manifest.startedAt,
                                    openActionItems: actions, summaryBullets: summaries)
    }

    private static func titleWords(_ title: String) -> [String]? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("meeting ·") else { return nil }
        let words = normalizedWords(title)
        let generic = ["meeting", "quick call", "untitled", "untitled meeting", "call", "new meeting"]
        return words.isEmpty || generic.contains(words.joined(separator: " ")) ? nil : words
    }

    private static func participantNames(_ meeting: MeetingManifest) -> Set<String> {
        let generic = ["me", "you", "unknown", "remote", "guest", "participant", "attendee", "host", "speaker", "mic", "system"]
        let names = meeting.participants + (meeting.calendarAttendeeNames ?? [])
        return Set(names.compactMap { name in
            let words = normalizedWords(name)
            guard let first = words.first, !generic.contains(first) else { return nil }
            return words.joined(separator: " ")
        })
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
