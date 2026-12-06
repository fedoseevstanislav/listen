import Foundation

public enum MeetingTitleGenerator {
    private static let fillers: Set<String> = [
        "uh", "um", "er", "ah", "hmm", "mm", "so", "okay", "ok", "well", "yeah", "hi", "hello",
        "так", "ну", "ага", "смотри", "да", "ээ", "эм", "мм", "привет",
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

    public static func localTitle(from turns: [TranscriptTurn]) -> String? {
        for turn in turns.filter(\.isFinal).sorted(by: { $0.startSec < $1.startSec }) {
            for phrase in turn.text.split(whereSeparator: { $0.isNewline || ".!?。！？…".contains($0) }) {
                let words = phrase.split(whereSeparator: \.isWhitespace).drop(while: { word in
                    let key = word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
                    return fillers.contains(key) || !key.contains(where: \.isLetter)
                })
                guard let first = words.first, let clean = sanitizedTitle(words.joined(separator: " ")) else {
                    continue
                }
                var title = String(clean.prefix(56))
                if clean.count > 56, first.count <= 56,
                   !clean[clean.index(clean.startIndex, offsetBy: 56)].isWhitespace,
                   let lastSpace = title.lastIndex(of: " ") {
                    title = String(title[..<lastSpace])
                }
                title = title.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
                if !title.isEmpty { return title }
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
        guard meeting.titleSource == .placeholder else { return nil }
        if !meeting.privacyMode, let dispatcher, dispatcher.isCloud {
            let transcript = turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
                .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
            if let title = try? await dispatcher.suggestTitle(transcript: transcript, notes: notes,
                                                              privacyMode: meeting.privacyMode) {
                return title
            }
        }
        return localTitle(from: turns)
    }
}
