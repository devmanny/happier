import AVFoundation
import HappierKit
import os
import SwiftUI

/// Reads a message aloud on the watch, with its own system voices and the languages and pace the
/// iPhone reads with. Oído, if it's listening, lends the audio meanwhile: it would hear the watch.
@MainActor
@Observable
final class WatchVoice: NSObject {
    static let shared = WatchVoice()

    /// The message being read (`WalkieWords.Line.id`).
    private(set) var speakingId: String?

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "voice")
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var last: ObjectIdentifier?
    @ObservationIgnored private var voices: [SpeechLanguage.Voice] = []

    private override init() {
        super.init()
        synthesizer.delegate = self
        Task {
            voices = await Task.detached { SpeechLanguage.installedVoices() }.value
        }
    }

    func toggle(_ line: WalkieWords.Line, in words: WalkieWords) {
        if speakingId == line.id { stop() } else { speak(line, in: words) }
    }

    func speak(_ line: WalkieWords.Line, in words: WalkieWords) {
        let sentences = SpokenText.sentences(markdown: line.text)
        guard !sentences.isEmpty, !WatchWalkie.shared.isTalking else { return }
        stop(keepingAudio: true)
        WatchEar.shared.lendMicrophone()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)
        } catch {
            log.error("couldn't read aloud: \(String(describing: error), privacy: .public)")
            release()
            return
        }
        let allowed = SpeechLanguage.readingLanguages(preferred: Locale.preferredLanguages, chosen: words.languages ?? [])
        let language = SpeechLanguage.readingLanguage(for: sentences.joined(separator: " "), allowed: allowed)
        let voice = SpeechLanguage.voice(for: language, region: Locale.current.region?.identifier, among: voices, chosen: nil)
            .flatMap { AVSpeechSynthesisVoice(identifier: $0.id) } ?? AVSpeechSynthesisVoice(language: language)
        let rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(words.rate ?? 1.2), AVSpeechUtteranceMinimumSpeechRate),
                       AVSpeechUtteranceMaximumSpeechRate)
        speakingId = line.id
        for sentence in sentences {
            let utterance = AVSpeechUtterance(string: sentence)
            utterance.voice = voice
            utterance.rate = rate
            last = ObjectIdentifier(utterance)
            synthesizer.speak(utterance)
        }
    }

    /// `keepingAudio`: something else here takes the audio right away (the walkie-talkie, another message).
    func stop(keepingAudio: Bool = false) {
        guard speakingId != nil else { return }
        speakingId = nil
        last = nil
        synthesizer.stopSpeaking(at: .immediate)
        if !keepingAudio { release() }
    }

    private func finished(_ utterance: ObjectIdentifier) {
        guard utterance == last else { return }
        speakingId = nil
        last = nil
        release()
    }

    private func release() {
        WatchMicrophone.release()
        WatchEar.shared.takeMicrophoneBack()
    }
}

extension WatchVoice: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in finished(id) }
    }
}
