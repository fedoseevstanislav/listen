import AppKit
import Testing
@testable import ListenCore

@Suite
struct DictationSpacingTests {
    @Test(arguments: [".", "a", "я"] as [Character])
    func insertsLeadingSpaceAfterExistingText(preceding: Character) {
        #expect(DictationSpacing.formattedForInsertion("Ого", precedingCharacter: preceding) == " Ого")
    }

    @Test
    func keepsEmptyTextAndTextAtStartOfField() {
        #expect(DictationSpacing.formattedForInsertion("", precedingCharacter: "a").isEmpty)
        #expect(DictationSpacing.formattedForInsertion("Dictated text", precedingCharacter: nil) == "Dictated text")
    }

    @Test(arguments: [" ", "\t", "\n", "\r\n", "\u{00A0}", "(", "[", "{", "\"",
                      "'", "“", "‘", "«", "„", "/", "-", "—", "–"] as [Character])
    func keepsTextAfterWhitespaceOrOpeningDelimiter(preceding: Character) {
        #expect(DictationSpacing.formattedForInsertion("Text", precedingCharacter: preceding) == "Text")
    }

    @Test(arguments: [",", ".", "!", "?", ";", ":", ")", "]", "}", "”", "’", "»", "…", " ", "\n"])
    func keepsLeadingPunctuationAndWhitespace(prefix: String) {
        let text = prefix + "Text"
        #expect(DictationSpacing.formattedForInsertion(text, precedingCharacter: "a") == text)
    }

    @Test
    @MainActor
    func pastesFormattedTextAndRestoresClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let seeded = board.setString("Previous copy", forType: .string)
        try #require(seeded)
        var prepared = false
        var pasted: String?
        let inserter = PasteboardTextInserter(pasteboard: board, preparePaste: {
            prepared = true
            return { pasted = board.string(forType: .string) }
        }, precedingCharacter: {
            #expect(prepared)
            return "."
        }, waitForPaste: {})
        try await inserter.insert("Ого")
        #expect(pasted == " Ого")
        #expect(board.string(forType: .string) == "Previous copy")
    }
}
