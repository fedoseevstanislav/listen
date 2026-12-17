import Foundation

public struct MeetingParticipant: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name.lowercased() }
    public let name: String
    public let isSelf: Bool
    public let turnCount: Int
    public let speakingDurationSec: Double
    public var spoke: Bool { turnCount > 0 }

    fileprivate init(name: String, turnCount: Int, speakingDurationSec: Double) {
        self.name = name
        self.isSelf = name.caseInsensitiveCompare("Me") == .orderedSame
        self.turnCount = turnCount
        self.speakingDurationSec = speakingDurationSec
    }
}

public enum MeetingParticipants {
    public static func summarize(paragraphs: [TranscriptParagraph], manifestParticipants: [String],
                                 calendarAttendees: [String]) -> [MeetingParticipant] {
        var participants: [String: MeetingParticipant] = [:]

        func record(_ name: String, turns: Int = 0, duration: Double = 0) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let id = name.lowercased()
            let previous = participants[id]
            participants[id] = MeetingParticipant(name: previous?.name ?? name,
                turnCount: (previous?.turnCount ?? 0) + turns,
                speakingDurationSec: (previous?.speakingDurationSec ?? 0) + duration)
        }

        for paragraph in paragraphs {
            record(paragraph.speaker, turns: 1, duration: max(0, paragraph.endSec - paragraph.startSec))
        }
        for name in manifestParticipants { record(name) }
        for name in calendarAttendees { record(name) }
        if participants.count > 1 { participants.removeValue(forKey: "unknown") }

        return participants.values.sorted { first, second in
            if first.isSelf != second.isSelf { return first.isSelf }
            if first.spoke != second.spoke { return first.spoke }
            if first.speakingDurationSec != second.speakingDurationSec {
                return first.speakingDurationSec > second.speakingDurationSec
            }
            let order = first.name.caseInsensitiveCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }
}
