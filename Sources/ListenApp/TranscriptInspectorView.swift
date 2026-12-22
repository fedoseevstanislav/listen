import AppKit
import ListenCore
import SwiftUI

/// Isolated transcript inspector view so streaming transcript updates do not re-evaluate WorkspaceView.body,
/// and per-row speaker controls use featherweight buttons with on-demand NSMenu popups instead of
/// instantiating hundreds of AppKit NSPopUpButton views in a non-lazy VStack.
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

        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 10) {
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

                    if isActiveMeeting && !document.followLiveTranscript {
                        Button("Latest", systemImage: "arrow.down") {
                            document.followLiveTranscript = true
                            document.transcriptScrollStart = nil
                            scrollToLatest(proxy, animated: true)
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
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(selection.displayedParagraphs) { paragraph in
                                let isCitationHighlight = ui.highlightedParagraphID == paragraph.id
                                let isFocusedMatch = selection.isActive
                                    && selection.focusedParagraphID == paragraph.id
                                let isSpeakerMatch = selection.isActive
                                    && selection.mode == .highlight
                                    && selection.isMatching(paragraph)
                                let dimmed = selection.isActive
                                    && selection.mode == .highlight
                                    && !selection.isMatching(paragraph)
                                    && !isCitationHighlight
                                let highlight: TranscriptRowHighlight =
                                    (isCitationHighlight || isFocusedMatch) ? .citation
                                    : isSpeakerMatch ? .speaker : .none
                                let hasAudio = ended && availableTracks.contains(paragraph.track)
                                let isPlaying = activeAudioParagraphID == paragraph.id

                                EquatableView(content: TranscriptParagraphRow(
                                    paragraph: paragraph,
                                    highlight: highlight,
                                    dimmed: dimmed,
                                    hasAudio: hasAudio,
                                    isPlaying: isPlaying,
                                    canUseAudio: canUseAudio,
                                    onOpenSpeakerMenu: {
                                        SpeakerMenuPresenter.present(
                                            for: paragraph,
                                            in: document,
                                            model: model,
                                            focusSpeaker: { name, mode, preferred in
                                                focusSpeaker(name, mode: mode, preferredParagraphID: preferred)
                                            },
                                            clearSpeakerFocus: clearSpeakerFocus
                                        )
                                    },
                                    onTogglePlayback: {
                                        model.playMeetingClip(
                                            .init(track: paragraph.track, startSec: paragraph.startSec,
                                                  endSec: paragraph.endSec),
                                            in: document,
                                            paragraphID: paragraph.id
                                        )
                                    }
                                ))
                                .id(paragraph.id)
                            }
                            Color.clear.frame(height: 1).id("transcript-bottom")
                        }
                        .padding(.top, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .scrollIndicators(.visible)
                    .clipped()
                    .modifier(TranscriptScrollTracking(document: document))
                    .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentSize.height }) { _, _ in
                        guard isActiveMeeting, document.followLiveTranscript,
                              document.transcriptScrollStart == nil else { return }
                        scrollToLatest(proxy, animated: false)
                    }
                    .onChange(of: isActiveMeeting, initial: true) {
                        if isActiveMeeting, document.followLiveTranscript,
                           document.transcriptScrollStart == nil {
                            scrollToLatest(proxy, animated: false)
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
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(targetID, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: document.requestedTranscriptParagraphID, initial: true) { _, id in
                        guard let id else { return }
                        document.requestedTranscriptParagraphID = nil
                        guard paragraphs.contains(where: { $0.id == id }) else { return }
                        var revealedFromFilter = false
                        if ui.transcriptSpeakerMode == .only,
                           !selection.displayedParagraphs.contains(where: { $0.id == id }) {
                            ui.transcriptSpeakerMode = .highlight
                            revealedFromFilter = true
                        }
                        document.followLiveTranscript = false
                        if revealedFromFilter {
                            Task { @MainActor in
                                await Task.yield()
                                withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                    proxy.scrollTo(id, anchor: .center)
                                }
                            }
                        } else {
                            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                        withAnimation(ListenMotion.animation(ListenMotion.citationEntrance, reduceMotion: reduceMotion)) {
                            ui.highlightedParagraphID = id
                        }
                        ui.citationPulseID = UUID()
                    }
                    .task(id: ui.citationPulseID) {
                        guard let pulse = ui.citationPulseID else { return }
                        do {
                            try await Task.sleep(for: .milliseconds(reduceMotion ? 1_200 : 340))
                        } catch { return }
                        guard !Task.isCancelled, ui.citationPulseID == pulse else { return }
                        withAnimation(ListenMotion.animation(ListenMotion.citationFade, reduceMotion: reduceMotion)) {
                            ui.highlightedParagraphID = nil
                        }
                    }
                    .onDisappear {
                        document.transcriptScrollStart = nil
                        ui.highlightedParagraphID = nil
                        ui.citationPulseID = nil
                    }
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

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.20)) {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("transcript-bottom", anchor: .bottom)
        }
    }
}

