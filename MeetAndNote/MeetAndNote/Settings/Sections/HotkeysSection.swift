import SwiftUI

/// Global hot keys. The recorder field is
/// `HotkeyRecorderField` from `Hotkeys/HotkeyRecorderField.swift`.
struct HotkeysSection: View {

    @Environment(SettingsStore.self) private var store
    private let descriptor = SettingsCategoryID.hotkeys.descriptor

    var body: some View {
        @Bindable var store = store

        SectionShell(descriptor: descriptor) {

            SettingsCard(
                title: "Global hot keys",
                footer: "These shortcuts work system-wide while MeetAndNote is running, even when the app is in the background. Press a combination with at least one modifier (⌃ ⌥ ⌘ ⇧). Press Esc to cancel recording. Use Clear to unbind. Note that some apps (Zoom, Teams) reserve their own shortcuts — pick a combo they don't use. Unbound actions can still be triggered via Shortcuts, App Intents, and Stream Deck."
            ) {
                VStack(spacing: 0) {
                    hotkeyRow(
                        title: "Toggle Main HUD",
                        subtitle: "Show or hide the two-column captions chat window.",
                        binding: $store.mainHUDToggleHotkey
                    )
                    SettingsRowDivider()
                    hotkeyRow(
                        title: "Toggle CC HUD",
                        subtitle: "Caption strip at the bottom of the screen. Shows the last two system replies; hidden when there are none. Pressing again hides it.",
                        binding: $store.ccHUDToggleHotkey
                    )

                    SettingsRowDivider()

                    HStack {
                        Spacer()
                        Button("Clear all") {
                            store.mainHUDToggleHotkey   = .empty
                            store.ccHUDToggleHotkey     = .empty
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func hotkeyRow(
        title: String,
        subtitle: String,
        binding: Binding<HotkeyDescriptor>
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsRowLabel(title: title, subtitle: subtitle)
            Spacer(minLength: 12)
            HotkeyRecorderField(descriptor: binding)
                .frame(minWidth: 170)
        }
    }
}

#Preview {
    HotkeysSection()
        .environment(SettingsStore())
        .frame(width: 720, height: 700)
}
