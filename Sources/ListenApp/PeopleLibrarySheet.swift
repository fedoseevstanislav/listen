import AppKit
import ListenCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum PeopleLibrarySource: Equatable {
    case workspace, settings, audio(MeetingID)
}

enum PeopleNavigationIntent {
    case openMeeting(MeetingManifest)
    case addSamples(MeetingManifest, profileID: String?, isSelf: Bool)

    var manifest: MeetingManifest {
        switch self {
        case .openMeeting(let manifest), .addSamples(let manifest, _, _): manifest
        }
    }
}

struct PeopleMergeRequest: Equatable {
    let source: SpeakerProfile
    let target: SpeakerProfile
}

@MainActor @Observable
final class PeopleLibraryDraft {
    var message: String?
    var personName = ""
    var editingPerson: SpeakerProfile?
    var showingPersonName = false
    var pendingDeleteProfile: SpeakerProfile?
    var pendingMerge: PeopleMergeRequest?
    var busy = false
    var selectedProfileID = "me"
    var hoveredSampleID: String?
    var expandedMeetingProfileIDs: Set<String> = []
    var audioAvailableMeetingIDs: Set<MeetingID> = []
    var pendingNavigation: (source: PeopleLibrarySource, intent: PeopleNavigationIntent)?
}

struct PeopleLibrarySheet: View {
    let model: AppModel
    let source: PeopleLibrarySource
    var focusedProfileID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedSampleID: String?

    private var draft: PeopleLibraryDraft { model.peopleDraft }
    private var selfProfile: SpeakerProfile? { model.people.first(where: \.isSelf) }
    private var selfProfileID: String { selfProfile?.id ?? "me" }

    private var selectedPerson: SpeakerProfile? {
        model.people.first { $0.id == draft.selectedProfileID } ?? selfProfile
    }

