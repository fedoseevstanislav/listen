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
    func workspaceSidebar() -> some View {
        listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
    }
}
