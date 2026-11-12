import AppKit
import Testing
@testable import MeetAndNote

struct MeetAndNoteTests {

    @Test func allPresenceModesUseRegularActivation() {
        for mode in AppPresenceMode.allCases {
            #expect(mode.activationPolicy == .regular)
            #expect(mode.showsMenuBarItem)
        }
    }

    @MainActor
    @Test func presenceLoadsWithDockAndMenuBar() {
        #expect(SettingsStore.loadAppPresenceMode() == .both)
        #expect(SettingsStore().appPresenceMode == .both)
    }

}
