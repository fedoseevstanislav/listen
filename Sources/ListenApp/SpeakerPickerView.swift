import ListenCore
import Observation
import SwiftUI

@MainActor @Observable
final class SpeakerPickerState {
    var query = ""
    var hoveredRowID: String?
    var savingSampleMode = false
    var selectedGroupKey: String?

    func reset() {
        query = ""
        hoveredRowID = nil
        savingSampleMode = false
    }
}

/// Reusable searchable people picker with `+ New Person…` (or 1-click `+ Create "<query>"`) pinned at the top.
@MainActor
struct SpeakerPickerList: View {
    let people: [SpeakerProfile]
    @Bindable var state: SpeakerPickerState
    var excludingSpeaker: String? = nil
    var selfLabel: String = "This is Me"
    var enabled: Bool = true
    var maxListHeight: CGFloat = 210
    var selectedTarget: VoiceSampleTarget? = nil
    let onNewPerson: @MainActor (String?) -> Void
    let onSelectSelf: @MainActor () -> Void
    let onSelectPerson: @MainActor (SpeakerProfile) -> Void

    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        state.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selfDisplayName: String? {
        people.first(where: \.isSelf)?.displayName
    }

    private var offerSelf: Bool {
        SpeakerPickerFilter.shouldOfferSelf(
            query: state.query,
            currentSpeaker: excludingSpeaker,
            selfDisplayName: selfDisplayName
        )
    }

    private var filteredPeople: [SpeakerProfile] {
        SpeakerPickerFilter.filter(people: people, query: state.query, excludingSpeaker: excludingSpeaker)
    }

    private var canQuickCreate: Bool {
        SpeakerPickerFilter.canQuickCreate(query: state.query, people: people)
    }

    var body: some View {
        let matches = filteredPeople
        let showSelf = offerSelf
        let quickCreate = canQuickCreate
        let trimmed = trimmedQuery

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ListenTokens.inkTertiary)
                TextField("Search or type a new name…", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searchFocused)
                    .onSubmit {
                        submitTopAction(trimmed: trimmed, showSelf: showSelf,
                                        matches: matches, quickCreate: quickCreate)
                    }
                if !state.query.isEmpty {
                    Button {
                        state.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(ListenTokens.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ListenTokens.hairline, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            // New Person is always pinned at the top of the list.
            pickerRow(id: "__new__", isSelected: selectedTarget == .newPerson && !quickCreate) {
                onNewPerson(quickCreate ? trimmed : nil)
            } label: {
                Image(systemName: "person.badge.plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 18, height: 18)
                Text(quickCreate ? "Create “\(trimmed)”" : "New Person…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }
            .disabled(!enabled)
            .help(quickCreate
                  ? "Create a People profile named \(trimmed) and select it"
                  : "Create a new People profile")

            Divider().opacity(0.6)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if showSelf {
                        pickerRow(id: "__self__", isSelected: selectedTarget == .me) {
                            onSelectSelf()
                        } label: {
                            PersonMonogram(name: selfDisplayName ?? "Me", isSelf: true, size: 18)
                            Text(selfLabel)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ListenTokens.inkPrimary)
                                .lineLimit(1)
                        }
                        .disabled(!enabled)
                    }
                    ForEach(matches) { person in
                        pickerRow(id: person.id, isSelected: selectedTarget == .person(person.id)) {
                            onSelectPerson(person)
                        } label: {
                            PersonMonogram(name: person.displayName, isSelf: false, size: 18)
                            Text(person.displayName)
                                .font(.system(size: 12.5))
                                .foregroundStyle(ListenTokens.inkPrimary)
                                .lineLimit(1)
                        }
                        .disabled(!enabled)
                    }
                    if !showSelf && matches.isEmpty {
                        Text(quickCreate ? "Press Return to create “\(trimmed)”" : "No matching people")
                            .font(.caption)
                            .foregroundStyle(ListenTokens.inkSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                }
            }
            .frame(maxHeight: maxListHeight)
        }
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
    }

    private func submitTopAction(
        trimmed: String,
        showSelf: Bool,
        matches: [SpeakerProfile],
        quickCreate: Bool
    ) {
        guard enabled, !trimmed.isEmpty else { return }
        if showSelf {
            let trimmedKey = VoiceprintStore.nameKey(trimmed)
            let isExactSelf = trimmedKey == VoiceprintStore.nameKey("Me")
                || (selfDisplayName.map { VoiceprintStore.nameKey($0) == trimmedKey } ?? false)
            if isExactSelf {
                onSelectSelf()
                return
            }
        }
        if let first = matches.first {
            onSelectPerson(first)
        } else if showSelf {
            onSelectSelf()
        } else if quickCreate {
            onNewPerson(trimmed)
        }
    }

    private func pickerRow<Label: View>(
        id: String,
        isSelected: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let hovered = state.hoveredRowID == id
        return Button(action: action) {
            HStack(spacing: 8) {
                label()
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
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
        .onHover { inside in
            if inside {
                state.hoveredRowID = id
            } else if state.hoveredRowID == id {
                state.hoveredRowID = nil
            }
        }
    }
}
