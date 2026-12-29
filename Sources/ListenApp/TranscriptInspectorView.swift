import AppKit
import ListenCore
import SwiftUI

/// Isolated transcript inspector view backed by a native AppKit NSTextView (with non-contiguous layout)
/// so long meetings scroll smoothly at 120 Hz with O(1) AppKit views, native cross-paragraph text
/// selection, and on-demand NSMenu speaker actions.
@MainActor
struct TranscriptInspectorView: View {
    let model: AppModel
    let document: MeetingDocument
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ui = document.ui
        let isActiveMeeting = model.recordingMeetingID == document.manifest.meetingID
        let paragraphs = document.paragraphs
        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: paragraphs,
            selectedSpeakerID: ui.transcriptSpeakerID,
            mode: ui.transcriptSpeakerMode,
            focusedParagraphID: ui.focusedSpeakerParagraphID
        )
        let ended = document.manifest.endedAt != nil
        let availableTracks = document.availableAudioTracks
        let activeAudioParagraphID = ended ? model.audioPlayer.activeParagraphID : nil
        let canUseAudio = ended && model.canUseMeetingAudio(in: document)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isActiveMeeting ? "Live Transcript" : "Transcript").font(.headline)
                Spacer(minLength: 4)
                Button {
                    model.copyTranscript(in: document)
                } label: {
                    Label(document.copiedTranscript ? "Copied" : "Copy",
                          systemImage: document.copiedTranscript ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(document.copiedTranscript
                                         ? ListenTokens.statusSuccess : ListenTokens.inkSecondary)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion),
                           value: document.copiedTranscript)
                .help(document.copiedTranscript ? "Copied to the clipboard" : "Copy transcript to the clipboard")
                .disabled(paragraphs.isEmpty)

                Button {
                    model.shareTranscriptToTelegram(in: document)
                } label: {
                    Label(document.sharedTranscriptToTelegram ? "Shared" : "Telegram",
                          systemImage: document.sharedTranscriptToTelegram ? "checkmark" : "paperplane")
                        .foregroundStyle(document.sharedTranscriptToTelegram
                                         ? ListenTokens.statusSuccess : ListenTokens.inkSecondary)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion),
                           value: document.sharedTranscriptToTelegram)
                .help(document.sharedTranscriptToTelegram ? "Opened in Telegram" : "Share full transcript to Telegram")
                .disabled(paragraphs.isEmpty || document.sharingTranscriptToTelegram)

                if isActiveMeeting && !document.followLiveTranscript {
                    Button("Latest", systemImage: "arrow.down") {
                        document.followLiveTranscript = true
                        document.transcriptScrollStart = nil
                        ui.requestTranscriptScroll(.bottom(animated: !reduceMotion))
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Jump to the latest transcript text")
                }
            }
            if selection.speakers.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        speakerChip(title: "All", selected: !selection.isActive) {
                            clearSpeakerFocus()
                        }
                        .help("Show all speakers")
                        ForEach(selection.speakers) { speaker in
                            let isSelected = selection.activeSpeakerID == speaker.id
                            speakerChip(
                                title: speaker.name,
                                isSelf: speaker.isSelf,
                                count: speaker.turnCount,
                                selected: isSelected
                            ) {
                                if isSelected {
                                    clearSpeakerFocus()
                                } else {
                                    focusSpeaker(speaker.name, mode: ui.transcriptSpeakerMode)
                                }
                            }
                            .help(isSelected ? "Clear speaker focus" : "Find, highlight, or filter \(speaker.name)")
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            if selection.isActive {
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        speakerModeButton("Highlight", mode: .highlight, selection: selection)
                            .help("Keep full transcript and highlight this speaker")
                        speakerModeButton("Only", mode: .only, selection: selection)
                            .help("Show only this speaker's turns")
                    }
                    .padding(2)
                    .background(ListenTokens.well, in: Capsule(style: .continuous))
                    Spacer(minLength: 4)
                    if selection.matchCount > 0 {
                        Text("\((selection.focusedMatchIndex ?? 0) + 1) / \(selection.matchCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ListenTokens.inkSecondary)
                        HStack(spacing: 2) {
                            Button {
                                stepSpeakerMatch(-1, selection: selection)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(selection.matchCount < 2)
                            .help("Previous turn by this speaker")
                            .accessibilityLabel("Previous speaker turn")

                            Button {
                                stepSpeakerMatch(1, selection: selection)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(selection.matchCount < 2)
                            .help("Next turn by this speaker")
                            .accessibilityLabel("Next speaker turn")
                        }
                    }
                    Button {
                        clearSpeakerFocus()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ListenTokens.inkSecondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.borderless)
                    .help("Clear speaker filter")
                    .accessibilityLabel("Clear speaker filter")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .transition(.opacity)
            }
            if document.turns.isEmpty {
                Text("Transcript will appear here.").foregroundStyle(.secondary).font(.callout)
                Spacer()
            } else {
                TranscriptTextView(
                    paragraphs: selection.displayedParagraphs,
                    selection: selection,
                    highlightedParagraphID: ui.highlightedParagraphID,
                    ended: ended,
                    availableTracks: availableTracks,
                    activeAudioParagraphID: activeAudioParagraphID,
                    canUseAudio: canUseAudio,
                    isActiveMeeting: isActiveMeeting,
                    followLiveTranscript: document.followLiveTranscript,
                    scrollRequest: ui.transcriptScrollRequest,
                    onConsumeScrollRequest: { token in
                        if ui.transcriptScrollRequest?.token == token {
                            ui.transcriptScrollRequest = nil
                        }
                    },
                    onFollowLiveChanged: { shouldFollow in
                        if document.followLiveTranscript != shouldFollow {
                            document.followLiveTranscript = shouldFollow
                        }
                    },
                    onOpenSpeakerMenu: { paragraph, sourceView, anchorRect in
                        SpeakerPopoverPresenter.present(
                            for: paragraph,
                            in: document,
                            model: model,
                            relativeTo: anchorRect,
                            of: sourceView,
                            focusSpeaker: { name, mode, preferred in
                                focusSpeaker(name, mode: mode, preferredParagraphID: preferred)
                            },
                            clearSpeakerFocus: clearSpeakerFocus
                        )
                    },
                    onTogglePlayback: { paragraph in
                        guard canUseAudio else { return }
                        model.playMeetingClip(
                            .init(track: paragraph.track, startSec: paragraph.startSec,
                                  endSec: paragraph.endSec),
                            in: document,
                            paragraphID: paragraph.id
                        )
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: isActiveMeeting, initial: true) {
                    if isActiveMeeting, document.followLiveTranscript {
                        ui.requestTranscriptScroll(.bottom(animated: false))
                    }
                }
                .onChange(of: selection.activeSpeakerID, initial: true) { _, activeID in
                    if activeID == nil, ui.transcriptSpeakerID != nil {
                        clearSpeakerFocus()
                    }
                }
                .onChange(of: ui.speakerScrollRequest, initial: true) { _, request in
                    guard request != nil else { return }
                    ui.speakerScrollRequest = nil
                    guard let targetID = selection.focusedParagraphID else { return }
                    ui.focusedSpeakerParagraphID = targetID
                    ui.requestTranscriptScroll(.paragraph(targetID, animated: !reduceMotion))
                }
                .onChange(of: document.requestedTranscriptParagraphID, initial: true) { _, id in
                    guard let id else { return }
                    document.requestedTranscriptParagraphID = nil
                    guard paragraphs.contains(where: { $0.id == id }) else { return }
                    if ui.transcriptSpeakerMode == .only,
                       !selection.displayedParagraphs.contains(where: { $0.id == id }) {
                        ui.transcriptSpeakerMode = .highlight
                    }
                    document.followLiveTranscript = false
                    ui.requestTranscriptScroll(.paragraph(id, animated: !reduceMotion))
                    ui.highlightedParagraphID = id
                    ui.citationPulseID = UUID()
                }
                .task(id: ui.citationPulseID) {
                    guard let pulse = ui.citationPulseID else { return }
                    do {
                        try await Task.sleep(for: .milliseconds(reduceMotion ? 1_200 : 500))
                    } catch { return }
                    guard !Task.isCancelled, ui.citationPulseID == pulse else { return }
                    ui.highlightedParagraphID = nil
                }
                .onDisappear {
                    SpeakerPopoverPresenter.close()
                    document.transcriptScrollStart = nil
                    ui.transcriptScrollRequest = nil
                    ui.highlightedParagraphID = nil
                    ui.citationPulseID = nil
                }
            }
        }
        .id(document.manifest.meetingID)
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func focusSpeaker(
        _ speakerName: String,
        mode: TranscriptSpeakerMode,
        preferredParagraphID: TranscriptParagraph.ID? = nil
    ) {
        let key = VoiceprintStore.nameKey(speakerName)
        let ui = document.ui
        ui.activeParticipantChip = nil
        ui.transcriptSpeakerID = key
        ui.transcriptSpeakerMode = mode
        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: document.paragraphs,
            selectedSpeakerID: key,
            mode: mode,
            focusedParagraphID: preferredParagraphID
        )
        ui.focusedSpeakerParagraphID = selection.focusedParagraphID
        document.followLiveTranscript = false
        withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
            model.showTranscriptInspector()
        }
        ui.speakerScrollRequest = UUID()
    }

    private func clearSpeakerFocus() {
        let ui = document.ui
        ui.transcriptSpeakerID = nil
        ui.focusedSpeakerParagraphID = nil
        ui.speakerScrollRequest = nil
    }

    private func stepSpeakerMatch(_ delta: Int, selection: TranscriptSpeakerSelection) {
        guard let nextID = TranscriptSpeakerFilter.steppedMatchID(
            in: selection.matchingParagraphIDs,
            current: selection.focusedParagraphID,
            delta: delta
        ) else { return }
        document.followLiveTranscript = false
        document.ui.focusedSpeakerParagraphID = nextID
        document.ui.speakerScrollRequest = UUID()
    }

    private func speakerChip(
        title: String,
        isSelf: Bool = false,
        count: Int? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if count != nil {
                    PersonMonogram(name: title, isSelf: isSelf, size: 15)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(selected ? ListenTokens.inkPrimary.opacity(0.75) : ListenTokens.inkTertiary)
                }
            }
            .foregroundStyle(selected && isSelf ? ListenTokens.privacyIndigo : ListenTokens.inkPrimary)
            .padding(.leading, count != nil ? 3 : 9)
            .padding(.trailing, 8)
            .frame(height: 24)
            .background(
                selected ? (isSelf ? ListenTokens.privacyFill : ListenTokens.citationPulse) : ListenTokens.well,
                in: Capsule(style: .continuous)
            )
            .overlay {
                Capsule(style: .continuous).strokeBorder(
                    selected ? (isSelf ? ListenTokens.privacyRim : ListenTokens.citationEdge) : ListenTokens.hairline,
                    lineWidth: selected ? 1 : 0.5
                )
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(compact: true))
    }

    private func speakerModeButton(
        _ title: String,
        mode: TranscriptSpeakerMode,
        selection: TranscriptSpeakerSelection
    ) -> some View {
        let selected = document.ui.transcriptSpeakerMode == mode
        return Button {
            guard document.ui.transcriptSpeakerMode != mode else { return }
            withAnimation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion)) {
                document.ui.transcriptSpeakerMode = mode
            }
            if selection.focusedParagraphID != nil {
                document.followLiveTranscript = false
                document.ui.speakerScrollRequest = UUID()
            }
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? ListenTokens.inkPrimary : ListenTokens.inkSecondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(selected ? ListenTokens.filterSelection : .clear, in: Capsule(style: .continuous))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private enum TranscriptRowHighlight: Equatable {
    case none, speaker, citation
}

