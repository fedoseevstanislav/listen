import Foundation
import ListenCore
import SwiftUI

struct NotesMarkdownView: View {
    let markdown: String
    let canEdit: Bool
    let onToggleTask: (Int) -> Void
    let onStartEditing: () -> Void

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
                        blockView(block, isFirst: index == 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.visible)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: NotesMarkdownBlock, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text)
                .font(headingFont(level))
                .padding(.top, isFirst ? 0 : 8)
                .accessibilityAddTraits(.isHeader)
        case .bullet(let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(indent == 0 ? "•" : indent == 1 ? "◦" : "▪")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                inlineText(text)
            }
            .padding(.leading, CGFloat(indent * 16))
        case .numbered(let indent, let ordinal, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(ordinal).")
                    .foregroundStyle(.secondary)
                inlineText(text)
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
                if checked {
                    inlineText(text)
                        .strikethrough()
                        .foregroundStyle(.secondary)
                } else {
                    inlineText(text)
                }
            }
            .padding(.leading, CGFloat(indent * 16))
        case .quote(let text):
            inlineText(text)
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
            inlineText(text).lineSpacing(3)
        }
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
