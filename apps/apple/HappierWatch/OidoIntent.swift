import AppIntents
import WatchKit

/// "Oído" on the watch, for the Ultra's Action button (Settings › Action Button › Shortcut), Siri and
/// Shortcuts: listens, or stops if it's listening. It opens the app, because watchOS starts a
/// recording only with the app in front; a tap on the wrist says which way it went.
struct ToggleOidoIntent: AppIntent {
    static let title: LocalizedStringResource = "Oído"
    static let description = IntentDescription("Starts listening with Oído on this watch, or stops it. Your iPhone sends what's said to your Mac for transcription.")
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
