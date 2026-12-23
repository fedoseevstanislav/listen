import ListenCore
import SwiftUI

struct AudioSamplesSheet: View {
    let model: AppModel
    let document: MeetingDocument
    @Bindable var draft: AudioSampleDraft
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var player: MeetingAudioPlayer { model.audioPlayer }
    private var validSelection: Bool {
        (try? AudioClipRange(startSec: draft.startSec, endSec: draft.endSec,
                             totalDurationSec: player.duration)) != nil
    }

    var body: some View {
        @Bindable var ui = document.ui
        let canPlay = model.canUseMeetingAudio(in: document) && player.duration > 0
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedDuration = max(0, draft.endSec - draft.startSec)
        let offersPlaybackShortcuts = draft.target != .newPerson && !draft.showingTargetPicker

        return VStack(alignment: .leading, spacing: 14) {
            Text("Audio & Voice Samples")
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Picker("Track", selection: Binding(get: { draft.track }, set: { model.loadSampleTrack($0, in: document) })) {
                if document.availableAudioTracks.contains(.mic) { Text("Microphone").tag(AudioTrack.mic) }
                if document.availableAudioTracks.contains(.system) { Text("System Audio").tag(AudioTrack.system) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!model.canUseMeetingAudio(in: document) || document.savingVoiceSample)
            .help("Choose the saved audio track to play and sample")

            ClipTimeline(player: player, selection: draft.selection)
                .disabled(!canPlay)

            HStack(spacing: 10) {
                Button("Back 5 Seconds", systemImage: "gobackward.5") {
                    player.seek(to: player.currentTime - 5)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Go back five seconds")

                Button {
                    do { try player.togglePlayPause() }
                    catch { document.speakerStatusMessage = "This audio track could not be played." }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                        .background(ListenTokens.well, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle(compact: true))
                .keyboardShortcut(offersPlaybackShortcuts ? KeyboardShortcut(.space, modifiers: []) : nil)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                .help(player.isPlaying ? "Pause playback" : "Play the selected track")

                Button("Forward 5 Seconds", systemImage: "goforward.5") {
                    player.seek(to: player.currentTime + 5)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Go forward five seconds")

                Spacer()
                AudioPlaybackTimeLabel(player: player)
            }
            .disabled(!canPlay)

            HStack(spacing: 6) {
                Button("Set Start") { draft.startSec = player.currentTime }
                    .help("Use the current playback position as the start of the sample")
                Button("Set End") { draft.endSec = player.currentTime }
                    .help("Use the current playback position as the end of the sample")
                Spacer(minLength: 0)
                selectionPill(duration: selectedDuration)
                Spacer(minLength: 0)
                Button("Play Selection", systemImage: "play.fill") {
                    model.playMeetingClip(draft.selection, in: document)
                }
                .disabled(draft.endSec <= draft.startSec)
                .help("Play the selected clip from start to end")
            }
            .controlSize(.small)
            .disabled(!canPlay)

            Divider()

            HStack(spacing: 10) {
                Text("Save for")
                    .foregroundStyle(ListenTokens.inkSecondary)
                Spacer(minLength: 8)
                Button {
                    draft.targetPickerState.reset()
                    draft.showingTargetPicker.toggle()
                } label: {
                    HStack(spacing: 6) {
                        targetLabel(for: draft.target)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(ListenTokens.inkTertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(ListenTokens.hairline, lineWidth: 0.5)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(document.savingVoiceSample)
                .help("Choose the People profile that will receive the voice sample")
                .popover(isPresented: $draft.showingTargetPicker) {
                    SpeakerPickerList(
                        people: model.people,
                        state: draft.targetPickerState,
                        excludingSpeaker: nil,
                        selfLabel: "Me",
                        enabled: !document.savingVoiceSample,
                        selectedTarget: draft.target,
                        onNewPerson: { quickName in
                            draft.target = .newPerson
                            if let quickName { draft.name = quickName }
                            draft.showingTargetPicker = false
                        },
                        onSelectSelf: {
                            draft.target = .me
                            draft.showingTargetPicker = false
                        },
                        onSelectPerson: { person in
                            draft.target = .person(person.id)
                            draft.showingTargetPicker = false
                        }
                    )
                    .padding(12)
                    .frame(width: 260)
                }
            }
            if draft.target == .newPerson {
                TextField("New person name", text: $draft.name)
                    .help("Enter a name for the new People profile")
            }
            HStack {
                Button("Save Sample") {
                    let selection = draft.selection
                    let target = draft.target
                    Task { await model.saveMeetingSample(selection, target: target, name: name, in: document) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!validSelection || !model.canSaveMeetingSample(in: document)
                          || (draft.target == .newPerson && name.isEmpty))
                .help("Save a voice sample from the selected audio")
                if document.savingVoiceSample {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving voice sample")
                }
                if draft.endSec <= draft.startSec {
                    Text("Play audio and mark Start → End (2–30 s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if selectedDuration < VoiceprintStore.minSpeechDuration {
                    Text("Select at least 2.0 seconds of speech")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if selectedDuration > AudioClipRange.maxEmbeddingDurationSec {
                    Text("The sample uses the first 30 seconds")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            SpeakerStatusBanner(model: model, document: document, showsReidentifyAction: false)

            Divider()

            HStack {
                ReidentifySpeakersButton(model: model, document: document)
                Button("Manage People…") {
                    if player.isPlaying { try? player.togglePlayPause() }
                    ui.showingPeopleFromAudio = true
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                Spacer()
                Button("Done") { model.closeAudioSamples(in: document) }
                    .keyboardShortcut(.cancelAction)
                    .help("Close Audio & Voice Samples and stop playback")
            }
        }
        .padding(20)
        .frame(width: 480)
        .foregroundStyle(ListenTokens.inkPrimary)
        .background(ListenTokens.canvas)
        .sheet(isPresented: $ui.showingPeopleFromAudio, onDismiss: {
            model.navigateAfterPeopleDismissal(from: .audio(document.manifest.meetingID))
        }) {
            PeopleLibrarySheet(model: model, source: .audio(document.manifest.meetingID))
        }
        .onChange(of: model.people.map(\.id)) { _, ids in
            if case .person(let id) = draft.target, !ids.contains(id) {
                draft.target = .newPerson
            }
        }
        .onDisappear {
            if document.audioSampleDraft === draft { model.closeAudioSamples(in: document) }
        }
    }

    @ViewBuilder
    private func targetLabel(for target: VoiceSampleTarget) -> some View {
        switch target {
        case .me:
            let selfName = model.people.first(where: \.isSelf)?.displayName ?? "Me"
            PersonMonogram(name: selfName, isSelf: true, size: 16)
            Text("Me")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
        case .person(let id):
            let displayName = model.people.first(where: { $0.id == id })?.displayName ?? "Person"
            PersonMonogram(name: displayName, isSelf: false, size: 16)
            Text(displayName)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
        case .newPerson:
            Image(systemName: "person.badge.plus")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("New Person…")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
        }
    }

    private func selectionPill(duration: Double) -> some View {
        let start = elapsedTimestamp(draft.startSec, tenths: true)
        let end = elapsedTimestamp(draft.endSec, tenths: true)
        let seconds = duration.formatted(.number.precision(.fractionLength(1)))
        let color = validSelection && duration <= AudioClipRange.maxEmbeddingDurationSec
            ? ListenTokens.statusSuccess : ListenTokens.statusWarn
        return Text("\(start) → \(end) (\(seconds)s)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color.opacity(0.10), in: Capsule(style: .continuous))
            .accessibilityLabel("Selection from \(start) to \(end), \(seconds) seconds")
    }
}

struct AudioPlaybackTimeLabel: View {
    let player: MeetingAudioPlayer

    var body: some View {
        Text("\(elapsedTimestamp(player.currentTime)) / \(elapsedTimestamp(player.duration))")
            .font(.callout.monospacedDigit())
            .foregroundStyle(ListenTokens.inkSecondary)
    }
}

private struct ClipTimeline: View {
    let player: MeetingAudioPlayer
    let selection: MeetingAudioSelection

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.wellRadius, style: .continuous)
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 2)
            let start = position(selection.startSec, width: width)
            let end = position(selection.endSec, width: width)
            let playhead = position(player.currentTime, width: width)

            ZStack(alignment: .leading) {
                Path { path in
                    for tick in 0...24 {
                        let x = width * CGFloat(tick) / 24 + 1
                        let height: CGFloat = tick.isMultiple(of: 6) ? 9 : 4
                        path.move(to: CGPoint(x: x, y: geometry.size.height / 2 - height / 2))
                        path.addLine(to: CGPoint(x: x, y: geometry.size.height / 2 + height / 2))
                    }
                }
                .stroke(ListenTokens.inkTertiary.opacity(0.55), lineWidth: 1)

                if end > start {
                    RoundedRectangle(cornerRadius: ListenTokens.clipRadius, style: .continuous)
                        .fill(Color.accentColor.opacity(0.24))
                        .frame(width: end - start, height: geometry.size.height)
                        .offset(x: start + 1)
                    ForEach([start, end], id: \.self) { position in
                        Capsule(style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: 2, height: geometry.size.height - 8)
                            .offset(x: position)
                    }
                }

                Rectangle()
                    .fill(ListenTokens.inkPrimary)
                    .frame(width: 1.5, height: geometry.size.height - 2)
                    .offset(x: playhead + 0.25)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                guard width > 0, player.duration > 0 else { return }
                player.seek(to: Double((gesture.location.x - 1) / width) * player.duration)
            })
        }
        .padding(ListenTokens.wellInset)
        .frame(height: 44)
        .background(ListenTokens.well, in: shape)
        .overlay { shape.strokeBorder(ListenTokens.hairline, lineWidth: 0.5).allowsHitTesting(false) }
        .focusable()
        .onKeyPress(.leftArrow) {
            player.seek(to: player.currentTime - 5)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            player.seek(to: player.currentTime + 5)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(elapsedTimestamp(player.currentTime)) of \(elapsedTimestamp(player.duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.seek(to: player.currentTime + 5)
            case .decrement: player.seek(to: player.currentTime - 5)
            @unknown default: break
            }
        }
        .help("Click or drag to seek through the audio")
    }

    private func position(_ time: Double, width: CGFloat) -> CGFloat {
        guard time.isFinite, player.duration.isFinite, player.duration > 0 else { return 0 }
        return width * CGFloat(min(max(time / player.duration, 0), 1))
    }

}

struct ReidentifySpeakersButton: View {
    let model: AppModel
    let document: MeetingDocument

    var body: some View {
        Button(document.reanalyzing ? "Re-identifying Speakers…" : "Re-identify Speakers", systemImage: "arrow.clockwise") {
            Task { await model.reanalyzeSpeakers(for: document) }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(!model.canReanalyzeSpeakers(for: document))
        .help(model.reidentifyHelp(for: document))
    }
}

struct SpeakerStatusBanner: View {
    let model: AppModel
    let document: MeetingDocument
    var showsReidentifyAction = true

    var body: some View {
        if let message = document.speakerStatusMessage {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(message)
                    Spacer(minLength: 4)
                    Button("Dismiss speaker message", systemImage: "xmark") {
                        document.speakerStatusMessage = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss the speaker message")
                }
                if showsReidentifyAction && document.speakerStatusOffersReidentify
                    && document.manifest.endedAt != nil && document.hasAudioArchive {
                    ReidentifySpeakersButton(model: model, document: document)
                }
            }
            .font(.callout)
            .padding(8)
            .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}
