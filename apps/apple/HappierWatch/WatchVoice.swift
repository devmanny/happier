import AVFoundation
import HappierKit
import os
import SwiftUI

/// Reads messages aloud on the watch, one after another in one stream (`SpeechStream`), with its own
/// voices and the languages and pace the iPhone reads with. Oído, if it's listening, lends the audio
/// meanwhile: it would hear the watch.
@MainActor
@Observable
final class WatchVoice {
    static let shared = WatchVoice()
    /// How long it stays on after the last word, waiting for more, when it reads what arrives.
    private static let lingerSeconds = 300.0
    /// Longer than this (an answered call), what was being read isn't picked up again.
    private static let interruptionSeconds = 20

    /// The message being read (`WalkieWords.Line.id`).
    private(set) var speakingId: String?
    /// The audio is running, even if nothing is being said: the app stays awake with the wrist down.
    private(set) var isOn = false

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "voice")
    @ObservationIgnored private var stream: SpeechStream?
    @ObservationIgnored private var lingering: Task<Void, Never>?
    @ObservationIgnored private var waitingOut: Task<Void, Never>?
    @ObservationIgnored private var trace: [String] = []
    @ObservationIgnored private var onSince = Date.now
    @ObservationIgnored private var voices: [SpeechLanguage.Voice] = []
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        Task { voices = await Task.detached { SpeechLanguage.installedVoices() }.value }
        // A notification's sound, Siri, a call: it doesn't talk over them, and goes on after a short one.
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init) == .began else { return }
            MainActor.assumeIsolated { self?.interrupted() }
        }
    }

    private func interrupted() {
        guard isOn, let stream, waitingOut == nil else { return }
        stream.interrupt()
        waitingOut = Task {
            defer { waitingOut = nil }
            for _ in 0..<Self.interruptionSeconds {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, isOn, self.stream === stream else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    try stream.resume()
                    return
                } catch {
                    log.notice("reading waits for the audio: \(String(describing: error), privacy: .public)")
                }
            }
            note("gave up after an interruption")
            stop()
        }
    }

    // MARK: When it goes quiet

    /// What happened while it read, without a word of what was said: when it stopped by itself, the iPhone
    /// saves it with its own reports (`happier diagnostics pull`).
    func note(_ event: String) {
        guard isOn else { return }
        trace.append(String(format: "%.1f %@", Date.now.timeIntervalSince(onSince), event))
        if trace.count > 120 { trace.removeFirst(trace.count - 120) }
    }

    private func sendTrace() {
        defer { trace = [] }
        let signs = ["interrupted", "stuck", "nothing", "ran out", "output changed", "left the screen", "gave up"]
        guard trace.contains(where: { line in signs.contains { line.contains($0) } }) else { return }
        PhoneLink.shared.leave(.trace(trace))
    }

    func toggle(_ line: WalkieWords.Line, in words: WalkieWords) {
        if speakingId == line.id { stop() } else { speak(line, in: words) }
    }

    /// This one now, instead of whatever was being read.
    func speak(_ line: WalkieWords.Line, in words: WalkieWords) {
        stream?.clear()
        add([line], in: words)
    }

    /// After what's being read.
    func add(_ lines: [WalkieWords.Line], in words: WalkieWords) {
        let messages = lines.compactMap { message($0, in: words) }
        guard !messages.isEmpty, !WatchWalkie.shared.isBusy, turnOn(), let stream else { return }
        lingering?.cancel()
        lingering = nil
        if speakingId == nil { speakingId = messages[0].id }
        for message in messages { stream.say(message) }
    }

    /// `keepingAudio`: the walkie-talkie takes the audio right away.
    func stop(keepingAudio: Bool = false) {
        lingering?.cancel()
        lingering = nil
        speakingId = nil
        guard isOn else { return }
        waitingOut?.cancel()
        waitingOut = nil
        note("stopped")
        sendTrace()
        stream?.stop()
        stream = nil
        isOn = false
        guard !keepingAudio else { return }
        WatchMicrophone.release()
        WatchEar.shared.takeMicrophoneBack()
    }

    private func turnOn() -> Bool {
        guard !isOn else { return true }
        WatchEar.shared.lendMicrophone()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            // Each reading its own stream: what an old one still has to say about itself doesn't count.
            let stream = SpeechStream(onTrace: { event in Task { @MainActor in WatchVoice.shared.note(event) } }) { id in
                Task { @MainActor in WatchVoice.shared.speaking(id) }
            }
            try stream.start()
            self.stream = stream
            onSince = .now
            isOn = true
            return true
        } catch {
            log.error("couldn't read aloud: \(String(describing: error), privacy: .public)")
            WatchMicrophone.release()
            WatchEar.shared.takeMicrophoneBack()
            return false
        }
    }

    private func speaking(_ id: String?) {
        guard isOn else { return }
        speakingId = id
        guard id == nil else { return }
        sendTrace()
        // Following a conversation: on for a while, so what comes next is read with the wrist down too.
        guard WatchCards.shared.readsAnswers, !WatchEar.shared.isOn else { return stop() }
        lingering?.cancel()
        lingering = Task {
            try? await Task.sleep(for: .seconds(Self.lingerSeconds))
            if !Task.isCancelled { stop() }
        }
    }

    private func message(_ line: WalkieWords.Line, in words: WalkieWords) -> SpeechStream.Message? {
        let pieces = SpokenText.pieces(markdown: line.text)
        guard !pieces.isEmpty else { return nil }
        let allowed = SpeechLanguage.readingLanguages(preferred: Locale.preferredLanguages, chosen: words.languages ?? [])
        let language = SpeechLanguage.readingLanguage(for: pieces.joined(separator: " "), allowed: allowed)
        let region = Locale.current.region?.identifier
        // The most natural one installed, else the system's for the region (Mexican Spanish on a US watch).
        let voice = SpeechLanguage.voice(for: language, region: region, among: voices, chosen: nil)?.id
            ?? [region.map { "\(language)-\($0)" }, language == "es" ? "es-MX" : nil].compactMap(\.self)
            .lazy.compactMap { AVSpeechSynthesisVoice(language: $0)?.identifier }.first
        let rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(words.rate ?? 1.2), AVSpeechUtteranceMinimumSpeechRate),
                       AVSpeechUtteranceMaximumSpeechRate)
        return SpeechStream.Message(id: line.id, pieces: pieces, voiceId: voice, language: language, rate: rate)
    }
}
