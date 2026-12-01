import SwiftUI
import AppKit

/// Root of the Settings window:
///  • `NavigationSplitView` — sidebar with grouped categories + global
///    search field, detail pane shows the selected section.
///  • Live theme — `.preferredColorScheme(...)` driven by
///    `SettingsStore.appearance`; switches Light/Dark/System without
///    reopening the window.
///
/// Opened with ⌘, (standard macOS Settings shortcut).
struct SettingsView: View {

    @Environment(SettingsStore.self) private var store

    @State private var selection: SettingsCategoryID? = .defaultSelection
    @State private var searchQuery: String = ""

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(
                selection: $selection,
                searchQuery: $searchQuery
            )
        } detail: {
            detail
                .navigationSplitViewColumnWidth(min: 480, ideal: 620)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(
            minWidth: 780, idealWidth: 880, maxWidth: .infinity,
            minHeight: 520, idealHeight: 620, maxHeight: .infinity
        )
        .preferredColorScheme(store.appearance.colorScheme)
        .environment(store)
        .onChange(of: searchQuery) { _, _ in
            // Snap the detail view to the first match so the user lands
            // somewhere meaningful instead of staring at a stale page.
            guard !searchQuery.isEmpty,
                  let first = SettingsSearch.filter(query: searchQuery)?.first
            else { return }
            if selection != first.id {
                selection = first.id
            }
        }
        // Deep-link: any caller can post `.selectSettingsCategory` with a
        // `SettingsCategoryID` payload to jump the sidebar to that page.
        .onReceive(NotificationCenter.default.publisher(for: .selectSettingsCategory)) { note in
            guard let target = note.object as? SettingsCategoryID else { return }
            if !searchQuery.isEmpty { searchQuery = "" }
            if selection != target { selection = target }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let id = selection {
            id.content
        } else {
            ContentUnavailableView(
                "Pick a category",
                systemImage: "sidebar.left",
                description: Text("Choose a section in the sidebar, or search above to jump to a setting.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

#Preview {
    SettingsView()
        .environment(SettingsStore())
}
