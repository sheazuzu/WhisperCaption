import AppIntents
import Foundation

/// App Intents make the app's actions reachable from outside our own UI:
///
///   - The Shortcuts app (programmable workflows, Apple Watch face,
///     iPhone home, Spotlight, Siri).
///   - `shortcuts run "..."` from any terminal / launcher / Hammerspoon /
///     Karabiner / Keyboard Maestro / cron.
///   - AppleScript / Apple Events — works from osascript and any
///     automation tool that speaks AE.
///   - Stream Deck / Razer Stream Controller plugins: those macropads
///     include "Run Shortcut" actions out of the box.
///
/// All intents are `openAppWhenRun = true`. With `false`, macOS runs the
/// intent in `BackgroundShortcutRunner` — a system-extension process that
/// has no access to our `IntentActions.shared` singleton, our actor state,
/// the audio pipeline or the caption stream. The intent then fails with
/// `LNContextErrorDomain code 2002` ("internal error"). With `true`,
/// macOS guarantees execution inside the host app process where the
/// singleton is populated.

struct ToggleMainHUDIntent: AppIntent {

    static var title: LocalizedStringResource = "Toggle Main HUD"
    static var description = IntentDescription(
        "Show or hide the two-column captions chat window.",
        categoryName: "MeetAndNote"
    )

    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentActions.shared.toggleMainHUD?()
        return .result()
    }
}

struct ToggleCCHUDIntent: AppIntent {

    static var title: LocalizedStringResource = "Toggle CC HUD"
    static var description = IntentDescription(
        "Show or hide the bottom-of-screen subtitle strip that mirrors the system-side audio.",
        categoryName: "MeetAndNote"
    )

    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentActions.shared.toggleCCHUD?()
        return .result()
    }
}

/// Surfaces intents in the Shortcuts app under a MeetAndNote section.
struct MeetAndNoteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleMainHUDIntent(),
            phrases: [
                "Toggle \(.applicationName) main window",
                "Open \(.applicationName)",
            ],
            shortTitle: "Toggle Main HUD",
            systemImageName: "rectangle.and.text.magnifyingglass"
        )
        AppShortcut(
            intent: ToggleCCHUDIntent(),
            phrases: [
                "Toggle \(.applicationName) subtitles",
                "Show \(.applicationName) captions",
            ],
            shortTitle: "Toggle CC HUD",
            systemImageName: "captions.bubble"
        )
    }
}
