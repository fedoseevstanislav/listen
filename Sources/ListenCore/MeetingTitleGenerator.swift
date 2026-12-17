import Foundation

public enum MeetingTitleGenerator {
    private static let fillers: Set<String> = [
        "uh", "um", "er", "ah", "hmm", "mm", "so", "okay", "ok", "well", "yeah", "hi", "hello",
        "like", "just", "actually", "basically", "alright", "right",
        "так", "ну", "ага", "смотри", "да", "ээ", "эм", "мм", "привет",
        "вот", "короче", "просто", "типа", "значит", "такая", "такой", "такое", "такие",
        "это", "слушай", "кстати",
    ]
    private static let wrappers = CharacterSet(charactersIn: "\"'“”‘’«»#*`_~")
        .union(.whitespacesAndNewlines)

    private static func singleLine(_ title: String) -> String {
        let scalars = title.unicodeScalars.filter {
            CharacterSet.whitespacesAndNewlines.contains($0) || !CharacterSet.controlCharacters.contains($0)
        }
        return String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func sanitizedTitle(_ title: String) -> String? {
        let limited = singleLine(title).prefix(120).trimmingCharacters(in: .whitespaces)
        return limited.isEmpty ? nil : limited
    }

    private static func wordKey(_ word: Substring) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    private static func isMeaningfulWord(_ word: Substring) -> Bool {
        let key = wordKey(word)
        return !fillers.contains(key) && key.contains(where: \.isLetter)
    }

    private static func isFillerOrPunctuation(_ word: Substring) -> Bool {
        let key = wordKey(word)
        return key.isEmpty || fillers.contains(key)
    }

    public static func localTitle(from turns: [TranscriptTurn]) -> String? {
        for turn in turns.filter(\.isFinal).sorted(by: { $0.startSec < $1.startSec }) {
            for phrase in turn.text.split(whereSeparator: { $0.isNewline || ".!?。！？…".contains($0) }) {
                let words = phrase.split(whereSeparator: \.isWhitespace)
                guard let firstIndex = words.firstIndex(where: isMeaningfulWord),
                      let lastIndex = words.lastIndex(where: { !isFillerOrPunctuation($0) }),
                      firstIndex < lastIndex,
                      let clean = sanitizedTitle(words[firstIndex...lastIndex].joined(separator: " ")) else {
                    continue
                }
                var title = String(clean.prefix(56))
                if clean.count > 56, words[firstIndex].count <= 56,
                   !clean[clean.index(clean.startIndex, offsetBy: 56)].isWhitespace,
                   let lastSpace = title.lastIndex(of: " ") {
                    title = String(title[..<lastSpace])
                }
                let titleWords = title.split(whereSeparator: \.isWhitespace)
                guard let end = titleWords.lastIndex(where: { !isFillerOrPunctuation($0) }),
                      titleWords[...end].filter(isMeaningfulWord).count >= 2 else { continue }
                return titleWords[...end].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
            }
        }
        return nil
    }

    static func cleanCloudTitle(_ response: String) throws -> String {
        let title = singleLine(response).trimmingCharacters(in: wrappers)
        guard title.count <= 120, (3...6).contains(title.split(separator: " ").count),
              title.contains(where: \.isLetter) else { throw LLMError.emptyResponse }
        return title
    }

    public static func automaticTitle(for meeting: MeetingManifest, turns: [TranscriptTurn], notes: String,
                                      dispatcher: LLMDispatcher?) async -> String? {
        guard meeting.titleSource == .placeholder, let dispatcher, dispatcher.supportsGeneration,
              !(meeting.privacyMode && dispatcher.isCloud) else {
            return nil
        }
        let transcript = turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
            .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        guard !transcript.isEmpty || !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return try? await dispatcher.suggestTitle(transcript: transcript, notes: notes,
                                                  privacyMode: meeting.privacyMode)
    }
}
