import AppIntents
import WatchKit

/// "Push to Talk" (the walkie-talkie) for the Action button and Control Center (`TalkControl`), Siri and
/// Shortcuts: one press starts talking to the conversation chosen, the next sends it. It opens the app,
/// because watchOS starts a recording only with the app in front. Compiled in the widgets too, which offer
/// the control; the system runs it in the app.
struct ToggleWalkieIntent: AppIntent {
    static let title: LocalizedStringResource = "Push to Talk"
    // No Apple product names here (ITMS-90626), as in `ToggleOidoIntent`; Walkie-Talkie is one of its watch apps.
    static let description = IntentDescription("Starts talking to the conversation you chose. Run it again to send what you said.")
    static let openAppWhenRun = true
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WATCH_WIDGETS
        guard PhoneLink.shared.walkie?.hasComputer == true else {
            WKInterfaceDevice.current().play(.failure)
            return .result()
        }
        // In front a moment after it's asked to: no recording starts before.
        for _ in 0..<20 where WKApplication.shared().applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
        WatchWalkie.shared.toggle(for: WatchCards.shared.receiverForTalking())
        #endif
        // The screen says why it couldn't; the shortcut has nothing to add.
        return .result()
    }
}
