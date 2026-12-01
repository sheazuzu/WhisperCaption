import AppKit
import SwiftUI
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

    @MainActor
    @Test func appearanceOffersOnlySystemLightAndDark() {
        #expect(AppearanceMode.allCases == [.system, .light, .dark])
        #expect(AppearanceMode.system.colorScheme == nil)
        #expect(AppearanceMode.light.colorScheme == .light)
        #expect(AppearanceMode.dark.colorScheme == .dark)
    }

    @MainActor
    @Test func legacySettingsWindowPreferencesAreIgnored() {
        let defaults = UserDefaults.standard
        let opacityKey = "MeetAndNote.settings.settingsHUDOpacity"
        let onTopKey = "MeetAndNote.settings.settingsHUDAlwaysOnTop"
        let oldOpacity = defaults.object(forKey: opacityKey)
        let oldOnTop = defaults.object(forKey: onTopKey)
        defer {
            defaults.set(oldOpacity, forKey: opacityKey)
            defaults.set(oldOnTop, forKey: onTopKey)
        }
        defaults.set(0.2, forKey: opacityKey)
        defaults.set(true, forKey: onTopKey)

        let settings = SettingsStore()
        #expect(HUDDescriptor.all.map(\.id) == ["cc", "main"])
        #expect(HUDDescriptor.descriptor(forID: "settings") == nil)
        #expect(settings.hudOpacity["settings"] == nil)
        #expect(settings.hudAlwaysOnTop["settings"] == nil)
        #expect(HUDDescriptor.descriptor(forID: "main") != nil)
        #expect(HUDDescriptor.descriptor(forID: "cc") != nil)
    }

    @MainActor
    @Test func settingsSearchDoesNotAdvertiseRemovedControls() {
        let categories: [SettingsCategoryID] = [.appearance, .windows, .ccHUD, .hotkeys]
        for category in categories {
            let descriptor = category.descriptor
            let searchable = ([descriptor.title, descriptor.subtitle] + descriptor.keywords)
                .joined(separator: " ").lowercased()
            for removed in ["screenshot", "accent", "colour", "color", "settings hud"] {
                #expect(!searchable.contains(removed))
            }
        }
    }

}
