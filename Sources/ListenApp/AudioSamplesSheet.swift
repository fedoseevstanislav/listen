import ListenCore
import SwiftUI

struct AudioSamplesSheet: View {
    let model: AppModel
    let document: MeetingDocument
    @Bindable var draft: AudioSampleDraft

    private var player: MeetingAudioPlayer { model.audioPlayer }
    private var validSelection: Bool {
        (try? AudioClipRange(startSec: draft.startSec, endSec: draft.endSec,
                             totalDurationSec: player.duration)) != nil
    }

    var body: some View {
        let canPlay = model.canUseMeetingAudio(in: document)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedDuration = max(0, draft.endSec - draft.startSec)

        VStack(alignment: .leading, spacing: 14) {
            Text("Audio & Samples").font(.headline)
            Picker("Track", selection: Binding(get: { draft.track }, set: { model.loadSampleTrack($0, in: document) })) {
                if document.availableAudioTracks.contains(.mic) { Text("Microphone").tag(AudioTrack.mic) }
                if document.availableAudioTracks.contains(.system) { Text("System Audio").tag(AudioTrack.system) }
            }
            .disabled(!canPlay || document.savingVoiceSample)
            .help("Choose the saved audio track to play and sample")

            HStack(spacing: 12) {
                Button(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    do { try player.togglePlayPause() }
                    catch { document.speakerStatusMessage = "This audio track could not be played." }
                }
                .labelStyle(.iconOnly)
                .help(player.isPlaying ? "Pause playback" : "Play the selected track")
                Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                       in: 0...player.duration) {
                    Text("Playback position")
                }
                .labelsHidden()
                .help("Seek to a position in the selected track")
                Text("\(timestamp(player.currentTime)) / \(timestamp(player.duration))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .disabled(!canPlay || player.duration <= 0)

            HStack {
                Button("Set Start") { draft.startSec = player.currentTime }
                    .disabled(!canPlay || player.duration <= 0)
                    .help("Use the current playback position as the start of the sample")
                Button("Set End") { draft.endSec = player.currentTime }
                    .disabled(!canPlay || player.duration <= 0)
                    .help("Use the current playback position as the end of the sample")
                Spacer()
                Button("Play Selection", systemImage: "play.fill") {
                    model.playMeetingClip(draft.selection, in: document)
                }
                .disabled(!canPlay || draft.endSec <= draft.startSec)
                .help("Play the selected clip from start to end")
            }
            Text("Start \(timestamp(draft.startSec)) → End \(timestamp(draft.endSec)) · \(selectedDuration.formatted(.number.precision(.fractionLength(1)))) s")
                .font(.callout)
                .monospacedDigit()

            Divider()

            Picker("Save for", selection: $draft.target) {
                Text("Me").tag(VoiceSampleTarget.me)
                ForEach(model.people.filter { !$0.isSelf }) { person in
                    Text(person.displayName).tag(VoiceSampleTarget.person(person.id))
                }
                Text("New Person…").tag(VoiceSampleTarget.newPerson)
            }
            .help("Choose the People profile that will receive the voice sample")
            if draft.target == .newPerson {
                TextField("Name", text: $draft.name)
                    .help("Enter a name for the new People profile")
            }
            HStack {
                Button("Save Sample") {
                    let selection = draft.selection
                    let target = draft.target
                    Task { await model.saveMeetingSample(selection, target: target, name: name, in: document) }
                }
                .disabled(!validSelection || !model.canSaveMeetingSample(in: document)
                          || (draft.target == .newPerson && name.isEmpty))
                .help("Save a voice sample from the selected audio")
                if document.savingVoiceSample {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving voice sample")
                }
                if !validSelection {
                    Text("Select at least 2.0 seconds of speech")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if selectedDuration > AudioClipRange.maxEmbeddingDurationSec {
                    Text("The sample uses the first 30 seconds")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            SpeakerStatusBanner(model: model, document: document)

            Divider()

            HStack {
                ReidentifySpeakersButton(model: model, document: document)
                Spacer()
                Button("Done") { model.closeAudioSamples(in: document) }
                    .keyboardShortcut(.cancelAction)
                    .help("Close Audio & Samples and stop playback")
            }
        }
        .padding(20)
        .frame(width: 450)
        .onDisappear {
            if document.audioSampleDraft === draft { model.closeAudioSamples(in: document) }
        }
    }

    private func timestamp(_ seconds: Double) -> String {
        let wholeSeconds = Int(seconds)
        return String(format: "%02d:%02d", wholeSeconds / 60, wholeSeconds % 60)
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
    var offersReidentification = false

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
                if offersReidentification && document.manifest.endedAt != nil && document.hasAudioArchive {
                    ReidentifySpeakersButton(model: model, document: document)
                }
            }
            .font(.callout)
            .padding(8)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
