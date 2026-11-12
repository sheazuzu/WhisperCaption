import SwiftUI

/// Audio-input switch + screen-capture invisibility. Per-window opacity
/// and on-top flags live in `Windows`; `Hide from screen capture` is a
/// privacy toggle that applies to every window the app owns, which is
/// why it sits here.
struct PrivacySection: View {

    @Environment(SettingsStore.self) private var store
    private let descriptor = SettingsCategoryID.privacy.descriptor

    var body: some View {
        @Bindable var store = store

        SectionShell(descriptor: descriptor) {
            SettingsCard(
                title: "Audio inputs",
                footer: "Each switch controls one capture pipeline. Turn one off to free the Apple Neural Engine from running two pipelines at once (noticeably faster on the `medium` Whisper model). At least one must stay on — the app refuses to Start when both are off. Applies on next Start."
            ) {
                Toggle(isOn: $store.captureMicrophone) {
                    SettingsRowLabel(
                        title: "Capture microphone",
                        subtitle: "When off, the app only transcribes what macOS is playing."
                    )
                }
                .toggleStyle(.switch)
                .disabled(!store.captureSystemAudio)
                .help(store.captureSystemAudio ? "" : "At least one audio source must stay on.")

                Toggle(isOn: $store.captureSystemAudio) {
                    SettingsRowLabel(
                        title: "Capture system audio",
                        subtitle: "When off, the app only transcribes you (microphone only). No Screen Recording prompt."
                    )
                }
                .toggleStyle(.switch)
                .disabled(!store.captureMicrophone)
                .help(store.captureMicrophone ? "" : "At least one audio source must stay on.")
            }

            SettingsCard(
                title: "Speakerphone mode",
                footer: "On speaker, the loudspeaker's output gets picked up by the microphone and the same sentence gets transcribed twice — once from the real system-audio tap, once from the mic. This toggle pauses the mic pipeline while system audio is actively playing. The VU meter still animates so you can tell the mic is physically listening. Harmless with headphones."
            ) {
                Toggle(isOn: $store.suppressMicWhileSystemPlays) {
                    SettingsRowLabel(
                        title: "Suppress mic while system audio is playing",
                        subtitle: "Prevents double transcription when using the speaker instead of headphones."
                    )
                }
                .toggleStyle(.switch)
                .disabled(!store.captureMicrophone)
            }

            SettingsCard(
                title: "Screen capture",
                footer: "Single switch that applies to ALL windows. Compositor-level filtering — windows are not rendered as black to other apps, they're not there at all."
            ) {
                Toggle(isOn: $store.windowsHiddenFromCapture) {
                    SettingsRowLabel(
                        title: "Hide from screen capture",
                        subtitle: "Invisible to Zoom, Teams, Webex, OBS, ScreenCaptureKit, and the system screenshot tool."
                    )
                }
                .toggleStyle(.switch)
            }
        }
    }
}

#Preview {
    PrivacySection()
        .environment(SettingsStore())
        .frame(width: 720, height: 700)
}
