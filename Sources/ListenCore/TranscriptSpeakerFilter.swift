import Foundation

public enum TranscriptSpeakerMode: String, Equatable, Hashable, Sendable, CaseIterable {
    case highlight
    case only
}

public struct TranscriptSpeakerSummary: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isSelf: Bool
    public let turnCount: Int
    public let speakingDurationSec: Double

    public init(id: String, name: String, isSelf: Bool, turnCount: Int, speakingDurationSec: Double) {
        self.id = id
        self.name = name
        self.isSelf = isSelf
        self.turnCount = turnCount
        self.speakingDurationSec = speakingDurationSec
    }
}

public struct TranscriptSpeakerSelection: Sendable {
    public let speakers: [TranscriptSpeakerSummary]
    public let activeSpeakerID: String?
    public let mode: TranscriptSpeakerMode
    public let displayedParagraphs: [TranscriptParagraph]
    public let matchingParagraphIDs: [TranscriptParagraph.ID]
    public let focusedParagraphID: TranscriptParagraph.ID?
    public let focusedMatchIndex: Int?

    public var isActive: Bool { activeSpeakerID != nil }
    public var matchCount: Int { matchingParagraphIDs.count }

    public func isMatching(_ paragraph: TranscriptParagraph) -> Bool {
        guard let activeSpeakerID else { return false }
        return VoiceprintStore.nameKey(paragraph.speaker) == activeSpeakerID
    }
}

public enum TranscriptSpeakerFilter {
    public static func speakers(in paragraphs: [TranscriptParagraph]) -> [TranscriptSpeakerSummary] {
        var summaries: [String: TranscriptSpeakerSummary] = [:]
        for paragraph in paragraphs {
            let trimmed = paragraph.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = VoiceprintStore.nameKey(trimmed)
            let previous = summaries[id]
            let duration = max(0, paragraph.endSec - paragraph.startSec)
            summaries[id] = TranscriptSpeakerSummary(
                id: id,
                name: previous?.name ?? trimmed,
                isSelf: previous?.isSelf ?? (trimmed.caseInsensitiveCompare("Me") == .orderedSame),
                turnCount: (previous?.turnCount ?? 0) + 1,
                speakingDurationSec: (previous?.speakingDurationSec ?? 0) + duration
            )
        }
        return summaries.values.sorted { first, second in
            if first.isSelf != second.isSelf { return first.isSelf }
            if first.speakingDurationSec != second.speakingDurationSec {
                return first.speakingDurationSec > second.speakingDurationSec
            }
            let order = first.name.caseInsensitiveCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    public static func resolve(
        paragraphs: [TranscriptParagraph],
        selectedSpeakerID: String?,
        mode: TranscriptSpeakerMode,
        focusedParagraphID: TranscriptParagraph.ID?
    ) -> TranscriptSpeakerSelection {
        let speakers = speakers(in: paragraphs)
        let normalizedSelection = selectedSpeakerID.map(VoiceprintStore.nameKey)
        let activeID = normalizedSelection.flatMap { key in
            speakers.contains(where: { $0.id == key }) ? key : nil
        }

        guard let activeID else {
            return TranscriptSpeakerSelection(
                speakers: speakers,
                activeSpeakerID: nil,
                mode: mode,
                displayedParagraphs: paragraphs,
                matchingParagraphIDs: [],
                focusedParagraphID: nil,
                focusedMatchIndex: nil
            )
        }

        let matching = paragraphs.filter { VoiceprintStore.nameKey($0.speaker) == activeID }
        let matchingIDs = matching.map(\.id)
        let displayed = mode == .only ? matching : paragraphs

        let resolvedIndex: Int?
        let resolvedFocusID: TranscriptParagraph.ID?
        if let focusedParagraphID, let idx = matchingIDs.firstIndex(of: focusedParagraphID) {
            resolvedIndex = idx
            resolvedFocusID = focusedParagraphID
        } else if let first = matchingIDs.first {
            resolvedIndex = 0
            resolvedFocusID = first
        } else {
            resolvedIndex = nil
            resolvedFocusID = nil
        }

        return TranscriptSpeakerSelection(
            speakers: speakers,
            activeSpeakerID: activeID,
            mode: mode,
            displayedParagraphs: displayed,
            matchingParagraphIDs: matchingIDs,
            focusedParagraphID: resolvedFocusID,
            focusedMatchIndex: resolvedIndex
        )
    }

    public static func steppedMatchID(
        in matchingParagraphIDs: [TranscriptParagraph.ID],
        current: TranscriptParagraph.ID?,
        delta: Int
    ) -> TranscriptParagraph.ID? {
        guard !matchingParagraphIDs.isEmpty else { return nil }
        guard matchingParagraphIDs.count > 1 else { return matchingParagraphIDs[0] }
        let count = matchingParagraphIDs.count
        let currentIndex = current.flatMap { matchingParagraphIDs.firstIndex(of: $0) }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = ((currentIndex + delta) % count + count) % count
        } else {
            nextIndex = delta < 0 ? count - 1 : 0
        }
        return matchingParagraphIDs[nextIndex]
    }
}
