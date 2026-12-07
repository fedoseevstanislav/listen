import Foundation
import ListenCore
import SwiftUI

struct NotesMarkdownView: View {
    let markdown: String
    let paragraphs: [TranscriptParagraph]
    let document: MeetingDocument
    let canEdit: Bool
    let onToggleTask: (Int) -> Void
    let onStartEditing: () -> Void
    let onShowTranscriptParagraph: (TranscriptParagraph.ID) -> Void

    var body: some View {
        let blocks = NotesMarkdown.parse(markdown)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if blocks.isEmpty {
                    if canEdit {
                        Button("Write a note…", action: onStartEditing)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Write a note…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                        blockView(block, index: index)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.visible)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: NotesMarkdownBlock, index: Int) -> some View {
        let key = "b-\(index)"
        switch block {
        case .heading(let level, let text):
            inlineText(text)
                .font(headingFont(level))
                .padding(.top, index == 0 ? 0 : 8)
                .accessibilityAddTraits(.isHeader)
        case .bullet(let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(indent == 0 ? "•" : indent == 1 ? "◦" : "▪")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                attributedText(text, key: key)
            }
            .padding(.leading, CGFloat(indent * 16))
        case .numbered(let indent, let ordinal, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(ordinal).")
                    .foregroundStyle(.secondary)
                attributedText(text, key: key)
            }
            .padding(.leading, CGFloat(indent * 16))
        case .task(let indent, let checked, let text, let lineIndex):
            let action = checked ? "Mark task incomplete" : "Mark task complete"
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    onToggleTask(lineIndex)
                } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canEdit)
                .help(action)
                .accessibilityLabel(Text(action))
                attributedText(text, key: key, checked: checked)
            }
            .padding(.leading, CGFloat(indent * 16))
        case .quote(let text):
            attributedText(text, key: key)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.tertiary).frame(width: 3)
                }
        case .codeBlock(_, let code):
            ScrollView(.horizontal) {
                Text(verbatim: code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(10)
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        case .divider:
            Divider().padding(.vertical, 4)
        case .paragraph(let text):
            attributedText(text, key: key).lineSpacing(3)
        }
    }

    private func attributedText(_ text: String, key: String, checked: Bool = false) -> some View {
        let extracted = NotesMarkdown.extractCitations(from: text, maxIndex: paragraphs.count)
        let sources = extracted.citationIDs.map { paragraphs[$0 - 1] }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if checked {
                inlineText(extracted.displayText)
                    .strikethrough()
                    .foregroundStyle(.secondary)
            } else {
                inlineText(extracted.displayText)
            }
            if !sources.isEmpty { citationChip(sources: sources, key: key) }
        }
    }

    private func citationChip(sources: [TranscriptParagraph], key: String) -> some View {
        var seen: Set<String> = []
        let speakers = sources.map(\.speaker).filter { seen.insert($0.lowercased()).inserted }
        let names = speakers.prefix(2).joined(separator: ", ")
        let title = speakers.count > 2 ? "\(names) +\(speakers.count - 2)" : names
        return Button {
            document.toggleCitationPin(key: key)
        } label: {
            Label(title, systemImage: "quote.bubble")
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sources: \(speakers.joined(separator: ", "))")
        .onHover { document.setCitationTriggerHover(key: key, hovering: $0) }
        .popover(isPresented: Binding(
            get: { document.activeCitationKey == key },
            set: { if !$0, document.activeCitationKey == key { document.dismissCitationPopover() } }
        )) {
            citationPopover(sources: sources, speakers: speakers)
                .onHover { document.setCitationPopoverHover(key: key, hovering: $0) }
        }
        .onDisappear {
            if document.activeCitationKey == key { document.dismissCitationPopover() }
            else { document.setCitationTriggerHover(key: key, hovering: false) }
        }
    }

    private func citationPopover(sources: [TranscriptParagraph], speakers: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Attributed to \(speakers.joined(separator: ", "))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(sources) { source in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(source.speaker)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(source.speaker.caseInsensitiveCompare("Me") == .orderedSame
                                        ? Color.accentColor : Color.primary)
                                Text(elapsedTimestamp(source.startSec))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                Button("Show in Transcript") { onShowTranscriptParagraph(source.id) }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                            Text(verbatim: source.text)
                                .font(.callout)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
        }
        .padding(14)
        .frame(width: 360)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title2.weight(.semibold)
        case 2: .title3.weight(.semibold)
        case 3: .headline
        default: .subheadline.weight(.semibold)
        }
    }

    private func inlineText(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let formatted = try? AttributedString(markdown: text, options: options) {
            return Text(formatted)
        }
        return Text(text)
    }
}
