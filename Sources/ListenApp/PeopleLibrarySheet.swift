import AppKit
import ListenCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class PeopleLibraryDraft {
    var message: String?
    var personName = ""
    var editingPerson: SpeakerProfile?
    var showingPersonName = false
    var pendingDeleteProfile: SpeakerProfile?
    var expandedProfileIDs: Set<String> = []
}

struct PeopleLibrarySheet: View {
    let model: AppModel
    var focusedProfileID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var draft = model.peopleDraft
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("People").font(.system(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Voice profiles improve automatic speaker labeling")
                        .font(.callout)
                        .foregroundStyle(ListenTokens.inkSecondary)
                }
                Spacer()
                Button("Add Person…", systemImage: "plus") { editPerson() }
                    .disabled(!model.canLabelSpeakers || model.enrollingProfileID != nil)
            }
            .padding(20)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let message = draft.message {
                            Text(message).font(.callout).foregroundStyle(ListenTokens.inkSecondary)
                        }
                        let selfProfile = model.people.first(where: \.isSelf)
                        profileCard(selfProfile, isSelf: true)
                            .id(selfProfile?.id ?? "me")
                        ForEach(model.people.filter { !$0.isSelf }) { person in
                            profileCard(person, isSelf: false).id(person.id)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                }
                .onAppear {
                    if let focusedProfileID { proxy.scrollTo(focusedProfileID, anchor: .top) }
                }
            }

            footer
        }
        .frame(width: 580, height: 520)
        .foregroundStyle(ListenTokens.inkPrimary)
        .tint(ListenTokens.recordCoral)
        .background(ListenTokens.canvas)
        .alert(draft.editingPerson == nil ? "Add Person" : "Rename Profile", isPresented: $draft.showingPersonName) {
            TextField("Name", text: $draft.personName)
            Button("Cancel", role: .cancel) {}
            Button(draft.editingPerson == nil ? "Add" : "Save") {
                let name = draft.personName
                let person = draft.editingPerson
                Task {
                    if let person { await model.renamePersonProfile(person, to: name) }
                    else { await model.addPersonProfile(named: name) }
                }
            }
            .disabled(draft.personName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Delete Profile?", isPresented: Binding(
            get: { draft.pendingDeleteProfile != nil },
            set: { if !$0 { draft.pendingDeleteProfile = nil } }
        ), presenting: draft.pendingDeleteProfile) { person in
            Button("Cancel", role: .cancel) {}
            Button("Delete Profile", role: .destructive) {
                draft.expandedProfileIDs.remove(person.id)
                Task { await model.deleteProfile(person) }
            }
        } message: { person in
            Text("Delete “\(person.displayName)” and all its saved voice samples?")
        }
    }

    private func profileCard(_ person: SpeakerProfile?, isSelf: Bool) -> some View {
        let name = person?.displayName ?? "Me"
        let count = person?.sampleCount ?? 0
        let busy = model.enrollingProfileID != nil
        let active = model.isEnrollingVoiceSample(for: person)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PersonMonogram(name: name, isSelf: isSelf, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    sampleReadiness(count)
                }
                Spacer(minLength: 8)
                sampleActions(for: person, active: active)
                if let person {
                    profileMenu(person).disabled(busy)
                }
            }
            if let person, let samples = model.voiceSamples[person.id], !samples.isEmpty {
                sampleRows(samples, for: person)
            }
        }
        .padding(12)
        .modifier(ListenPaperSurface())
    }

    private func sampleReadiness(_ count: Int) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(index < count
                          ? (count >= 2 ? ListenTokens.statusSuccess : ListenTokens.inkSecondary)
                          : ListenTokens.well)
                    .overlay { Circle().strokeBorder(ListenTokens.hairline, lineWidth: 0.5) }
                    .frame(width: 6, height: 6)
            }
            Text(count, format: .number)
                .monospacedDigit()
            Text(count == 1 ? "sample" : "samples")
        }
        .font(.caption)
        .foregroundStyle(ListenTokens.inkSecondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) voice samples")
    }

    @ViewBuilder
    private func sampleActions(for person: SpeakerProfile?, active: Bool) -> some View {
        if active {
            let countdown = model.enrollmentCountdown
            if countdown > 0 {
                HStack(spacing: 6) {
                    Text(countdown, format: .number)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                        .animation(ListenMotion.animation(ListenMotion.timer, reduceMotion: reduceMotion),
                                   value: countdown)
                        .frame(width: 22, height: 22)
                        .background(ListenTokens.recordCoralSoft, in: Circle())
                    enrollmentWave
                }
                .foregroundStyle(ListenTokens.recordCoral)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recording voice sample")
                .accessibilityValue("\(countdown) seconds remaining")
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Adding voice sample")
            }
        } else {
            Button("Record 5s", systemImage: "record.circle") {
                Task { await model.recordVoiceSample(for: person) }
            }
            .foregroundStyle(ListenTokens.recordCoral)
            .disabled(model.enrollingProfileID != nil || !model.canLabelSpeakers)
            .help("Record five seconds of speech from the microphone")
        }
        Button("Import…") { chooseVoiceSample(for: person) }
            .disabled(model.enrollingProfileID != nil || !model.canLabelSpeakers)
            .help("Choose an audio file to use as a voice sample")
    }

    private var enrollmentWave: some View {
        let level = min(max(model.enrollmentLevel, 0), 1)
        return HStack(spacing: 2) {
            ForEach(0..<5) { index in
                let envelope = 1 - Double(abs(index - 2)) * 0.24
                Capsule(style: .continuous)
                    .fill(ListenTokens.recordCoral)
                    .frame(width: 2, height: 3 + 10 * envelope * (reduceMotion ? 0.45 : level))
            }
        }
        .frame(height: 14)
        .animation(ListenMotion.animation(ListenMotion.meter, reduceMotion: reduceMotion), value: level)
        .accessibilityHidden(true)
    }

    private func profileMenu(_ person: SpeakerProfile) -> some View {
        Menu {
            Button("Rename…") { editPerson(person) }
            Button("Delete Profile", role: .destructive) { model.peopleDraft.pendingDeleteProfile = person }
        } label: {
            Label("Profile actions for \(person.displayName)", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
                .foregroundStyle(ListenTokens.inkSecondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func sampleRows(_ samples: [VoiceEmbeddingSample], for person: SpeakerProfile) -> some View {
        let draft = model.peopleDraft
        return DisclosureGroup("Voice Samples", isExpanded: Binding(
            get: { draft.expandedProfileIDs.contains(person.id) },
            set: { expanded in
                if expanded { draft.expandedProfileIDs.insert(person.id) }
                else { draft.expandedProfileIDs.remove(person.id) }
            }
        )) {
            ForEach(samples) { sample in
                HStack {
                    Text(sample.createdAt, format: .dateTime.month().day().hour().minute())
                    Spacer()
                    Text(sample.durationSec.formatted(.number.precision(.fractionLength(1))) + " s")
                        .monospacedDigit()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ListenTokens.well, in: Capsule(style: .continuous))
                    Button("Delete Sample", systemImage: "trash", role: .destructive) {
                        Task { await model.deleteSample(sample) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.enrollingProfileID != nil)
                    .help("Remove this voice sample from the profile")
                }
                .padding(.top, 4)
            }
        }
        .font(.caption)
        .foregroundStyle(ListenTokens.inkSecondary)
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    private var footer: some View {
        @Bindable var settings = model.settings
        return HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Match Strictness").font(.callout.weight(.medium))
                HStack(spacing: 8) {
                    Text("Looser")
                    Slider(value: $settings.voiceprintMatchThreshold, in: VoiceprintStore.thresholdRange, step: 0.01) {
                        Text("Match Strictness")
                    }
                    .labelsHidden()
                    Text("Stricter")
                    Text(settings.voiceprintMatchThreshold.formatted(.number.precision(.fractionLength(2))))
                        .monospacedDigit()
                        .frame(minWidth: 30, alignment: .trailing)
                }
                .font(.caption)
                .foregroundStyle(ListenTokens.inkSecondary)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(16)
        .background(alignment: .top) {
            Rectangle().fill(ListenTokens.hairline).frame(height: 0.5)
        }
    }

    private func editPerson(_ person: SpeakerProfile? = nil) {
        let draft = model.peopleDraft
        draft.editingPerson = person
        draft.personName = person?.displayName ?? ""
        draft.showingPersonName = true
    }

    private func chooseVoiceSample(for person: SpeakerProfile?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav, .mpeg4Audio, .mp3, .aiff]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.importVoiceSample(for: person, from: url) }
        }
    }
}

struct PersonMonogram: View {
    let name: String
    let isSelf: Bool
    let size: CGFloat

    var body: some View {
        let initial = name.split(whereSeparator: \.isWhitespace).first?.prefix(1).uppercased() ?? "?"
        Text(initial)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(isSelf ? ListenTokens.privacyIndigo : ListenTokens.inkSecondary)
            .frame(width: size, height: size)
            .background(isSelf ? ListenTokens.privacyFill : ListenTokens.well, in: Circle())
            .accessibilityHidden(true)
    }
}