/// Native AppKit scrollable transcript view using a single NSTextView with non-contiguous layout.
/// Replaces hundreds of SwiftUI/AppKit subviews with O(1) views for 120 Hz trackpad scrolling,
/// native cross-paragraph text selection, clickable speaker menus, inline playback, and card highlights.
@MainActor
private struct TranscriptTextView: NSViewRepresentable {
    let paragraphs: [TranscriptParagraph]
    let selection: TranscriptSpeakerSelection
    let highlightedParagraphID: TranscriptParagraph.ID?
    let ended: Bool
    let availableTracks: Set<AudioTrack>
    let activeAudioParagraphID: TranscriptParagraph.ID?
    let canUseAudio: Bool
    let isActiveMeeting: Bool
    let followLiveTranscript: Bool
    let scrollRequest: TranscriptScrollRequest?
    let onConsumeScrollRequest: @MainActor (UUID) -> Void
    let onFollowLiveChanged: @MainActor (Bool) -> Void
    let onOpenSpeakerMenu: @MainActor (TranscriptParagraph, NSView, NSRect) -> Void
    let onTogglePlayback: @MainActor (TranscriptParagraph) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: isActiveMeeting ? 68 : 8, right: 0)

        let textView = TranscriptNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.linkTextAttributes = [:]
        textView.setAccessibilityLabel("Transcript")
        textView.onAppearanceChange = { [weak coordinator = context.coordinator] in
            coordinator?.handleAppearanceChange()
        }

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        context.coordinator.attach(scrollView: scrollView, textView: textView)
        updateNSView(scrollView, context: context)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.sync(from: self, scrollView: scrollView)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        SpeakerPopoverPresenter.close()
    }

    final class TranscriptNSTextView: NSTextView {
        struct HighlightSpan: Equatable {
            let range: NSRange
            let kind: TranscriptRowHighlight
        }

        var highlightSpans: [HighlightSpan] = []
        var onAppearanceChange: (() -> Void)?

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onAppearanceChange?()
        }

        override func drawBackground(in rect: NSRect) {
            super.drawBackground(in: rect)
            guard !highlightSpans.isEmpty, let layoutManager, let textContainer else { return }
            let storageLength = textStorage?.length ?? 0
            guard storageLength > 0 else { return }
            let origin = textContainerOrigin
            let totalWidth = max(0, bounds.width)
            guard totalWidth > 4 else { return }

            // Only query glyph bounds for spans intersecting the visible dirty rect so non-contiguous
            // layout never forces eager layout of offscreen paragraphs during scrolling.
            let containerRect = rect.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 0, dy: -12)
            let visibleGlyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: containerRect,
                                                             in: textContainer)
            let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange,
                                                                actualGlyphRange: nil)
            guard visibleCharRange.length > 0 else { return }

            // Binary-search to the first span overlapping the visible range so both span lookup
            // and glyph layout stay O(log N + visible) without forcing offscreen layout.
            let visibleStart = visibleCharRange.location
            let visibleEnd = NSMaxRange(visibleCharRange)
            var low = 0
            var high = highlightSpans.count
            while low < high {
                let mid = (low + high) / 2
                if NSMaxRange(highlightSpans[mid].range) <= visibleStart {
                    low = mid + 1
                } else {
                    high = mid
                }
            }

            var index = low
            while index < highlightSpans.count {
                let span = highlightSpans[index]
                index += 1
                if span.range.location >= visibleEnd { break }
                guard span.range.location != NSNotFound,
                      span.range.location + span.range.length <= storageLength,
                      NSIntersectionRange(span.range, visibleCharRange).length > 0 else { continue }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: span.range, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
                var bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                bounding.origin.x = 0
                bounding.origin.y += origin.y - 5
                bounding.size.width = totalWidth
                bounding.size.height += 10
                guard bounding.intersects(rect) else { continue }

                let fillColor: NSColor
                let barColor: NSColor
                let barWidth: CGFloat
                switch span.kind {
                case .citation:
                    fillColor = NSColor(ListenTokens.citationPulse)
                    barColor = NSColor(ListenTokens.citationEdge)
                    barWidth = 2.5
                case .speaker:
                    fillColor = NSColor(ListenTokens.speakerHighlightFill)
                    barColor = NSColor(ListenTokens.speakerHighlightEdge)
                    barWidth = 2.0
                case .none:
                    continue
                }

                NSGraphicsContext.saveGraphicsState()
                let cardPath = NSBezierPath(roundedRect: bounding, xRadius: 10, yRadius: 10)
                cardPath.addClip()
                fillColor.setFill()
                cardPath.fill()
                barColor.setFill()
                NSRect(x: bounding.minX, y: bounding.minY, width: barWidth, height: bounding.height).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private struct ContentKey: Equatable {
            let paragraphs: [TranscriptParagraph]
            let activeSpeakerID: String?
            let mode: TranscriptSpeakerMode
            let highlightedForDimming: TranscriptParagraph.ID?
            let ended: Bool
            let availableTracks: Set<AudioTrack>
            let activeAudioParagraphID: TranscriptParagraph.ID?
            let canUseAudio: Bool
            let appearanceName: NSAppearance.Name
        }

        private weak var scrollView: NSScrollView?
        private weak var textView: TranscriptNSTextView?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        private var currentView: TranscriptTextView?
        private var lastContentKey: ContentKey?
        private var lastParagraphCount = 0
        private var lastParagraphIDs: [TranscriptParagraph.ID] = []
        private var lastParagraphRanges: [TranscriptParagraph.ID: NSRange] = [:]
        private var paragraphsByID: [TranscriptParagraph.ID: TranscriptParagraph] = [:]
        private var lastHandledScrollToken: UUID?
        private var isUserScrolling = false
        private var isSyncingStorage = false
        private var lastClipSize: CGSize = .zero
        private var nextScrollAnimationToken: UInt64 = 0
        private var activeScrollAnimationToken: UInt64?

        private var isProgrammaticScroll: Bool {
            isSyncingStorage || activeScrollAnimationToken != nil
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(scrollView: NSScrollView, textView: TranscriptNSTextView) {
            self.scrollView = scrollView
            self.textView = textView
            self.lastClipSize = scrollView.contentView.frame.size

            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.isUserScrolling = true }
            })
            observers.append(center.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isUserScrolling = false
                    self.updateLiveFollowFromScrollPosition()
                }
            })
            observers.append(center.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView = self.scrollView,
                          !self.isProgrammaticScroll, !self.isUserScrolling else { return }
                    // Ignore passive bounds changes from window/pane resize or text reflow.
                    let currentSize = scrollView.contentView.frame.size
                    if currentSize != self.lastClipSize {
                        self.lastClipSize = currentSize
                        return
                    }
                    guard self.isExplicitScrollEvent(NSApp.currentEvent, in: scrollView) else { return }
                    self.updateLiveFollowFromScrollPosition()
                }
            })
            observers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView = self.scrollView else { return }
                    self.lastClipSize = scrollView.contentView.frame.size
                    if let textView = self.textView {
                        self.syncTextViewWidth(in: scrollView, textView: textView)
                    }
                    guard let view = self.currentView,
                          view.isActiveMeeting, view.followLiveTranscript,
                          !self.isUserScrolling, !self.isProgrammaticScroll else { return }
                    self.scrollToBottom(animated: false)
                }
            })
        }

        private func syncTextViewWidth(in scrollView: NSScrollView, textView: TranscriptNSTextView) {
            let targetWidth = scrollView.contentSize.width
            guard targetWidth > 1 else { return }
            var changed = false
            if abs(textView.frame.width - targetWidth) > 0.5 {
                let targetHeight = textView.frame.height < 1 ? scrollView.contentSize.height : textView.frame.height
                textView.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
                changed = true
            }
            if let textContainer = textView.textContainer,
               abs(textContainer.containerSize.width - targetWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
                changed = true
            }
            if changed {
                textView.needsDisplay = true
            }
        }

        private func isExplicitScrollEvent(_ event: NSEvent?, in scrollView: NSScrollView) -> Bool {
            guard let event, !scrollView.inLiveResize, !(scrollView.window?.inLiveResize ?? false) else {
                return false
            }
            switch event.type {
            case .leftMouseDragged, .leftMouseUp:
                guard event.window === scrollView.window else { return false }
                if let scroller = scrollView.verticalScroller {
                    let scrollerPoint = scroller.convert(event.locationInWindow, from: nil)
                    if scroller.bounds.insetBy(dx: -16, dy: -16).contains(scrollerPoint) {
                        return true
                    }
                }
                let point = scrollView.convert(event.locationInWindow, from: nil)
                // Accept drag-scrolling inside the text/scroller area, excluding the left pane-divider edge.
                return point.x >= 4 && scrollView.bounds.insetBy(dx: 0, dy: -24).contains(point)
            case .keyDown:
                guard let responder = scrollView.window?.firstResponder as? NSView,
                      let textView else { return false }
                return responder === textView || responder.isDescendant(of: scrollView)
            default:
                return false
            }
        }

        func handleAppearanceChange() {
            guard let view = currentView, let scrollView else { return }
            lastContentKey = nil
            sync(from: view, scrollView: scrollView)
        }

        func sync(from view: TranscriptTextView, scrollView: NSScrollView) {
            currentView = view
            guard let textView else { return }

            let desiredBottomInset: CGFloat = view.isActiveMeeting ? 68 : 8
            if scrollView.contentInsets.bottom != desiredBottomInset {
                scrollView.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: desiredBottomInset, right: 0)
            }
            syncTextViewWidth(in: scrollView, textView: textView)

            let dimmingExcludesCitation = view.selection.isActive && view.selection.mode == .highlight
                ? view.highlightedParagraphID : nil
            let contentKey = ContentKey(
                paragraphs: view.paragraphs,
                activeSpeakerID: view.selection.activeSpeakerID,
                mode: view.selection.mode,
                highlightedForDimming: dimmingExcludesCitation,
                ended: view.ended,
                availableTracks: view.availableTracks,
                activeAudioParagraphID: view.activeAudioParagraphID,
                canUseAudio: view.canUseAudio,
                appearanceName: textView.effectiveAppearance.name
            )

            let previousCount = lastParagraphCount
            let previousIDs = lastParagraphIDs
            let contentChanged = contentKey != lastContentKey
            let willAutoFollowBottom = contentChanged
                && view.isActiveMeeting
                && view.followLiveTranscript
                && !isUserScrolling
                && view.paragraphs.count >= previousCount
                && (view.scrollRequest == nil || view.scrollRequest?.token == lastHandledScrollToken)

            if contentChanged {
                let savedOrigin = scrollView.contentView.bounds.origin
                let scrollAnchor = willAutoFollowBottom
                    ? nil
                    : captureScrollAnchor(in: scrollView, textView: textView)
                let previousString = (textView.textStorage?.string ?? "") as NSString
                let savedSelections: [(NSRange, String)] = textView.selectedRanges.compactMap { value in
                    let r = value.rangeValue
                    guard r.location != NSNotFound, NSMaxRange(r) <= previousString.length else { return nil }
                    return (r, r.length > 0 ? previousString.substring(with: r) : "")
                }
                let newIDs = view.paragraphs.map(\.id)
                let isSameOrAppendOnly = newIDs == previousIDs
                    || (!previousIDs.isEmpty && newIDs.count > previousIDs.count && newIDs.starts(with: previousIDs))
                let built = buildAttributedTranscript(for: view, in: textView)
                lastParagraphRanges = built.ranges
                paragraphsByID = Dictionary(uniqueKeysWithValues: view.paragraphs.map { ($0.id, $0) })
                lastContentKey = contentKey
                lastParagraphCount = view.paragraphs.count
                lastParagraphIDs = newIDs

                isSyncingStorage = true
                textView.textStorage?.setAttributedString(built.attributed)
                let newString = built.attributed.string as NSString
                if isSameOrAppendOnly {
                    let preserved = savedSelections.compactMap { range, text -> NSValue? in
                        guard NSMaxRange(range) <= newString.length else { return nil }
                        if range.length > 0, newString.substring(with: range) != text { return nil }
                        return NSValue(range: range)
                    }
                    textView.selectedRanges = preserved.isEmpty
                        ? [NSValue(range: NSRange(location: 0, length: 0))]
                        : preserved
                } else {
                    textView.selectedRanges = [NSValue(range: NSRange(location: 0, length: 0))]
                }
                if !willAutoFollowBottom {
                    restoreScrollPosition(anchor: scrollAnchor, fallbackOrigin: savedOrigin,
                                          in: scrollView, textView: textView)
                }
                isSyncingStorage = false
            }

            let spans = computeHighlightSpans(for: view)
            if textView.highlightSpans != spans {
                textView.highlightSpans = spans
                textView.needsDisplay = true
            }

            if let request = view.scrollRequest, request.token != lastHandledScrollToken {
                lastHandledScrollToken = request.token
                let token = request.token
                DispatchQueue.main.async { [weak self] in
                    self?.currentView?.onConsumeScrollRequest(token)
                }
                switch request.command {
                case .bottom(let animated):
                    scrollToBottom(animated: animated)
                case .paragraph(let id, let animated):
                    scrollToParagraph(id, animated: animated)
                }
            } else if contentChanged,
                      view.isActiveMeeting,
                      view.followLiveTranscript,
                      !isUserScrolling,
                      view.paragraphs.count >= previousCount {
                scrollToBottom(animated: false)
            }
        }

        private func maximumScrollY(in scrollView: NSScrollView, textView: NSTextView) -> CGFloat {
            let minY = -scrollView.contentInsets.top
            let contentHeight: CGFloat
            if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
                contentHeight = max(textView.bounds.height,
                                    layoutManager.usedRect(for: textContainer).height + textView.textContainerInset.height * 2)
            } else {
                contentHeight = textView.bounds.height
            }
            return max(minY, contentHeight - scrollView.contentView.bounds.height + scrollView.contentInsets.bottom)
        }

        private func updateLiveFollowFromScrollPosition() {
            guard let view = currentView, view.isActiveMeeting,
                  let scrollView, let textView else { return }
            let maxY = maximumScrollY(in: scrollView, textView: textView)
            let remaining = maxY - scrollView.contentView.bounds.origin.y
            let atBottom = remaining <= 24
            if atBottom != view.followLiveTranscript {
                view.onFollowLiveChanged(atBottom)
            }
        }

        private struct ScrollAnchor {
            let paragraphID: TranscriptParagraph.ID
            let offsetWithinParagraph: CGFloat
        }

        private func captureScrollAnchor(in scrollView: NSScrollView, textView: NSTextView) -> ScrollAnchor? {
            guard !lastParagraphIDs.isEmpty,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let minY = -scrollView.contentInsets.top
            guard visibleRect.origin.y > minY + 1 else { return nil }
            let origin = textView.textContainerOrigin
            let topContainerRect = NSRect(
                x: 0,
                y: max(0, visibleRect.origin.y - origin.y),
                width: max(1, textContainer.containerSize.width),
                height: max(24, visibleRect.height)
            )
            let visibleGlyphs = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: topContainerRect,
                                                         in: textContainer)
            let visibleChars = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
            guard visibleChars.length > 0 else { return nil }
            let targetLocation = visibleChars.location

            // Binary-search lastParagraphIDs (ordered by ascending range.location) for the anchor paragraph.
            var low = 0
            var high = lastParagraphIDs.count
            while low < high {
                let mid = (low + high) / 2
                let range = lastParagraphRanges[lastParagraphIDs[mid]] ?? NSRange(location: 0, length: 0)
                if NSMaxRange(range) <= targetLocation {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            guard low < lastParagraphIDs.count else { return nil }
            let anchorID = lastParagraphIDs[low]
            guard let range = lastParagraphRanges[anchorID] else { return nil }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return nil }
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            let paragraphTopY = rect.minY + origin.y
            return ScrollAnchor(paragraphID: anchorID, offsetWithinParagraph: visibleRect.origin.y - paragraphTopY)
        }

        private func restoreScrollPosition(anchor: ScrollAnchor?, fallbackOrigin: NSPoint,
                                           in scrollView: NSScrollView, textView: NSTextView) {
            let minY = -scrollView.contentInsets.top
            var targetY = fallbackOrigin.y
            if let anchor, let range = lastParagraphRanges[anchor.paragraphID],
               let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
                // Non-contiguous-safe: lay out only the anchored paragraph's character range, never from y=0.
                layoutManager.ensureLayout(forCharacterRange: range)
                let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                if glyphRange.length > 0 {
                    let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                    targetY = rect.minY + textView.textContainerOrigin.y + anchor.offsetWithinParagraph
                }
            } else if fallbackOrigin.y > minY,
                      let layoutManager = textView.layoutManager,
                      let textContainer = textView.textContainer {
                let viewportRect = NSRect(x: 0, y: max(0, fallbackOrigin.y - textView.textContainerOrigin.y),
                                          width: max(1, textContainer.containerSize.width),
                                          height: max(1, scrollView.contentView.bounds.height))
                layoutManager.ensureLayout(forBoundingRect: viewportRect, in: textContainer)
            }
            let maxY = maximumScrollY(in: scrollView, textView: textView)
            let clamped = NSPoint(x: 0, y: min(max(minY, targetY), maxY))
            if scrollView.contentView.bounds.origin != clamped {
                scrollView.contentView.scroll(to: clamped)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        private func scrollToBottom(animated: Bool) {
            guard let scrollView, let textView, let layoutManager = textView.layoutManager else { return }
            let length = textView.textStorage?.length ?? 0
            if length > 0 {
                layoutManager.ensureLayout(forCharacterRange: NSRange(location: max(0, length - 1), length: 1))
            }
            let targetY = maximumScrollY(in: scrollView, textView: textView)
            scrollClipView(toY: targetY, animated: animated)
        }

        private func scrollToParagraph(_ id: TranscriptParagraph.ID, animated: Bool) {
            guard let range = lastParagraphRanges[id], let scrollView, let textView,
                  let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
            layoutManager.ensureLayout(forCharacterRange: range)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            let visibleHeight = scrollView.contentView.bounds.height
            let minY = -scrollView.contentInsets.top
            let centeredY = rect.midY + textView.textContainerOrigin.y - visibleHeight / 2
            let maxY = maximumScrollY(in: scrollView, textView: textView)
            let targetY = min(max(minY, centeredY), maxY)
            scrollClipView(toY: targetY, animated: animated)
        }

        private func scrollClipView(toY targetY: CGFloat, animated: Bool) {
            guard let scrollView else { return }
            let clipView = scrollView.contentView
            let destination = NSPoint(x: 0, y: targetY)
            if animated {
                nextScrollAnimationToken &+= 1
                let token = nextScrollAnimationToken
                activeScrollAnimationToken = token
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    clipView.animator().setBoundsOrigin(destination)
                }, completionHandler: { [weak self, weak scrollView] in
                    Task { @MainActor in
                        if let scrollView { scrollView.reflectScrolledClipView(scrollView.contentView) }
                        if self?.activeScrollAnimationToken == token {
                            self?.activeScrollAnimationToken = nil
                        }
                    }
                })
            } else {
                activeScrollAnimationToken = nil
                isSyncingStorage = true
                clipView.scroll(to: destination)
                scrollView.reflectScrolledClipView(clipView)
                isSyncingStorage = false
            }
        }

        private func computeHighlightSpans(for view: TranscriptTextView) -> [TranscriptNSTextView.HighlightSpan] {
            var spans: [TranscriptNSTextView.HighlightSpan] = []
            for paragraph in view.paragraphs {
                guard let range = lastParagraphRanges[paragraph.id] else { continue }
                let isCitation = view.highlightedParagraphID == paragraph.id
                let isFocused = view.selection.isActive && view.selection.focusedParagraphID == paragraph.id
                let isSpeakerMatch = view.selection.isActive
                    && view.selection.mode == .highlight
                    && view.selection.isMatching(paragraph)
                let kind: TranscriptRowHighlight =
                    (isCitation || isFocused) ? .citation
                    : isSpeakerMatch ? .speaker : .none
                if kind != .none {
                    spans.append(.init(range: range, kind: kind))
                }
            }
            return spans
        }

        private func buildAttributedTranscript(
            for view: TranscriptTextView,
            in textView: NSTextView
        ) -> (attributed: NSAttributedString, ranges: [TranscriptParagraph.ID: NSRange]) {
            var built = NSMutableAttributedString()
            var ranges: [TranscriptParagraph.ID: NSRange] = [:]
            ranges.reserveCapacity(view.paragraphs.count)

            textView.effectiveAppearance.performAsCurrentDrawingAppearance {
                built = NSMutableAttributedString()
                let speakerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
                let timestampFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
                let bodyFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)

                let headerStyle = NSMutableParagraphStyle()
                headerStyle.firstLineHeadIndent = 8
                headerStyle.headIndent = 8
                headerStyle.tailIndent = -8
                headerStyle.paragraphSpacing = 4

                let bodyStyle = NSMutableParagraphStyle()
                bodyStyle.firstLineHeadIndent = 8
                bodyStyle.headIndent = 8
                bodyStyle.tailIndent = -8
                bodyStyle.lineSpacing = 4.5
                bodyStyle.paragraphSpacing = 18

                let lastBodyStyle = bodyStyle.mutableCopy() as! NSMutableParagraphStyle
                lastBodyStyle.paragraphSpacing = 4

                let lastIndex = view.paragraphs.count - 1
                for (index, paragraph) in view.paragraphs.enumerated() {
                    let startLocation = built.length
                    let isCitation = view.highlightedParagraphID == paragraph.id
                    let dimmed = view.selection.isActive
                        && view.selection.mode == .highlight
                        && !view.selection.isMatching(paragraph)
                        && !isCitation
                    let alpha: CGFloat = dimmed ? 0.55 : 1.0

                    let speakerColor = (paragraph.speaker == "Me" ? NSColor.controlAccentColor : NSColor.labelColor)
                        .withAlphaComponent(alpha)
                    let secondaryColor = NSColor.secondaryLabelColor.withAlphaComponent(alpha)
                    let bodyColor = NSColor.labelColor.withAlphaComponent(alpha)

                    let speakerURL = Self.actionURL(action: "speaker", paragraphID: paragraph.id)
                    let speakerTooltip = "Click to filter, highlight, assign a speaker name, or save a voice sample"
                    var speakerAttrs: [NSAttributedString.Key: Any] = [
                        .font: speakerFont,
                        .foregroundColor: speakerColor,
                        .paragraphStyle: headerStyle,
                        .toolTip: speakerTooltip,
                    ]
                    if let speakerURL { speakerAttrs[.link] = speakerURL }
                    built.append(NSAttributedString(string: paragraph.speaker + " ", attributes: speakerAttrs))

                    if let chevron = Self.symbolAttachment(name: "chevron.down", pointSize: 8, weight: .semibold,
                                                           color: secondaryColor, yOffset: -0.5,
                                                           accessibilityDescription: "Speaker options") {
                        let chevronAttr = NSMutableAttributedString(attachment: chevron)
                        var attrs: [NSAttributedString.Key: Any] = [
                            .paragraphStyle: headerStyle,
                            .toolTip: speakerTooltip,
                        ]
                        if let speakerURL { attrs[.link] = speakerURL }
                        chevronAttr.addAttributes(attrs, range: NSRange(location: 0, length: chevronAttr.length))
                        built.append(chevronAttr)
                    }

                    built.append(NSAttributedString(
                        string: "  \(elapsedTimestamp(paragraph.startSec))",
                        attributes: [
                            .font: timestampFont,
                            .foregroundColor: secondaryColor,
                            .paragraphStyle: headerStyle,
                        ]
                    ))

                    let hasAudio = view.ended && view.availableTracks.contains(paragraph.track)
                    if hasAudio {
                        let isPlaying = view.activeAudioParagraphID == paragraph.id
                        let playLabel = isPlaying ? "Stop playback" : "Play this turn's audio"
                        let iconColor = (isPlaying ? NSColor.controlAccentColor : NSColor.secondaryLabelColor)
                            .withAlphaComponent(view.canUseAudio ? alpha : alpha * 0.4)
                        if let playAttach = Self.symbolAttachment(
                            name: isPlaying ? "stop.fill" : "play.fill",
                            pointSize: 9.5,
                            weight: .semibold,
                            color: iconColor,
                            yOffset: -1.0,
                            accessibilityDescription: playLabel
                        ) {
                            built.append(NSAttributedString(string: "  ", attributes: [.paragraphStyle: headerStyle]))
                            let playAttr = NSMutableAttributedString(attachment: playAttach)
                            var playAttrs: [NSAttributedString.Key: Any] = [
                                .paragraphStyle: headerStyle,
                                .toolTip: playLabel,
                            ]
                            if view.canUseAudio, let playURL = Self.actionURL(action: "play", paragraphID: paragraph.id) {
                                playAttrs[.link] = playURL
                            }
                            playAttr.addAttributes(playAttrs, range: NSRange(location: 0, length: playAttr.length))
                            built.append(playAttr)
                        }
                    }

                    built.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: headerStyle]))

                    let paragraphBodyStyle = index == lastIndex ? lastBodyStyle : bodyStyle
                    let suffix = index == lastIndex ? "" : "\n"
                    built.append(NSAttributedString(
                        string: paragraph.text + suffix,
                        attributes: [
                            .font: bodyFont,
                            .foregroundColor: bodyColor,
                            .paragraphStyle: paragraphBodyStyle,
                        ]
                    ))

                    let cardLength = built.length - startLocation - (index == lastIndex ? 0 : 1)
                    ranges[paragraph.id] = NSRange(location: startLocation, length: max(1, cardLength))
                }
            }
            return (built, ranges)
        }

        private struct SymbolCacheKey: Hashable {
            let name: String
            let pointSizeMilli: Int
            let weightRaw: Double
            let rgba: UInt32
            let accessibilityDescription: String
        }

        private static var symbolImageCache: [SymbolCacheKey: NSImage] = [:]

        private static func quantizedRGBA(_ color: NSColor) -> UInt32 {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            let r = UInt32(min(255, max(0, Int((rgb.redComponent * 255).rounded()))))
            let g = UInt32(min(255, max(0, Int((rgb.greenComponent * 255).rounded()))))
            let b = UInt32(min(255, max(0, Int((rgb.blueComponent * 255).rounded()))))
            let a = UInt32(min(255, max(0, Int((rgb.alphaComponent * 255).rounded()))))
            return (r << 24) | (g << 16) | (b << 8) | a
        }

        private static func symbolAttachment(
            name: String,
            pointSize: CGFloat,
            weight: NSFont.Weight,
            color: NSColor,
            yOffset: CGFloat,
            accessibilityDescription: String
        ) -> NSTextAttachment? {
            let cacheKey = SymbolCacheKey(
                name: name,
                pointSizeMilli: Int((pointSize * 1000).rounded()),
                weightRaw: Double(weight.rawValue),
                rgba: quantizedRGBA(color),
                accessibilityDescription: accessibilityDescription
            )
            let tinted: NSImage
            if let cached = symbolImageCache[cacheKey] {
                tinted = cached
            } else {
                let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
                guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)?
                    .withSymbolConfiguration(config) else { return nil }
                let size = symbol.size
                guard size.width > 0, size.height > 0 else { return nil }
                let rendered = NSImage(size: size, flipped: false) { rect in
                    symbol.draw(in: rect)
                    color.set()
                    rect.fill(using: .sourceIn)
                    return true
                }
                rendered.accessibilityDescription = accessibilityDescription
                if symbolImageCache.count >= 64 {
                    symbolImageCache.removeAll(keepingCapacity: true)
                }
                symbolImageCache[cacheKey] = rendered
                tinted = rendered
            }
            let size = tinted.size
            let attachment = NSTextAttachment()
            attachment.image = tinted
            attachment.bounds = CGRect(x: 0, y: yOffset, width: size.width, height: size.height)
            return attachment
        }

        private static func actionURL(action: String, paragraphID: String) -> URL? {
            var components = URLComponents()
            components.scheme = "listen-transcript"
            components.host = action
            components.queryItems = [URLQueryItem(name: "id", value: paragraphID)]
            return components.url
        }

        nonisolated func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let direct = link as? URL {
                url = direct
            } else if let str = link as? String {
                url = URL(string: str)
            } else {
                url = nil
            }
            guard let url, url.scheme == "listen-transcript",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let id = components.queryItems?.first(where: { $0.name == "id" })?.value else {
                return false
            }
            let action = url.host
            MainActor.assumeIsolated {
                guard let view = self.currentView, let paragraph = self.paragraphsByID[id] else { return }
                if action == "speaker" {
                    let anchorRect = Self.anchorRect(forCharIndex: charIndex, in: textView)
                    view.onOpenSpeakerMenu(paragraph, textView, anchorRect)
                } else if action == "play" {
                    view.onTogglePlayback(paragraph)
                }
            }
            return true
        }

        @MainActor
        private static func anchorRect(forCharIndex charIndex: Int, in textView: NSTextView) -> NSRect {
            if let layoutManager = textView.layoutManager,
               let textContainer = textView.textContainer,
               let storage = textView.textStorage,
               charIndex >= 0, charIndex < storage.length {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
                var rect = layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyphIndex, length: 1),
                    in: textContainer
                )
                rect.origin.x += textView.textContainerOrigin.x
                rect.origin.y += textView.textContainerOrigin.y
                let clamped = rect.intersection(textView.visibleRect)
                if !clamped.isNull, clamped.width > 0, clamped.height > 0 {
                    return clamped
                }
                if rect.width > 0, rect.height > 0 {
                    return rect
                }
            }
            if let window = textView.window {
                let point = textView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                return NSRect(x: point.x, y: point.y, width: 1, height: 1)
            }
            return NSRect(x: textView.visibleRect.minX + 12, y: textView.visibleRect.minY + 12, width: 1, height: 1)
        }
    }
}

