import SwiftUI

struct WorkspaceSplitLayout<Sidebar: View, Detail: View>: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, sidebar: sidebar) {
            detail()
        }
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .frame(minWidth: 770, minHeight: 488)
    }
}

extension View {
    func workspaceSidebar(search: Binding<String>) -> some View {
        listStyle(.sidebar)
            .searchable(text: search, placement: .sidebar, prompt: "Search meetings")
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
    }
}
