import Testing
@testable import ListenCore

@Suite
struct NotesMarkdownTests {
    @Test
    func parsesHeadingsAndMultilineParagraphsWithInlineMarkdownIntact() {
        let markdown = """
        # **Итоги**
        ## Decisions
        ### Risks
        #### Details
        ##### Context
        ###### Appendix
        Согласовали **план** и *сроки*.
        Use ~~draft~~ `release` and [notes](#decisions).

        Follow-up.
        ####### Seven hashes
        #NoSpace
        """

        #expect(NotesMarkdown.parse(markdown) == [
            .heading(level: 1, text: "**Итоги**"),
            .heading(level: 2, text: "Decisions"),
            .heading(level: 3, text: "Risks"),
            .heading(level: 4, text: "Details"),
            .heading(level: 5, text: "Context"),
            .heading(level: 6, text: "Appendix"),
            .paragraph(text: "Согласовали **план** и *сроки*.\nUse ~~draft~~ `release` and [notes](#decisions)."),
            .paragraph(text: "Follow-up.\n####### Seven hashes\n#NoSpace"),
        ])
        #expect(NotesMarkdown.parse(" \t\r\n\n").isEmpty)
    }

    @Test
    func parsesListMarkersAndClampsIndentation() {
        let markdown = """
        - Main
         - One space
          * Nested
        \t  + **Вложенный пункт**
        \t\t\t- Deeper
                  + Deepest
        1. First
        \t02. Second
                10. Tenth
        """

        #expect(NotesMarkdown.parse(markdown) == [
            .bullet(indent: 0, text: "Main"),
            .bullet(indent: 0, text: "One space"),
            .bullet(indent: 1, text: "Nested"),
            .bullet(indent: 2, text: "**Вложенный пункт**"),
            .bullet(indent: 3, text: "Deeper"),
            .bullet(indent: 4, text: "Deepest"),
            .numbered(indent: 0, ordinal: "1", text: "First"),
            .numbered(indent: 1, ordinal: "02", text: "Second"),
            .numbered(indent: 4, ordinal: "10", text: "Tenth"),
        ])
    }

    @Test
    func parsesTasksWithPhysicalLineIndices() {
        let markdown = "\r\n- [ ] First\r\n\r\n  - [x] Second\n  - [X] Third\n"
            + "\t* [ ] Проверить **план**\n\t * [x] Fourth\n\t* [X] Fifth\r\n"
            + "    + [ ] Sixth\n\t\t+ [x] Seventh\n\t\t\t\t\t+ [X] Last"

        #expect(NotesMarkdown.parse(markdown) == [
            .task(indent: 0, checked: false, text: "First", lineIndex: 1),
            .task(indent: 1, checked: true, text: "Second", lineIndex: 3),
            .task(indent: 1, checked: true, text: "Third", lineIndex: 4),
            .task(indent: 1, checked: false, text: "Проверить **план**", lineIndex: 5),
            .task(indent: 1, checked: true, text: "Fourth", lineIndex: 6),
            .task(indent: 1, checked: true, text: "Fifth", lineIndex: 7),
            .task(indent: 2, checked: false, text: "Sixth", lineIndex: 8),
            .task(indent: 2, checked: true, text: "Seventh", lineIndex: 9),
            .task(indent: 4, checked: true, text: "Last", lineIndex: 10),
        ])
    }

    @Test
    func joinsConsecutiveQuotesAndParsesDividers() {
        let markdown = "> **First**\r\n> Второй\r\n \t---  \nText\n***\n___\n> Next"

        #expect(NotesMarkdown.parse(markdown) == [
            .quote(text: "**First**\nВторой"),
            .divider,
            .paragraph(text: "Text"),
            .divider,
            .divider,
            .quote(text: "Next"),
        ])
    }

    @Test
    func parsesClosedAndUnclosedFencesAsLiteralCode() {
        let markdown = """
        ```swift
            let code = "# heading"
        - [ ] example
        ```
        After the fence.
        ```
        ## Still code

        final line
        """

        #expect(NotesMarkdown.parse(markdown) == [
            .codeBlock(language: "swift", code: "    let code = \"# heading\"\n- [ ] example"),
            .paragraph(text: "After the fence."),
            .codeBlock(language: nil, code: "## Still code\n\nfinal line"),
        ])
    }

    @Test
    func togglesOnlyTheSelectedMarkerAndPreservesSourceBytes() {
        let prefix = "Summary\r\n\r\n"
        let item = "Проверить **план** [ ]  "
        let suffix = "\r\n\t * [ ] \(item)\n- [x] Done\r\n+ [X] Checked\n"
        let unchecked = prefix + "\t * [ ] " + item + suffix
        let checked = prefix + "\t * [x] " + item + suffix

        #expect(Array(NotesMarkdown.togglingTask(atLine: 2, in: unchecked).utf8) == Array(checked.utf8))
        #expect(Array(NotesMarkdown.togglingTask(atLine: 2, in: checked).utf8) == Array(unchecked.utf8))
        #expect(NotesMarkdown.togglingTask(atLine: 4, in: unchecked)
                == prefix + "\t * [ ] \(item)\r\n\t * [ ] \(item)\n- [ ] Done\r\n+ [X] Checked\n")
        #expect(NotesMarkdown.togglingTask(atLine: 5, in: unchecked)
                == prefix + "\t * [ ] \(item)\r\n\t * [ ] \(item)\n- [x] Done\r\n+ [ ] Checked\n")
        #expect(NotesMarkdown.togglingTask(atLine: 0, in: "+ [X] Last") == "+ [ ] Last")
    }

    @Test
    func ignoresInvalidIndicesAndNonTaskLinesIncludingFencedCode() {
        let markdown = "Plain [ ] text\r\n- [ ]\n1. [ ] Numbered\n```\n- [ ] Sample\n```\n- [ ] Real"

        for index in [-1, 0, 1, 2, 3, 4, 5, 7, Int.max] {
            #expect(NotesMarkdown.togglingTask(atLine: index, in: markdown) == markdown)
        }
        #expect(NotesMarkdown.togglingTask(atLine: 6, in: markdown)
                == "Plain [ ] text\r\n- [ ]\n1. [ ] Numbered\n```\n- [ ] Sample\n```\n- [x] Real")
        #expect(NotesMarkdown.togglingTask(atLine: 0, in: "") == "")
    }
}