/// Presents a transient searchable speaker assignment popover strictly on click so idle/live transcript rows
/// carry zero NSPopUpButton or SwiftUI subviews.
@MainActor
private enum SpeakerPopoverPresenter {
    @MainActor
    private final class PopoverDelegate: NSObject, NSPopoverDelegate {
        func popoverDidClose(_ notification: Notification) {
            guard let closed = notification.object as? NSPopover,
                  SpeakerPopoverPresenter.activePopover === closed else { return }
            SpeakerPopoverPresenter.activePopover = nil
            SpeakerPopoverPresenter.activeDelegate = nil
        }
    }

    private static var activePopover: NSPopover?
    private static var activeDelegate: PopoverDelegate?

    static func close() {
        activePopover?.performClose(nil)
        activePopover = nil
        activeDelegate = nil
    }

    static func present(
        for paragraph: TranscriptParagraph,
        in document: MeetingDocument,
        model: AppModel,
        relativeTo anchorRect: NSRect,
        of sourceView: NSView,
        focusSpeaker: @escaping @MainActor (String, TranscriptSpeakerMode, TranscriptParagraph.ID?) -> Void,
        clearSpeakerFocus: @escaping @MainActor () -> Void
    ) {
        close()
        guard sourceView.window != nil else { return }

        let pickerState = SpeakerPickerState()
        let popover = NSPopover()
        let delegate = PopoverDelegate()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = delegate

        let dismiss: @MainActor () -> Void = { [weak popover] in
            popover?.performClose(nil)
        }
        let rootView = TranscriptSpeakerPopoverView(
            paragraph: paragraph,
            document: document,
            model: model,
            pickerState: pickerState,
            focusSpeaker: focusSpeaker,
            clearSpeakerFocus: clearSpeakerFocus,
            dismiss: dismiss
        )
        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller

        activePopover = popover
        activeDelegate = delegate
        popover.show(relativeTo: anchorRect, of: sourceView, preferredEdge: .maxY)
    }
}

