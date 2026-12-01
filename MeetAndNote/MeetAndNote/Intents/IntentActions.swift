import Foundation

/// App Intents are instantiated by the system in a fresh, ephemeral
/// context — they don't have direct access to our coordinator, the
/// `CaptionStream`, or any in-memory state. This singleton bridges
/// them: at app launch the coordinator publishes its action closures
/// here, and an intent's `perform()` simply invokes them.
///
/// We don't carry any state beyond closures. If an intent fires while
/// the closures haven't been wired yet (very early launch, extension
/// context), perform() returns silently — the user just sees no effect.
@MainActor
final class IntentActions {
    static let shared = IntentActions()
    private init() {}

    /// Toggle the Main HUD (two-column captions chat).
    var toggleMainHUD: (() -> Void)?

    /// Toggle the CC HUD (movie-style subtitle strip).
    var toggleCCHUD: (() -> Void)?
}
