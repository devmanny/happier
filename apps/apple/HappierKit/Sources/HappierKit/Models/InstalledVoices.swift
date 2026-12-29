#if canImport(AVFoundation)
import AVFoundation

extension SpeechLanguage {
    /// The voices installed on this device, without the novelty ones (Bubbles, Bad News…). Slow the
    /// first time (`speechVoices()` waits on a system accessibility lock): not for the main thread.
    public static func installedVoices() -> [Voice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .map { voice in
                let quality = switch voice.quality {
                case .premium: 2
                case .enhanced: 1
                default: 0
                }
                return Voice(id: voice.identifier, name: voice.name, language: voice.language, quality: quality)
            }
    }
}
#endif