private enum TranscriptRowHighlight: Equatable {
    case none, speaker, citation
}

/// Memoized transcript row so appending new turns skips re-evaluating unchanged earlier paragraphs.
@MainActor
private struct TranscriptParagraphRow: View, Equatable {
    let paragraph: TranscriptParagraph
    let highlight: TranscriptRowHighlight
    let dimmed: Bool
    let hasAudio: Bool
    let isPlaying: Bool
    let canUseAudio: Bool
    let onOpenSpeakerMenu: @MainActor () -> Void
    let onTogglePlayback: @MainActor () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.paragraph == rhs.paragraph
            && lhs.highlight == rhs.highlight
            && lhs.dimmed == rhs.dimmed
            && lhs.hasAudio == rhs.hasAudio
            && lhs.isPlaying == rhs.isPlaying
            && lhs.canUseAudio == rhs.canUseAudio
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Button(action: onOpenSpeakerMenu) {
                    HStack(spacing: 4) {
                        Text(paragraph.speaker)
                            .foregroundStyle(paragraph.speaker == "Me" ? Color.accentColor : Color.primary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .font(.caption.weight(.semibold))
                .accessibilityLabel("Speaker: \(paragraph.speaker)")
                .help("Click to filter, highlight, assign a speaker name, or save a voice sample")

                Text(elapsedTimestamp(paragraph.startSec))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                if hasAudio {
                    Button(isPlaying ? "Stop playback" : "Play this turn's audio",
                           systemImage: isPlaying ? "stop.fill" : "play.fill",
                           action: onTogglePlayback)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(!canUseAudio)
                        .help(isPlaying ? "Stop playback" : "Play this turn's audio")
                }
            }
            Text(paragraph.text)
                .font(.system(size: 13.5))
                .lineSpacing(4.5)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(dimmed ? 0.55 : 1)
        .background {
            if highlight == .citation {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                shape.fill(ListenTokens.citationPulse)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(ListenTokens.citationEdge).frame(width: 2.5)
                    }
                    .clipShape(shape)
                    .transition(.opacity)
            } else if highlight == .speaker {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                shape.fill(ListenTokens.speakerHighlightFill)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(ListenTokens.speakerHighlightEdge).frame(width: 2)
                    }
                    .clipShape(shape)
                    .transition(.opacity)
            }
        }
    }
}

/// Builds and presents a native AppKit NSMenu strictly on click so idle/live transcript rows carry zero
/// NSPopUpButton views or Auto Layout constraints.
@MainActor
private enum SpeakerMenuPresenter {
    @MainActor
    private final class ActionMenuItem: NSMenuItem {
        private let handler: @MainActor () -> Void

        init(title: String, symbol: String? = nil, enabled: Bool = true, toolTip: String? = nil,
             handler: @escaping @MainActor () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(invoke), keyEquivalent: "")
            self.target = self // NSMenuItem.target is weak; no retain cycle.
            self.isEnabled = enabled
            self.toolTip = toolTip
            if let symbol {
                self.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

        @MainActor @objc private func invoke() {
            handler()
        }
    }

    static func present(
        for paragraph: TranscriptParagraph,
        in document: MeetingDocument,
        model: AppModel,
        focusSpeaker: @escaping @MainActor (String, TranscriptSpeakerMode, TranscriptParagraph.ID?) -> Void,
        clearSpeakerFocus: @escaping @MainActor () -> Void
    ) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let speakerKey = VoiceprintStore.nameKey(paragraph.speaker)
        let isFocusedSpeaker = document.ui.transcriptSpeakerID == speakerKey
        if isFocusedSpeaker {
            if document.ui.transcriptSpeakerMode == .only {
                menu.addItem(ActionMenuItem(title: "Highlight in Full Transcript", symbol: "magnifyingglass") {
                    focusSpeaker(paragraph.speaker, .highlight, paragraph.id)
                })
            } else {
                menu.addItem(ActionMenuItem(title: "Show Only \(paragraph.speaker)",
                                            symbol: "line.3.horizontal.decrease.circle") {
                    focusSpeaker(paragraph.speaker, .only, paragraph.id)
                })
            }
            menu.addItem(ActionMenuItem(title: "Clear Speaker Filter", symbol: "xmark.circle") {
                clearSpeakerFocus()
            })
        } else {
            menu.addItem(ActionMenuItem(title: "Highlight All by \(paragraph.speaker)", symbol: "magnifyingglass") {
                focusSpeaker(paragraph.speaker, .highlight, paragraph.id)
            })
            menu.addItem(ActionMenuItem(title: "Show Only \(paragraph.speaker)",
                                        symbol: "line.3.horizontal.decrease.circle") {
                focusSpeaker(paragraph.speaker, .only, paragraph.id)
            })
        }

