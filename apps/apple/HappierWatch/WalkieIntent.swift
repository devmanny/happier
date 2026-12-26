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
        let phone = PhoneLink.shared, walkie = WatchWalkie.shared
        if phone.path.last != .walkie { phone.path = [.walkie] }
        guard let context = phone.walkie, context.hasComputer else {
            WKInterfaceDevice.current().play(.failure)
            return .result()
        }
        walkie.toggle(for: context.targetId)
        // The screen says why; the shortcut has nothing to add.
        return .result()
    }
}