    var body: some View {
        @Bindable var draft = model.peopleDraft
        return VStack(spacing: 0) {
            Text("People")
                .font(.system(size: 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: 44)
            hairline
            HStack(spacing: 0) {
                PeopleSidebarView(
                    model: model,
                    focusedProfileID: focusedProfileID,
                    onSelectProfile: selectProfile,
                    onAddPerson: { editPerson() }
                )
                detail(for: selectedPerson, isSelf: selectedPerson?.isSelf ?? true)
                    .frame(width: 465)
            }
            hairline
            PeopleFooterView(settings: model.settings, onDone: { dismiss() })
        }
        .frame(width: 690, height: 520)
        .foregroundStyle(ListenTokens.inkPrimary)
        .tint(ListenTokens.recordCoral)
        .background(ListenTokens.canvas)
        .onAppear {
            draft.pendingNavigation = nil
            draft.audioAvailableMeetingIDs = []
            selectProfile(focusedProfileID)
        }
        .onChange(of: model.people.map(\.id)) { _, ids in
            if !ids.contains(draft.selectedProfileID) { selectProfile(nil) }
        }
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
                Task {
                    await model.deleteProfile(person)
                    if !model.people.contains(where: { $0.id == person.id }) {
                        draft.expandedMeetingProfileIDs.remove(person.id)
                        if person.isSelf { draft.expandedMeetingProfileIDs.remove("me") }
                    }
                }
            }
        } message: { person in
            Text("Delete “\(person.displayName)” and all its saved voice samples?")
        }
        .alert("Merge Profiles?", isPresented: Binding(
            get: { draft.pendingMerge != nil },
            set: { if !$0 { draft.pendingMerge = nil } }
        ), presenting: draft.pendingMerge) { merge in
            Button("Cancel", role: .cancel) {}
            Button("Merge", role: .destructive) {
                Task { await model.mergePersonProfile(merge.source, into: merge.target) }
            }
        } message: { merge in
            let samples = sampleCountLabel(merge.source.sampleCount)
            Text("Move \(samples) from “\(merge.source.displayName)” into “\(merge.target.displayName)”, rename past transcripts to “\(merge.target.displayName)”, and remove “\(merge.source.displayName)”?")
        }
    }

    private func detail(for person: SpeakerProfile?, isSelf: Bool) -> some View {
        let personMeetings = model.meetings(for: person, isSelf: isSelf)
        let expansionID = isSelf ? "me" : draft.selectedProfileID
        let showAll = draft.expandedMeetingProfileIDs.contains(expansionID)
        let displayedMeetings = showAll ? personMeetings : Array(personMeetings.prefix(5))
        let displayedMeetingIDs = displayedMeetings.filter { model.canOpenMeetingAudio(for: $0) }.map(\.meetingID)
        let samples = person.flatMap { model.voiceSamples[$0.id] } ?? []
        let meetingsByID = Dictionary(model.meetings.map { ($0.meetingID.description, $0) },
                                      uniquingKeysWith: { first, _ in first })
        return ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                profileHeader(person, isSelf: isSelf)
                if let message = draft.message {
                    Text(message).font(.callout).foregroundStyle(ListenTokens.inkSecondary)
                }
                meetingsSection(personMeetings.count, displayed: displayedMeetings, showAll: showAll,
                                expansionID: expansionID, person: person, isSelf: isSelf)
                samplesSection(samples, for: person, meetingsByID: meetingsByID)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .id(draft.selectedProfileID)
        .task(id: displayedMeetingIDs) {
            guard !Task.isCancelled else { return }
            draft.audioAvailableMeetingIDs.formIntersection(displayedMeetingIDs)
            let available = await model.availableAudioArchives(for: displayedMeetings)
            guard !Task.isCancelled else { return }
            draft.audioAvailableMeetingIDs = available
        }
    }

    private func profileHeader(_ person: SpeakerProfile?, isSelf: Bool) -> some View {
        let name = person?.displayName ?? "Me"
        let count = person?.sampleCount ?? 0
        return HStack(spacing: 10) {
            PersonMonogram(name: name, isSelf: isSelf, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if count >= 2 {
                    badge("Ready · \(sampleCountLabel(count))", text: ListenTokens.statusSuccess,
                          fill: ListenTokens.statusSuccess.opacity(0.12))
                } else if count == 1 {
                    badge("Add 1 more sample", text: ListenTokens.statusWarn, fill: ListenTokens.citationPulse)
                } else {
                    badge("No samples yet", text: ListenTokens.inkSecondary, fill: ListenTokens.well)
                }
            }
            Spacer(minLength: 8)
            profileMenu(person, name: name)
                .disabled(person == nil || (isSelf && count == 0) || model.enrollingProfileID != nil || draft.busy)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 58)
        .modifier(ListenPaperSurface(radius: 10))
    }

    private func meetingsSection(_ count: Int, displayed: [MeetingManifest], showAll: Bool, expansionID: String,
                                 person: SpeakerProfile?, isSelf: Bool) -> some View {
        VStack(spacing: 0) {
            sectionTitle("Meetings", count: meetingCountLabel(count))
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .padding(.horizontal, 10)
            if displayed.isEmpty {
                hairline
                emptyRow("No recorded meetings yet — label this person in any transcript or record a 5 s sample below.")
            }
            ForEach(displayed, id: \.meetingID) { manifest in
                hairline
                meetingRow(manifest, person: person, isSelf: isSelf)
            }
            if count > 5 {
                hairline
                Button {
                    if showAll { draft.expandedMeetingProfileIDs.remove(expansionID) }
                    else { draft.expandedMeetingProfileIDs.insert(expansionID) }
                } label: {
                    Label(showAll ? "Show recent 5" : "Show all \(count)",
                          systemImage: showAll ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ListenTokens.inkSecondary)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .modifier(ListenPaperSurface(radius: 10))
    }

    private func meetingRow(_ manifest: MeetingManifest, person: SpeakerProfile?, isSelf: Bool) -> some View {
        let date = manifest.startedAt.formatted(date: .abbreviated, time: .omitted)
        let duration = manifest.endedAt.map { elapsedTimestamp(max(0, $0.timeIntervalSince(manifest.startedAt))) }
        return HStack(spacing: 8) {
            Button {
                navigate(.openMeeting(manifest))
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        meetingTitle(manifest)
                        Text(duration.map { "\(date) · \($0)" } ?? date)
                            .font(.caption)
                            .foregroundStyle(ListenTokens.inkSecondary)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        Text("Open")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.caption)
                    .foregroundStyle(ListenTokens.inkSecondary)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if draft.audioAvailableMeetingIDs.contains(manifest.meetingID), model.canOpenMeetingAudio(for: manifest) {
                Button {
                    navigate(.addSamples(manifest, profileID: person?.id, isSelf: isSelf))
                } label: {
                    badge("Add Samples", text: ListenTokens.recordCoral, fill: ListenTokens.recordCoralSoft)
                }
                .buttonStyle(TactileButtonStyle(compact: true))
                .disabled(model.enrollingProfileID != nil)
                .accessibilityLabel("Add Samples from \(manifest.title)")
            }
        }
        .padding(.horizontal, 10)
    }

    private func samplesSection(_ samples: [VoiceEmbeddingSample], for person: SpeakerProfile?,
                                meetingsByID: [String: MeetingManifest]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                sectionTitle("Voice Samples", count: sampleCountLabel(samples.count))
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    sampleActions(for: person, active: model.isEnrollingVoiceSample(for: person))
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            if samples.isEmpty {
                hairline
                emptyRow("No samples yet.")
            }
            ForEach(samples) { sample in
                hairline
                sampleRow(sample, provenance: PeopleMeetings.sampleProvenance(sample: sample, meetingsByID: meetingsByID))
            }
        }
        .modifier(ListenPaperSurface(radius: 10))
    }

    private func sampleRow(_ sample: VoiceEmbeddingSample, provenance: PeopleMeetings.SampleProvenance) -> some View {
        PeopleSampleRowView(
            sample: sample,
            provenance: provenance,
            model: model,
            focusedSampleID: $focusedSampleID,
            onNavigate: navigate
        )
    }

    private func meetingTitle(_ manifest: MeetingManifest) -> some View {
        HStack(spacing: 4) {
            Text(manifest.title).font(.callout.weight(.semibold)).lineLimit(1)
            if manifest.privacyMode {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(ListenTokens.privacyIndigo)
                    .padding(3)
                    .background(ListenTokens.privacyFill, in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("Private meeting")
            }
        }
    }

    private func sectionTitle(_ title: String, count: String) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(count).font(.caption).foregroundStyle(ListenTokens.inkSecondary)
        }
    }

    private func emptyRow(_ label: String) -> some View {
        Text(label).font(.caption).foregroundStyle(ListenTokens.inkSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
    }

    private var hairline: some View {
        Rectangle().fill(ListenTokens.hairline).frame(height: 0.5).accessibilityHidden(true)
    }

    private func badge(_ label: String, text: Color, fill: Color) -> some View {
        Text(label).font(.caption.weight(.semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(fill, in: Capsule())
            .fixedSize()
    }

    private func sampleCountLabel(_ count: Int) -> String { count == 1 ? "1 sample" : "\(count) samples" }
    private func meetingCountLabel(_ count: Int) -> String { count == 1 ? "1 meeting" : "\(count) meetings" }

    private func profileMenu(_ person: SpeakerProfile?, name: String) -> some View {
        let mergeTargets = person.map { source in
            source.isSelf ? [] : model.people.filter { $0.id != source.id }
        } ?? []
        return Menu {
            if let person {
                Button("Rename…") { editPerson(person) }
                if !mergeTargets.isEmpty {
                    Menu("Merge Into…") {
                        ForEach(mergeTargets) { target in
                            Button(target.displayName) {
                                draft.pendingMerge = PeopleMergeRequest(source: person, target: target)
                            }
                        }
                    }
                }
                Divider()
                Button("Delete Profile", role: .destructive) { draft.pendingDeleteProfile = person }
            }
        } label: {
            Label("Profile actions for \(name)", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .foregroundStyle(ListenTokens.inkSecondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(ListenTokens.inkSecondary)
        .fixedSize()
    }

    private func selectProfile(_ id: String?) {
        draft.selectedProfileID = model.people.first(where: { $0.id == id })?.id ?? selfProfileID
        draft.hoveredSampleID = nil
        focusedSampleID = nil
    }

    private func navigate(_ intent: PeopleNavigationIntent) {
        model.queuePeopleNavigation(intent, from: source)
        dismiss()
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
            .foregroundStyle(ListenTokens.inkSecondary)
            .tint(ListenTokens.inkSecondary)
            .disabled(model.enrollingProfileID != nil || !model.canLabelSpeakers)
            .help("Choose an audio file to use as a voice sample")
    }

    private var enrollmentWave: some View {
        PeopleEnrollmentWaveView(model: model)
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

private struct PeopleSidebarView: View {
    let model: AppModel
    let focusedProfileID: String?
    let onSelectProfile: (String?) -> Void
    let onAddPerson: () -> Void

    private var selfProfile: SpeakerProfile? { model.people.first(where: \.isSelf) }

    private struct MeetingIndex {
        let existingIDs: Set<String>
        let idsByNameKey: [String: Set<String>]
    }

    private var meetingIndex: MeetingIndex {
        var existingIDs = Set<String>()
        var idsByNameKey: [String: Set<String>] = [:]
        for meeting in model.meetings {
            let meetingID = meeting.meetingID.description
            existingIDs.insert(meetingID)
            for participant in meeting.participants {
                idsByNameKey[VoiceprintStore.nameKey(participant), default: []].insert(meetingID)
            }
        }
        return MeetingIndex(existingIDs: existingIDs, idsByNameKey: idsByNameKey)
    }

    private func meetingCount(for person: SpeakerProfile?, isSelf: Bool, index: MeetingIndex) -> Int {
        let names = PeopleMeetings.participantNameKeys(profile: person, isSelf: isSelf)
        var matched = Set<String>()
        for name in names {
            if let ids = index.idsByNameKey[name] {
                matched.formUnion(ids)
            }
        }
        if let person, let samples = model.voiceSamples[person.id] {
            for sample in samples {
                if let sourceID = sample.sourceMeetingID, index.existingIDs.contains(sourceID) {
                    matched.insert(sourceID)
                }
            }
        }
        return matched.count
    }

    var body: some View {
        let otherPeople = PeopleMeetings.sortedOtherPeople(profiles: model.people,
            samplesByProfileID: model.voiceSamples, meetings: model.meetings)
        let index = meetingIndex
        VStack(spacing: 6) {
            profileRow(selfProfile, isSelf: true, meetingCount: meetingCount(for: selfProfile, isSelf: true, index: index))
            Rectangle().fill(ListenTokens.hairline).frame(height: 0.5).accessibilityHidden(true).padding(.horizontal, 4)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(otherPeople) { person in
                            profileRow(person, isSelf: false,
                                       meetingCount: meetingCount(for: person, isSelf: false, index: index))
                                .id(person.id)
                        }
                    }
                }
                .onAppear {
                    if let focusedProfileID { proxy.scrollTo(focusedProfileID, anchor: .center) }
                }
            }
            .frame(maxHeight: .infinity)
            Rectangle().fill(ListenTokens.hairline).frame(height: 0.5).accessibilityHidden(true)
            Button(action: onAddPerson) {
                Label("Add Person…", systemImage: "plus")
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canLabelSpeakers || model.enrollingProfileID != nil)
        }
        .padding(9)
        .frame(width: 225)
        .background(ListenTokens.well)
        .overlay(alignment: .trailing) {
            Rectangle().fill(ListenTokens.hairline).frame(width: 0.5).allowsHitTesting(false)
        }
    }

    private func profileRow(_ person: SpeakerProfile?, isSelf: Bool, meetingCount: Int) -> some View {
        let id = person?.id ?? "me"
        let name = person?.displayName ?? "Me"
        let count = person?.sampleCount ?? 0
        let isSelected = model.peopleDraft.selectedProfileID == id
        let shape = RoundedRectangle(cornerRadius: ListenTokens.cardRowRadius)
        let sampleText = count == 1 ? "1 sample" : "\(count) samples"
        let meetingText = meetingCount == 1 ? "1 meeting" : "\(meetingCount) meetings"
        return Button {
            onSelectProfile(id)
        } label: {
            HStack(spacing: 7) {
                PersonMonogram(name: name, isSelf: isSelf, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.callout.weight(.semibold)).lineLimit(1)
                    Text("\(sampleText) · \(meetingText)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(ListenTokens.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                readinessDots(count)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 48)
            .background(isSelected ? ListenTokens.filterSelection : Color.clear, in: shape)
            .overlay {
                shape.strokeBorder(isSelected ? ListenTokens.cardHairline : Color.clear, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func readinessDots(_ count: Int) -> some View {
        let color = count >= 2 ? ListenTokens.statusSuccess : ListenTokens.statusWarn
        return HStack(spacing: 3) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(index < count ? color : Color.clear)
                    .overlay { Circle().strokeBorder(ListenTokens.inkTertiary.opacity(0.7), lineWidth: 0.5) }
                    .frame(width: 5, height: 5)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct PeopleSampleRowView: View {
    let sample: VoiceEmbeddingSample
    let provenance: PeopleMeetings.SampleProvenance
    let model: AppModel
    var focusedSampleID: FocusState<String?>.Binding
    let onNavigate: (PeopleNavigationIntent) -> Void

    var body: some View {
        let draft = model.peopleDraft
        let timestamp = sample.createdAt.formatted(.dateTime.month().day().hour().minute())
        let active = draft.hoveredSampleID == sample.id || focusedSampleID.wrappedValue == sample.id
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                switch provenance {
                case .meeting(let manifest):
                    Button { onNavigate(.openMeeting(manifest)) } label: {
                        HStack(spacing: 4) {
                            Text(manifest.title).font(.callout.weight(.semibold)).lineLimit(1)
                            if manifest.privacyMode {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(ListenTokens.privacyIndigo)
                                    .padding(3)
                                    .background(ListenTokens.privacyFill, in: RoundedRectangle(cornerRadius: 4))
                                    .accessibilityLabel("Private meeting")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Open meeting")
                case .previousMeeting:
                    Text("Previous meeting").font(.caption.weight(.semibold))
                case .savedSample:
                    Text("Saved sample").font(.caption.weight(.semibold))
                }
                Text(timestamp)
                    .font(.caption)
                    .foregroundStyle(ListenTokens.inkSecondary)
            }
            Spacer(minLength: 4)
            Text(sample.durationSec.formatted(.number.precision(.fractionLength(1))) + " s")
                .font(.caption.monospacedDigit())
                .foregroundStyle(ListenTokens.inkSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ListenTokens.well, in: Capsule())
            Button("Delete Sample", systemImage: "trash", role: .destructive) {
                Task { await model.deleteSample(sample) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .focused(focusedSampleID, equals: sample.id)
            .foregroundStyle(active ? ListenTokens.recordCoral : ListenTokens.inkTertiary)
            .opacity(active ? 1 : 0.45)
            .disabled(model.enrollingProfileID != nil)
            .accessibilityLabel("Delete Sample, \(timestamp)")
            .help("Remove this voice sample from the profile")
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { draft.hoveredSampleID = sample.id }
            else if draft.hoveredSampleID == sample.id { draft.hoveredSampleID = nil }
        }
    }
}

private struct PeopleFooterView: View {
    @Bindable var settings: AppSettings
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Match Strictness").font(.callout.weight(.medium))
            Text("Looser").foregroundStyle(ListenTokens.inkSecondary)
            Slider(value: $settings.voiceprintMatchThreshold, in: VoiceprintStore.thresholdRange, step: 0.01) {
                Text("Match Strictness")
            }
            .labelsHidden()
            .frame(width: 150)
            Text("Stricter").foregroundStyle(ListenTokens.inkSecondary)
            Text(settings.voiceprintMatchThreshold.formatted(.number.precision(.fractionLength(2))))
                .monospacedDigit()
                .frame(minWidth: 30, alignment: .trailing)
            Spacer()
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .frame(height: 47)
    }
}

private struct PeopleEnrollmentWaveView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = min(max(model.enrollmentLevel, 0), 1)
        HStack(spacing: 2) {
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
}
