#if canImport(AVFoundation)
import AVFoundation
import os

/// Text spoken as one unbroken stream of audio, whatever its length. The system's synthesizer plays one
/// utterance after another with the app deciding each time what's next: on the watch, with the wrist down,
/// the app was suspended in the pause between two and a long message came out in bursts (Dec 2026). Here
/// the voice is synthesized ahead into a player that never stops, so there's always audio running until
/// the last word, and a slow synthesizer waits for a few seconds of speech instead of stuttering.
public final class SpeechStream: @unchecked Sendable {
    public struct Message: Sendable {
        public let id: String
        /// `SpokenText.pieces`.
        public let pieces: [String]
        public let voiceId: String?
        public let language: String
        public let rate: Float

        public init(id: String, pieces: [String], voiceId: String?, language: String, rate: Float) {
            self.id = id
            self.pieces = pieces
            self.voiceId = voiceId
            self.language = language
            self.rate = rate
        }
    }

    private static let log = Logger(subsystem: "dev.happier.apple", category: "speech")
    static let sampleRate = 24_000.0
    /// Enough speech ready to start, and to go on after running out.
    private static let startSeconds = 0.4, resumeSeconds = 3.0
    /// A long message isn't held whole in memory.
    private static let aheadSeconds = 40.0
    /// A piece that gives nothing for this long isn't coming.
    private let patience: Double

    /// Everything below is touched only on this queue.
    private let queue = DispatchQueue(label: "dev.happier.speech-stream", qos: .userInitiated)
    private let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private let makeSynthesizer: @Sendable () -> AVSpeechSynthesizer
    private var synthesizer: AVSpeechSynthesizer
    private var ending: Ending?
    private let format = AVAudioFormat(standardFormatWithSampleRate: SpeechStream.sampleRate, channels: 1)!
    private let onSpeaking: @Sendable (String?) -> Void
    private var messages: [Message] = []
    /// The piece being synthesized: of `messages[synthesizing.message]`.
    private var synthesizing: (message: Int, piece: Int)?
    /// Changes with each piece and each stop: what a finished or stopped one still says is ignored.
    private var turn = 0
    private var converter: AVAudioConverter?
    private var ahead: AVAudioFramePosition = 0
    private var playing = false
    private var ranOut = false
    private var heardId: String?
    private var running = false
    /// The piece being heard: where to go on from after an interruption.
    private var heardAt = (message: 0, piece: 0)
    private var interrupted = false
    /// Changes each time it starts sounding: only the last one's `watchPlayhead` counts.
    private var timesStarted = 0
    /// Times in a row the sound stopped by itself without a phrase in between.
    private var silences = 0
    private static let mostSilences = 3
    /// Since when the piece being synthesized has given nothing, and whether it was tried again.
    private var lastSign = Date.distantPast, triedAgain = false, synthesizingGave = false
    /// What happened, without a word of what was said: for a report when it goes quiet (`onTrace`).
    private let onTrace: (@Sendable (String) -> Void)?
    private let onSilenced: @Sendable () -> Void
    /// Changes when everything is said or forgotten: a buffer from before then doesn't count.
    private var epoch = 0
    private var observer: NSObjectProtocol?

    /// `onSpeaking`: the message heard from now on, nil when all have been said. `onSilenced`: the system
    /// stopped the sound; it stays quiet, keeping the place, until `resume()`. Called on a queue of its own.
    public convenience init(onTrace: (@Sendable (String) -> Void)? = nil, onSilenced: @escaping @Sendable () -> Void,
                            onSpeaking: @escaping @Sendable (String?) -> Void) {
        self.init(volume: 1, onTrace: onTrace, onSilenced: onSilenced, onSpeaking: onSpeaking)
    }

