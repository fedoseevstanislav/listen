import SwiftUI

struct WorkspaceSplitLayout<Sidebar: View, Detail: View>: View {
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        NavigationSplitView(sidebar: sidebar, detail: detail)
            .navigationTitle("Listen")
            .frame(minWidth: 770, minHeight: 488)
    }
}

extension View {
    func workspaceSidebar(search: Binding<String>) -> some View {
        listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search meetings", text: search)
                        .textFieldStyle(.roundedBorder)
                    if !search.wrappedValue.isEmpty {
                        Button {
                            search.wrappedValue = ""
                        } label: {
                            Label("Clear search", systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.plain)
                        .help("Clear the meeting search filter")
                    }
                }
                .controlSize(.small)
                .padding(8)
                .background(.regularMaterial)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
    }
}
