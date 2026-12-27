import AppIntents
import WatchKit

/// "Push to Talk" (the walkie-talkie) for the Action button (Settings › Action Button › Shortcut), Siri and Shortcuts:
/// one press starts talking to the conversation chosen, the next sends it. It opens the app, because
/// watchOS starts a recording only with the app in front.
struct ToggleWalkieIntent: AppIntent {
    static let title: LocalizedStringResource = "Push to Talk"
    // No Apple product names here (ITMS-90626), as in `ToggleOidoIntent`; Walkie-Talkie is one of its watch apps.
    static let description = IntentDescription("Starts talking to the conversation you chose. Run it again to send what you said.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        guard PhoneLink.shared.walkie?.hasComputer == true else {
            WKInterfaceDevice.current().play(.failure)
            return .result()
        }
        WatchWalkie.shared.toggle(for: WatchCards.shared.receiverForTalking())
        // The screen says why; the shortcut has nothing to add.
        return .result()
    }
}