    init(volume: Float, patience: Double = 6, makeSynthesizer: @escaping @Sendable () -> AVSpeechSynthesizer = { AVSpeechSynthesizer() },
         onTrace: (@Sendable (String) -> Void)? = nil, onSilenced: @escaping @Sendable () -> Void = {},
         onSpeaking: @escaping @Sendable (String?) -> Void) {
        self.onSpeaking = onSpeaking
        self.onSilenced = onSilenced
        self.onTrace = onTrace
        self.patience = patience
        self.makeSynthesizer = makeSynthesizer
        synthesizer = makeSynthesizer()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        // Headphones came or went: the engine stops itself.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.engine.isRunning else { return }
                self.silenced("output changed")
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// The audio starts running, silent until there's something to say: that alone keeps the app awake.
    public func start() throws {
        try queue.sync {
            guard !running else { return }
            engine.prepare()
            try engine.start()
            running = true
        }
    }

    /// Said after what's already waiting.
    public func say(_ message: Message) {
        guard !message.pieces.isEmpty else { return }
        queue.async {
            self.messages.append(message)
            self.onTrace?("say \(message.pieces.count) pieces")
            if self.synthesizing == nil, !self.interrupted { self.synthesize(message: self.messages.count - 1, piece: 0) }
        }
    }

    /// Stops talking at once and forgets what was waiting; the audio keeps running.
    public func clear() { queue.sync { forget() } }

    public func stop() {
        queue.sync {
            forget()
            engine.stop()
            running = false
        }
    }

    /// Something else took the audio (a call, Siri, a notification's sound): quiet, keeping the place.
    public func interrupt() {
        queue.sync {
            guard running, !interrupted else { return }
            interrupted = true
            onTrace?("interrupted at \(heardAt.message).\(heardAt.piece) of \(messages.count)")
            halt()
        }
    }

    /// The sound stopped and nobody said why.
    private func silenced(_ what: String) {
        guard running, !interrupted else { return }
        onTrace?("\(what) at \(heardAt.message).\(heardAt.piece) of \(messages.count)")
        silences += 1
        guard silences <= Self.mostSilences else {
            let wasReading = heardId != nil
            forget()
            onTrace?("gave up")
            if wasReading { onSpeaking(nil) }
            return
        }
        interrupted = true
        halt()
        onSilenced()
    }

    /// Goes on from the piece it was in.
    public func resume() throws {
        try queue.sync {
            guard running, interrupted else { return }
            try goOnFromHere()
            interrupted = false
            onTrace?("resumed")
        }
    }

    private func goOnFromHere() throws {
        if !engine.isRunning { try engine.start() }
        if messages.indices.contains(heardAt.message) { synthesize(message: heardAt.message, piece: heardAt.piece) }
    }

    private func forget() {
        halt()
        messages = []
        heardAt = (0, 0)
        heardId = nil
        interrupted = false
        silences = 0
    }

    /// Nothing of what's on its way counts any more.
    private func halt() {
        turn += 1
        epoch += 1
        if synthesizing != nil {
            // Stopped halfway, it cuts the next piece short too: a new one.
            synthesizer.delegate = nil
            synthesizer.stopSpeaking(at: .immediate)
            synthesizer = makeSynthesizer()
        }
        player.stop()
        synthesizing = nil
        next = nil
        ahead = 0
        playing = false
        ranOut = false
    }

    // MARK: Synthesizing ahead

    private func synthesize(message: Int, piece: Int) {
        synthesizing = (message, piece)
        turn += 1
        let turn = turn, source = messages[message]
        let utterance = AVSpeechUtterance(string: source.pieces[piece])
        utterance.voice = source.voiceId.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? AVSpeechSynthesisVoice(language: source.language)
        utterance.rate = source.rate
        // The end comes as an empty buffer on some systems and only to the delegate on others.
        let done: @Sendable () -> Void = { [weak self] in self?.queue.async { self?.pieceDone(turn) } }
        // On those where it's both, the delegate hears of it once the next piece is under way.
        ending = Ending(utterance, done)
        lastSign = .now
        watch(turn)
        synthesizer.delegate = ending
        synthesizer.write(utterance) { [weak self] buffer in
            guard let self, let buffer = buffer as? AVAudioPCMBuffer else { return }
            guard buffer.frameLength > 0 else { return done() }
            nonisolated(unsafe) let copy = buffer.copy() as? AVAudioPCMBuffer
            self.queue.async {
                guard turn == self.turn, let copy, let converted = self.convert(copy) else { return }
                self.lastSign = .now
                self.schedule(converted, of: source.id, at: (message, piece))
            }
        }
    }

    private final class Ending: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let utterance: ObjectIdentifier
        private let done: @Sendable () -> Void
        init(_ utterance: AVSpeechUtterance, _ done: @escaping @Sendable () -> Void) {
            self.utterance = ObjectIdentifier(utterance)
            self.done = done
        }
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { ended(utterance) }
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { ended(utterance) }
        private func ended(_ utterance: AVSpeechUtterance) {
            if ObjectIdentifier(utterance) == self.utterance { done() }
        }
    }