        menu.addItem(.separator())

        let canAssign = model.canLabelSpeakers && !document.editingSpeaker && !document.reanalyzing
            && !document.savingVoiceSample && !model.isFinalizing(document.manifest.meetingID)
            && !(document.manifest.endedAt == nil && model.changingRecording)
        let selfName = model.people.first(where: \.isSelf)?.displayName
        if paragraph.speaker != "Me" && paragraph.speaker != selfName {
            menu.addItem(ActionMenuItem(title: "This is Me", enabled: canAssign,
                                        toolTip: "Assign this speaker to your Me profile") {
                document.ui.activeParticipantChip = nil
                Task { await model.labelSpeaker(paragraph.speakerGroup, in: document) }
            })
        }
        for person in model.people where !person.isSelf && person.displayName != paragraph.speaker {
            menu.addItem(ActionMenuItem(title: person.displayName, enabled: canAssign,
                                        toolTip: "Assign this speaker to \(person.displayName)") {
                document.ui.activeParticipantChip = nil
                Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, person: person) }
            })
        }
        menu.addItem(ActionMenuItem(title: "New Person…", enabled: canAssign,
                                    toolTip: "Create a People profile and assign this speaker to it") {
            document.ui.activeParticipantChip = nil
            document.newPersonName = ""
            document.newPersonAction = .assignSpeaker(paragraph.speakerGroup)
        })

        let hasAudio = document.manifest.endedAt != nil && document.availableAudioTracks.contains(paragraph.track)
        if hasAudio {
            menu.addItem(.separator())
            let selection = MeetingAudioSelection(track: paragraph.track, startSec: paragraph.startSec,
                                                  endSec: paragraph.endSec)
            menu.addItem(ActionMenuItem(title: "Open in Audio & Voice Samples…", symbol: "waveform",
                                        enabled: model.canUseMeetingAudio(in: document),
                                        toolTip: "Open this turn’s audio and selection bounds") {
                model.openAudioSamples(in: document, selection: selection)
            })
            if paragraph.endSec - paragraph.startSec >= VoiceprintStore.minSpeechDuration {
                let sampleRoot = NSMenuItem(title: "Add Turn as Voice Sample", action: nil, keyEquivalent: "")
                let canSave = model.canSaveMeetingSample(in: document)
                sampleRoot.isEnabled = canSave
                sampleRoot.toolTip = "Save audio from this turn to improve speaker identification"
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                submenu.addItem(ActionMenuItem(title: "This is Me", enabled: canSave,
                                               toolTip: "Save this turn to your Me profile") {
                    Task { await model.saveMeetingSample(selection, target: .me, in: document) }
                })
                for person in model.people where !person.isSelf {
                    submenu.addItem(ActionMenuItem(title: person.displayName, enabled: canSave,
                                                   toolTip: "Save this turn to \(person.displayName)’s profile") {
                        Task { await model.saveMeetingSample(selection, target: .person(person.id), in: document) }
                    })
                }
                submenu.addItem(ActionMenuItem(title: "New Person…", enabled: canSave,
                                               toolTip: "Create a People profile from this voice sample") {
                    document.newPersonName = ""
                    document.newPersonAction = .saveSample(selection)
                })
                sampleRoot.submenu = submenu
                menu.addItem(sampleRoot)
            }
        }

        let location = popupLocation()
        menu.popUp(positioning: nil, at: location, in: nil)
    }

    private static func popupLocation() -> NSPoint {
        if let event = NSApp.currentEvent,
           event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .rightMouseDown {
            return NSEvent.mouseLocation
        }
        if let frame = NSApp.keyWindow?.frame {
            return NSPoint(x: frame.midX, y: frame.midY)
        }
        return NSEvent.mouseLocation
    }
}

struct TranscriptScrollTracking: ViewModifier {
    let document: MeetingDocument

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.onScrollPhaseChange { _, phase, context in
                let geometry = context.geometry
                if phase == .interacting {
                    document.transcriptScrollStart = geometry.contentOffset.y
                } else if phase == .idle {
                    defer { document.transcriptScrollStart = nil }
                    guard document.transcriptScrollStart != nil else { return }
                    let remaining = geometry.contentSize.height - geometry.visibleRect.maxY
                    document.followLiveTranscript = remaining <= 24
                } else if phase == .animating {
                    document.transcriptScrollStart = nil
                }
            }
        } else {
            content
        }
    }
}
