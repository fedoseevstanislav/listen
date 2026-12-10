import AppKit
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let blocks = NotesMarkdown.parse(markdown)
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if blocks.isEmpty {
                        Button("Write a note…", action: onStartEditing)
                            .buttonStyle(.plain)
                            .foregroundStyle(ListenTokens.inkSecondary)
                            .disabled(!canEdit)
                    } else {
                        ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                            blockView(block, index: index)
                        }
                    }
                }
                .font(.system(size: ListenTokens.notesFontSize))
                .lineSpacing(ListenTokens.notesLineSpacing)
                .foregroundStyle(ListenTokens.inkPrimary)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                .background {
                    if canEdit {
                        Rectangle().fill(.clear)
                            .contentShape(Rectangle())
                            .onTapGesture(perform: onStartEditing)
                            .accessibilityHidden(true)
                    }
                }
            }
            .scrollIndicators(.visible)
        }
        .accessibilityAction(named: Text("Edit Notes")) {
            if canEdit { onStartEditing() }
        }
    }

    @ViewBuilder
    private func blockView(_ block: NotesMarkdownBlock, index: Int) -> some View {
        let key = "b-\(index)"
        switch block {
        case .heading(let level, let text):
            editableProse(inlineText(text).font(headingFont(level)))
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
                    withAnimation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion)) {
                        onToggleTask(lineIndex)
                    }
                } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? ListenTokens.statusSuccess : ListenTokens.inkSecondary)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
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
                editableProse(Text(verbatim: code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false))
                    .padding(10)
            }
            .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case .divider:
            Divider().padding(.vertical, 4)
        case .paragraph(let text):
            attributedText(text, key: key)
        }
    }

    private func attributedText(_ text: String, key: String, checked: Bool = false) -> some View {
        let extracted = NotesMarkdown.extractCitations(from: text, maxIndex: paragraphs.count)
        let sources = extracted.citationIDs.map { paragraphs[$0 - 1] }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            editableProse(inlineText(extracted.displayText)
                .strikethrough(checked)
                .foregroundStyle(checked ? ListenTokens.inkSecondary : ListenTokens.inkPrimary))
            if !sources.isEmpty { citationChip(sources: sources, key: key) }
        }
    }

    @ViewBuilder
    private func editableProse<Content: View>(_ content: Content) -> some View {
        if canEdit {
            content.contentShape(Rectangle()).onTapGesture(perform: onStartEditing)
        } else {
            content.textSelection(.enabled)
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
                .background(ListenTokens.well, in: Capsule(style: .continuous))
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
                .transaction {
                    if reduceMotion {
                        $0.animation = nil
                        $0.disablesAnimations = true
                    }
                }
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

struct NotesTextEditor: NSViewRepresentable {
    @Binding var text: String
    let onFinish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(editor: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true

        let textView = NSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = ListenTokens.notesLineSpacing
        textView.defaultParagraphStyle = paragraph
        textView.font = .systemFont(ofSize: ListenTokens.notesFontSize)
        textView.textColor = NSColor(ListenTokens.inkPrimary)
        textView.string = text
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: ListenTokens.notesFontSize),
            .foregroundColor: NSColor(ListenTokens.inkPrimary),
            .paragraphStyle: paragraph,
        ]
        textView.setAccessibilityLabel("Meeting notes")
        scrollView.documentView = textView

        context.coordinator.watchOutsideClicks(in: scrollView)
        DispatchQueue.main.async { [weak textView] in
            guard let textView, textView.delegate != nil else { return }
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.editor = self
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        let selection = textView.selectedRange()
        textView.string = text
        let length = text.utf16.count
        let location = min(selection.location, length)
        textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        (scrollView.documentView as? NSTextView)?.delegate = nil
        coordinator.stopWatchingOutsideClicks()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var editor: NotesTextEditor
        private var clickMonitor: Any?

        init(editor: NotesTextEditor) { self.editor = editor }

        func watchOutsideClicks(in scrollView: NSScrollView) {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self, weak scrollView] event in
                MainActor.assumeIsolated {
                    if let scrollView, let window = scrollView.window,
                       event.window !== window || !scrollView.bounds.contains(
                           scrollView.convert(event.locationInWindow, from: nil)
                       ) {
                        self?.editor.onFinish()
                    }
                }
                return event
            }
        }

        func stopWatchingOutsideClicks() {
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            editor.text = textView.string
        }

        func textDidEndEditing(_ notification: Notification) { editor.onFinish() }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            editor.onFinish()
            return true
        }
    }
}
