import AppIntents

/// "Push to Talk" (the walkie-talkie) for the Action button and Control Center (`TalkControl`), Siri and
/// Shortcuts: opens the conversations to choose whom to talk to, with nothing recorded yet, or sends what is
/// being said (`WatchCards.calledFromOutside`). Compiled in the widgets too, which offer the control; the
/// system runs it in the app.
struct ToggleWalkieIntent: AppIntent {
    static let title: LocalizedStringResource = "Push to Talk"
    // No Apple product names here (ITMS-90626), as in `ToggleOidoIntent`; Walkie-Talkie is one of its watch apps.
    static let description = IntentDescription("Opens your conversations to choose who to talk to. While you're talking, it sends what you said.")
    static let openAppWhenRun = true
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WATCH_WIDGETS
        WatchCards.shared.calledFromOutside()
        #endif
        return .result()
    }
}