    /// The synthesizer may never say it's done, nor anything at all: the piece is tried once more with
    /// another one, and then left out rather than everything after it.
    private func watch(_ turn: Int) {
        queue.asyncAfter(deadline: .now() + self.patience / 2) { [weak self] in
            guard let self, turn == self.turn, let (message, piece) = self.synthesizing, self.next == nil else { return }
            guard Date.now.timeIntervalSince(self.lastSign) >= self.patience else { return self.watch(turn) }
            self.onTrace?("stuck at \(message).\(piece)")
            self.synthesizer.delegate = nil
            self.synthesizer.stopSpeaking(at: .immediate)
            self.synthesizer = self.makeSynthesizer()
            if self.triedAgain || self.synthesizingGave { return self.pieceDone(turn) }
            self.triedAgain = true
            self.synthesize(message: message, piece: piece)
        }
    }

    private func pieceDone(_ turn: Int) {
        guard turn == self.turn, let (message, piece) = synthesizing else { return }
        // Said once: a second end for the same piece changes nothing.
        self.turn += 1
        triedAgain = false
        if !synthesizingGave { onTrace?("nothing for \(message).\(piece)") }
        synthesizingGave = false
        if piece + 1 < messages[message].pieces.count {
            next = (message, piece + 1)
        } else if message + 1 < messages.count {
            next = (message + 1, 0)
        } else {
            next = nil
            synthesizing = nil
        }
        goOn()
    }

    /// The next piece, waiting while there's plenty ready.
    private var next: (message: Int, piece: Int)?

    private func goOn() {
        if let next, Double(ahead) / Self.sampleRate < Self.aheadSeconds {
            self.next = nil
            synthesize(message: next.message, piece: next.piece)
        }
        if synthesizing == nil, self.next == nil, ahead == 0 { return allSaid() }
        play()
    }

    private func allSaid() {
        guard !messages.isEmpty else { return }
        epoch += 1
        player.stop()
        playing = false
        ranOut = false
        messages = []
        heardAt = (0, 0)
        onTrace?("all said")
        hear(nil)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 64
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = fed ? .noDataNow : .haveData
            defer { fed = true }
            return fed ? nil : buffer
        }
        guard status != .error else {
            Self.log.error("speech not converted: \(String(describing: error), privacy: .public)")
            return nil
        }
        return output
    }

    // MARK: Playing

    private func schedule(_ buffer: AVAudioPCMBuffer, of id: String, at place: (message: Int, piece: Int)) {
        guard buffer.frameLength > 0 else { return }
        synthesizingGave = true
        let frames = AVAudioFramePosition(buffer.frameLength), epoch = epoch
        ahead += frames
        if heardId == nil { hear(id) }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async { self?.played(frames, of: id, at: place, epoch: epoch) }
        }
        play()
    }

    private func played(_ frames: AVAudioFramePosition, of id: String, at place: (message: Int, piece: Int), epoch: Int) {
        // From before a stop.
        guard epoch == self.epoch else { return }
        // An engine that stops gives everything it still had to say as played.
        guard engine.isRunning else { return silenced("went silent") }
        silences = 0
        ahead -= frames
        heardAt = place
        if heardId != id { hear(id) }
        if ahead == 0, synthesizing != nil || next != nil {
            onTrace?("ran out at \(place.message).\(place.piece)")
            // The synthesizer fell behind: a few seconds ready before going on, not word by word.
            player.pause()
            playing = false
            ranOut = true
        }
        goOn()
    }

    private func play() {
        guard running, !playing, ahead > 0 else { return }
        let ready = Double(ahead) / Self.sampleRate
        guard synthesizing == nil || ready >= (ranOut ? Self.resumeSeconds : Self.startSeconds) else { return }
        // Asked to play with the engine stopped, the player closes the app.
        guard engine.isRunning else { return silenced("went silent") }
        playing = true
        player.play()
        timesStarted += 1
        watchPlayhead(timesStarted, was: nil)
    }

    /// The system can stop the sound without a word: on the watch, the app is frozen when the screen dims.
    private func watchPlayhead(_ time: Int, was: AVAudioFramePosition?) {
        queue.asyncAfter(deadline: .now() + patience / 2) { [weak self] in
            guard let self, time == self.timesStarted, self.playing else { return }
            let playhead = Self.position(of: self.player, at: self.player.lastRenderTime)
            if let playhead, playhead != was { return self.watchPlayhead(time, was: playhead) }
            self.silenced("went silent")
        }
    }

    /// How far a player has got; nil while the output has no time to tell, and asking it closes the app.
    static func position(of player: AVAudioPlayerNode, at time: AVAudioTime?) -> AVAudioFramePosition? {
        guard let time, time.isSampleTimeValid || time.isHostTimeValid else { return nil }
        return player.playerTime(forNodeTime: time)?.sampleTime
    }

    private func hear(_ id: String?) {
        guard heardId != id else { return }
        heardId = id
        onSpeaking(id)
    }
}
#endif