@MainActor
private struct TranscriptSpeakerPopoverView: View {
    let paragraph: TranscriptParagraph
    let document: MeetingDocument
    let model: AppModel
    @Bindable var pickerState: SpeakerPickerState
    let focusSpeaker: @MainActor (String, TranscriptSpeakerMode, TranscriptParagraph.ID?) -> Void
    let clearSpeakerFocus: @MainActor () -> Void
    let dismiss: @MainActor () -> Void

    private var canAssign: Bool {
        model.canLabelSpeakers && !document.editingSpeaker && !document.reanalyzing
            && !document.savingVoiceSample && !model.isFinalizing(document.manifest.meetingID)
            && !(document.manifest.endedAt == nil && model.changingRecording)
    }

    var body: some View {
        let speakerKey = VoiceprintStore.nameKey(paragraph.speaker)
        let isFocusedSpeaker = document.ui.transcriptSpeakerID == speakerKey
        let hasAudio = document.manifest.endedAt != nil && document.availableAudioTracks.contains(paragraph.track)
        let selection = MeetingAudioSelection(track: paragraph.track, startSec: paragraph.startSec,
                                              endSec: paragraph.endSec)
        let canAddSample = hasAudio && paragraph.endSec - paragraph.startSec >= VoiceprintStore.minSpeechDuration
        let matchedSampleTarget = SpeakerPickerFilter.resolvedSampleTarget(for: paragraph.speaker, in: model.people)
        let initialAudioTarget: VoiceSampleTarget = switch matchedSampleTarget {
        case .me: .me
        case .person(let profile): .person(profile.id)
        case nil: .me
        }

        return VStack(alignment: .leading, spacing: 8) {
            if pickerState.savingSampleMode {
                HStack(spacing: 6) {
                    Button {
                        pickerState.query = ""
                        pickerState.savingSampleMode = false
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Back to speaker actions")
                    .accessibilityLabel("Back")
                    Text("Add Turn as Voice Sample")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ListenTokens.inkPrimary)
                    Spacer(minLength: 0)
                }
                SpeakerPickerList(
                    people: model.people,
                    state: pickerState,
                    excludingSpeaker: nil,
                    selfLabel: "Me",
                    enabled: model.canSaveMeetingSample(in: document),
                    onNewPerson: { quickName in
                        dismiss()
                        if let quickName {
                            Task {
                                await model.saveMeetingSample(selection, target: .newPerson,
                                                              name: quickName, in: document)
                            }
                        } else {
                            document.newPersonName = ""
                            document.newPersonAction = .saveSample(selection)
                        }
                    },
                    onSelectSelf: {
                        dismiss()
                        Task { await model.saveMeetingSample(selection, target: .me, in: document) }
                    },
                    onSelectPerson: { person in
                        dismiss()
                        Task { await model.saveMeetingSample(selection, target: .person(person.id), in: document) }
                    }
                )
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    if isFocusedSpeaker {
                        if document.ui.transcriptSpeakerMode == .only {
                            actionRow("Highlight in Full Transcript", symbol: "magnifyingglass") {
                                dismiss()
                                focusSpeaker(paragraph.speaker, .highlight, paragraph.id)
                            }
                        } else {
                            actionRow("Show Only \(paragraph.speaker)", symbol: "line.3.horizontal.decrease.circle") {
                                dismiss()
                                focusSpeaker(paragraph.speaker, .only, paragraph.id)
                            }
                        }
                        actionRow("Clear Speaker Filter", symbol: "xmark.circle") {
                            dismiss()
                            clearSpeakerFocus()
                        }
                    } else {
                        actionRow("Highlight All by \(paragraph.speaker)", symbol: "magnifyingglass") {
                            dismiss()
                            focusSpeaker(paragraph.speaker, .highlight, paragraph.id)
                        }
                        actionRow("Show Only \(paragraph.speaker)", symbol: "line.3.horizontal.decrease.circle") {
                            dismiss()
                            focusSpeaker(paragraph.speaker, .only, paragraph.id)
                        }
                    }
                }

                Divider()

                Text("Assign Speaker")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ListenTokens.inkSecondary)

                SpeakerPickerList(
                    people: model.people,
                    state: pickerState,
                    excludingSpeaker: paragraph.speaker,
                    selfLabel: "This is Me",
                    enabled: canAssign,
                    onNewPerson: { quickName in
                        dismiss()
                        document.ui.activeParticipantChip = nil
                        if let quickName {
                            Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, newName: quickName) }
                        } else {
                            document.newPersonName = ""
                            document.newPersonAction = .assignSpeaker(paragraph.speakerGroup)
                        }
                    },
                    onSelectSelf: {
                        dismiss()
                        document.ui.activeParticipantChip = nil
                        Task { await model.labelSpeaker(paragraph.speakerGroup, in: document) }
                    },
                    onSelectPerson: { person in
                        dismiss()
                        document.ui.activeParticipantChip = nil
                        Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, person: person) }
                    }
                )

                if hasAudio {
                    Divider()
                    VStack(alignment: .leading, spacing: 2) {
                        actionRow("Open in Audio & Voice Samples…", symbol: "waveform",
                                  enabled: model.canUseMeetingAudio(in: document)) {
                            dismiss()
                            model.openAudioSamples(in: document, selection: selection, initialTarget: initialAudioTarget)
                        }
                        if canAddSample {
                            if let matchedSampleTarget {
                                actionRow("Add Voice Sample for \(matchedSampleTarget.displayName)",
                                          symbol: "person.wave.2",
                                          enabled: model.canSaveMeetingSample(in: document)) {
                                    dismiss()
                                    Task {
                                        await model.saveMeetingSample(selection, target: initialAudioTarget, in: document)
                                    }
                                }
                                actionRow("Add Voice Sample for Another Person…",
                                          symbol: "person.badge.plus",
                                          trailingChevron: true,
                                          enabled: model.canSaveMeetingSample(in: document)) {
                                    pickerState.query = ""
                                    pickerState.savingSampleMode = true
                                }
                            } else {
                                actionRow("Add Turn as Voice Sample", symbol: "person.wave.2",
                                          trailingChevron: true,
                                          enabled: model.canSaveMeetingSample(in: document)) {
                                    pickerState.query = ""
                                    pickerState.savingSampleMode = true
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 268, alignment: .leading)
    }

    private func actionRow(
        _ title: String,
        symbol: String,
        trailingChevron: Bool = false,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        let rowID = "__action__\(title)"
        let hovered = pickerState.hoveredRowID == rowID
        return Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if trailingChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ListenTokens.inkTertiary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                hovered ? ListenTokens.well : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { inside in
            if inside { pickerState.hoveredRowID = rowID }
            else if pickerState.hoveredRowID == rowID { pickerState.hoveredRowID = nil }
        }
    }
}
