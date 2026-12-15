import AppIntents
import WatchKit

/// "Oído" on the watch, for the Ultra's Action button (Settings › Action Button › Shortcut), Siri and
/// Shortcuts: listens, or stops if it's listening. It opens the app, because watchOS starts a
/// recording only with the app in front; a tap on the wrist says which way it went.
struct ToggleOidoIntent: AppIntent {
    static let title: LocalizedStringResource = "Oído"
    // App Store Connect rejects a build whose intent text names Apple's products (ITMS-90626 for
    // "iPhone" and "Mac" here, Dec 2026): `upload.sh` refuses such words before archiving.
    static let description = IntentDescription("Starts listening with Oído on this watch, or stops it. What it hears is transcribed on your computer.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ear = WatchEar.shared
        if ear.isListening {
            ear.stop()
            WKInterfaceDevice.current().play(.stop)
            return .result(dialog: "Oído stopped.")
        }
        await ear.start()
        switch ear.state {
        case .failed(let reason):
            WKInterfaceDevice.current().play(.failure)
            throw WatchIntentError.failed(reason)
        default:
            WKInterfaceDevice.current().play(.start)
            return .result(dialog: "Oído is listening.")
        }
    }
}
