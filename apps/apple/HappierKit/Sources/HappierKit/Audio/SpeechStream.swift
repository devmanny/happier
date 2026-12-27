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

    /// Everything below is touched only on this queue.
    private let queue = DispatchQueue(label: "dev.happier.speech-stream", qos: .userInitiated)
    private let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private var synthesizer = AVSpeechSynthesizer()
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
    /// Changes when everything is said or forgotten: a buffer from before then doesn't count.
    private var epoch = 0
    private var observer: NSObjectProtocol?

    /// `onSpeaking`: the message heard from now on, nil when all have been said. Called on a queue of its own.
    public init(volume: Float = 1, onSpeaking: @escaping @Sendable (String?) -> Void) {
        self.onSpeaking = onSpeaking
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        // Headphones came or went: the engine stops itself, and what was being said goes on.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, self.running, !self.engine.isRunning else { return }
                do { try self.engine.start() } catch { Self.log.error("speech engine: \(String(describing: error), privacy: .public)") }
                if self.playing { self.player.play() }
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
            if self.synthesizing == nil { self.synthesize(message: self.messages.count - 1, piece: 0) }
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

    private func forget() {
        turn += 1
        epoch += 1
        if synthesizing != nil {
            // Stopped halfway, it cuts the next piece short too: a new one.
            synthesizer.delegate = nil
            synthesizer.stopSpeaking(at: .immediate)
            synthesizer = AVSpeechSynthesizer()
        }
        player.stop()
        messages = []
        synthesizing = nil
        next = nil
        ahead = 0
        playing = false
        ranOut = false
        heardId = nil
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
        ending = Ending(done)
        synthesizer.delegate = ending
        synthesizer.write(utterance) { [weak self] buffer in
            guard let self, let buffer = buffer as? AVAudioPCMBuffer else { return }
            guard buffer.frameLength > 0 else { return done() }
            nonisolated(unsafe) let copy = buffer.copy() as? AVAudioPCMBuffer
            self.queue.async {
                guard turn == self.turn, let copy, let converted = self.convert(copy) else { return }
                self.schedule(converted, of: source.id)
            }
        }
    }

    private final class Ending: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let done: @Sendable () -> Void
        init(_ done: @escaping @Sendable () -> Void) { self.done = done }
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { done() }
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { done() }
    }

    private func pieceDone(_ turn: Int) {
        guard turn == self.turn, let (message, piece) = synthesizing else { return }
        // Said once: a second end for the same piece changes nothing.
        self.turn += 1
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
        play()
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

    private func schedule(_ buffer: AVAudioPCMBuffer, of id: String) {
        guard buffer.frameLength > 0 else { return }
        let frames = AVAudioFramePosition(buffer.frameLength), epoch = epoch
        ahead += frames
        if heardId == nil { hear(id) }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async { self?.played(frames, of: id, epoch: epoch) }
        }
        play()
    }

    private func played(_ frames: AVAudioFramePosition, of id: String, epoch: Int) {
        // From before a stop.
        guard epoch == self.epoch else { return }
        ahead -= frames
        if heardId != id { hear(id) }
        if ahead == 0 {
            if synthesizing == nil, next == nil {
                // All said.
                self.epoch += 1
                player.stop()
                playing = false
                ranOut = false
                messages = []
                hear(nil)
                return
            }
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
        playing = true
        player.play()
    }

    private func hear(_ id: String?) {
        guard heardId != id else { return }
        heardId = id
        onSpeaking(id)
    }
}
#endif
