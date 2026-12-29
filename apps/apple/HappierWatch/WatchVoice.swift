import AVFoundation
import HappierKit
import os
import SwiftUI
import WatchKit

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
    /// What has happened in the reading under way, in case the app doesn't live to tell.
    private static let traceKey = "voice.trace"
    /// Why the system closed the app the last time, when an exception did (`rememberExceptions`).
    private static let exceptionKey = "app.exception"
    /// The last build known to have read a message to the end.
    private static let readWholeKey = "voice.readWhole"

    /// The message being read (`WalkieWords.Line.id`).
    private(set) var speakingId: String?
    /// The audio is running, even if nothing is being said: the app stays awake with the wrist down.
    private(set) var isOn = false

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "voice")
    @ObservationIgnored private var stream: SpeechStream?
    @ObservationIgnored private var lingering: Task<Void, Never>?
    @ObservationIgnored private var waitingOut: Task<Void, Never>?
    @ObservationIgnored private var beating: Task<Void, Never>?
    @ObservationIgnored private let awake = WatchAwake()
    @ObservationIgnored private var trace = SpeechTrace()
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
        awake.onEnd = { [weak self] reason, error in self?.awakeEnded(reason, error) }
        // The app was closed, or watchOS threw it away, in the middle of a message.
        if let left = UserDefaults.standard.stringArray(forKey: Self.traceKey), !left.isEmpty {
            trace = SpeechTrace(events: left)
            trace.note("app gone\(UserDefaults.standard.string(forKey: Self.exceptionKey).map { ": \($0)" } ?? "")", after: 0)
            sendTrace()
        }
        UserDefaults.standard.removeObject(forKey: Self.exceptionKey)
    }

    /// The audio frameworks close the app with an exception Swift can't catch: it leaves why for the report.
    nonisolated static func rememberExceptions() {
        NSSetUncaughtExceptionHandler { exception in
            UserDefaults.standard.set("\(exception.name.rawValue), \(exception.reason ?? "")", forKey: "app.exception")
            UserDefaults.standard.synchronize()
        }
    }

    private func stayAwake() {
        if !awake.start() { note("not awake") }
    }

    /// Opened from a notification, it can start reading before watchOS counts the app as in front.
    func appBecameActive() {
        if isOn { stayAwake() }
    }

    private func awakeEnded(_ reason: WKExtendedRuntimeSessionInvalidationReason, _ error: String?) {
        // The crown, or another app in front: the same as closing it.
        guard reason != .resignedFrontmost else { return WatchCards.shared.appWasLeft("not in front") }
        note("awake ended: \(reason.rawValue)\(error.map { ", error \($0)" } ?? "")")
    }

    /// The sound was taken (a notification's, Siri, a call) or stopped by itself: it goes on from its phrase
    /// as soon as it can.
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
            stop("interrupted")
        }
    }

    // MARK: When it goes quiet

    /// What happened while it read, without a word of what was said: when it was cut short, the iPhone
    /// saves it with its own reports (`happier diagnostics pull`).
    func note(_ event: String) {
        guard isOn else { return }
        trace.note(event, after: Date.now.timeIntervalSince(onSince))
        if speakingId != nil { UserDefaults.standard.set(trace.events, forKey: Self.traceKey) }
    }

    /// `anyway`: also when nothing went wrong.
    private func sendTrace(anyway: Bool = false) {
        defer {
            trace = SpeechTrace()
            UserDefaults.standard.removeObject(forKey: Self.traceKey)
        }
        guard anyway || trace.isWorthReporting else { return }
        PhoneLink.shared.leave(.trace(["watch \(Self.build), watchOS \(WKInterfaceDevice.current().systemVersion)"] + trace.events))
    }

    private static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    /// A second is a second unless the app was frozen: only later can it tell.
    private func beat() {
        beating = Task {
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let gap = last.duration(to: clock.now)
                if gap > .seconds(4), speakingId != nil { note("asleep \(gap.components.seconds) s") }
                last = clock.now
            }
        }
    }

    func toggle(_ line: WalkieWords.Line, in words: WalkieWords) {
        if speakingId == line.id { stop("touched") } else { speak(line, in: words) }
    }

    /// This one now, instead of whatever was being read.
    func speak(_ line: WalkieWords.Line, in words: WalkieWords) { speak([line], in: words) }

    /// These now, in a row.
    func speak(_ lines: [WalkieWords.Line], in words: WalkieWords) {
        stream?.clear()
        add(lines, in: words)
    }

    /// After what's being read.
    func add(_ lines: [WalkieWords.Line], in words: WalkieWords) {
        let messages = lines.compactMap { message($0, in: words) }
        guard !messages.isEmpty, !WatchWalkie.shared.isBusy, turnOn(), let stream else { return }
        lingering?.cancel()
        lingering = nil
        if speakingId == nil { speakingId = messages[0].id }
        stayAwake()
        for message in messages { stream.say(message) }
    }

    /// `why`: for the report, when it cuts a message short. `keepingAudio`: the walkie-talkie takes the audio
    /// right away.
    func stop(_ why: String, keepingAudio: Bool = false) {
        lingering?.cancel()
        lingering = nil
        let halfway = speakingId != nil
        speakingId = nil
        guard isOn else { return }
        waitingOut?.cancel()
        waitingOut = nil
        beating?.cancel()
        beating = nil
        awake.end()
        note(halfway ? "stopped halfway: \(why)" : "stopped: \(why)")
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
            let stream = SpeechStream(onTrace: { event in Task { @MainActor in WatchVoice.shared.note(event) } },
                                      onSilenced: { Task { @MainActor in WatchVoice.shared.interrupted() } }) { id in
                Task { @MainActor in WatchVoice.shared.speaking(id) }
            }
            try stream.start()
            self.stream = stream
            onSince = .now
            isOn = true
            beat()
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
        // Once for each build, also when all went well: from here it's the only way to know that it does.
        let first = !trace.isWorthReporting && UserDefaults.standard.string(forKey: Self.readWholeKey) != Self.build
        if first { UserDefaults.standard.set(Self.build, forKey: Self.readWholeKey) }
        sendTrace(anyway: first)
        // Following a conversation: on for a while, so what comes next is read with the wrist down too.
        guard WatchCards.shared.readsAnswers, !WatchEar.shared.isOn else { return stop("all said") }
        lingering?.cancel()
        lingering = Task {
            try? await Task.sleep(for: .seconds(Self.lingerSeconds))
            if !Task.isCancelled { stop("nothing new") }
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
