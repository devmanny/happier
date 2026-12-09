import Foundation
import os

/// Audio in (16 kHz mono, any slice size), queued chunks out: classifier → frame scorer → speech
/// gate → chunk builder → spool. One stream runs from `begin` to `end` (a microphone session, or
/// one file); its clock is the sample count, so chunk times don't drift with a busy thread.
/// Not thread-safe: feed it from one queue.
public final class OidoPipeline {
    public struct Settings: Sendable, Equatable {
        public var deviceId: String
        public var source: String
        public var vad = OidoVADParameters()
        public var targetSpeechSeconds: Double = 180
        public var maxSpanSeconds: Double = 600
        public var flushAfterSilenceSeconds: Double = 45
        public var silenceFloorDBFS: Float = -60
        /// Short chunks cut at pauses, for a live transcript (nil: the all-day chunks above).
        public var conversation: OidoConversationTiming?
        public var speaker: String?

        public init(deviceId: String, source: String) {
            self.deviceId = deviceId
            self.source = source
        }

        /// The gate a conversation needs: a short pause (0.5 s) ends a span, and long speech
        /// reaches the chunk builder every second, so a chunk can be cut on time while it goes on.
        var gate: OidoVADParameters {
            guard conversation != nil else { return vad }
            var gate = vad
            gate.minSilenceSeconds = min(vad.minSilenceSeconds, 0.5)
            gate.maxSpanSeconds = 1
            return gate
        }
    }

    public let settings: Settings
    private let spool: OidoSpool
    private let makeClassifier: () -> any OidoSpeechClassifier
    private let encode: ([Float], URL) throws -> Void

    private static let log = Logger(subsystem: "dev.happier.apple", category: "oido")
    /// Apple's classifier answers a 3 s window every 1.5 s; this much audio past its last answer
    /// means it stopped (it can stop without reporting a failure).
    static let classifierSilenceLimitSeconds = 10.0

    private var classifier: (any OidoSpeechClassifier)?
    /// Where the classifier's latest answer ends, and the audio since then (for the loudness
    /// fallback to answer if it stops); nothing kept once the fallback is the classifier.
    private var answeredUpTo = 0
    private var unanswered: [Float] = []
    private var fellBack = false
    private var scorer: OidoFrameScorer
    private var segmenter: OidoSegmenter
    private var builder: OidoChunkBuilder
    private var streamStart: Date?
    private var position = 0
    private var frameBuffer: [Float] = []
    private var scoredFrames = 0

    /// For the UI: the latest frame's level and whether speech is being kept right now.
    public private(set) var levelDBFS: Float = -120
    public var hearingSpeech: Bool { segmenter.inSpeech }

    public init(settings: Settings, spool: OidoSpool, makeClassifier: @escaping () -> any OidoSpeechClassifier,
                encode: @escaping ([Float], URL) throws -> Void = OidoAudioEncoder.writeM4A) {
        self.settings = settings
        self.spool = spool
        self.makeClassifier = makeClassifier
        self.encode = encode
        scorer = OidoFrameScorer(silenceFloorDBFS: settings.silenceFloorDBFS)
        segmenter = OidoSegmenter(settings.gate)
        builder = Self.makeBuilder(settings)
    }

    private static func makeBuilder(_ s: Settings) -> OidoChunkBuilder {
        OidoChunkBuilder(deviceId: s.deviceId, source: s.source, targetSpeechSeconds: s.targetSpeechSeconds,
                         maxSpanSeconds: s.maxSpanSeconds, flushAfterSilenceSeconds: s.flushAfterSilenceSeconds,
                         conversation: s.conversation, speaker: s.speaker)
    }

    public var isRunning: Bool { streamStart != nil }

    /// Starts a stream whose first sample was heard at `date`.
    public func begin(at date: Date) {
        streamStart = date
        position = 0
        frameBuffer = []
        scoredFrames = 0
        answeredUpTo = 0
        unanswered = []
        fellBack = false
        classifier = makeClassifier()
        scorer = OidoFrameScorer(silenceFloorDBFS: settings.silenceFloorDBFS)
        segmenter = OidoSegmenter(settings.gate)
    }

    /// Returns the manifests of the chunks this audio completed.
    @discardableResult
    public func append(_ samples: [Float]) throws -> [URL] {
        guard let classifier, !samples.isEmpty else { return [] }
        var windows = classifier.analyze(samples, at: position)
        position += samples.count
        if !fellBack { windows += keepUnanswered(samples, answered: windows, by: classifier) }
        frameBuffer += samples
        while frameBuffer.count >= Oido.frameSamples {
            let frame = Array(frameBuffer.prefix(Oido.frameSamples))
            frameBuffer.removeFirst(Oido.frameSamples)
            levelDBFS = OidoLevel.dbfs(frame)
            scorer.append(frame: frame)
        }
        return try consume(scorer.add(windows))
    }

    /// Ends the stream: everything heard is chunked and queued. `final` marks the last chunk as the
    /// end of a recording (a file), as the Python client does.
    @discardableResult
    public func end(final: Bool = false) throws -> [URL] {
        guard let classifier else { return [] }
        var urls = try consume(scorer.add(classifier.finish()))
        urls += try consume(scorer.flush())
        var chunks: [OidoChunk] = []
        for span in segmenter.finish() { chunks += builder.add(start: date(ofFrame: span.startFrame), samples: span.samples) }
        if var last = builder.flush() {
            last.final = final
            chunks.append(last)
        } else if final, var last = chunks.popLast() {
            last.final = true
            chunks.append(last)
        }
        urls += try chunks.map { try spool.put($0, encode: encode) }
        self.classifier = nil
        streamStart = nil
        return urls
    }

    /// Keeps the audio the classifier hasn't answered for yet. If it stopped answering (Apple's
    /// fails once the iPhone locks, and the microphone goes on), loudness decides from where its
    /// last answer ended for the rest of the stream, so nothing said is dropped as silence; the
    /// Mac mini re-runs Silero on what's sent. Returns the fallback's windows over that audio.
    private func keepUnanswered(_ samples: [Float], answered: [OidoSpeechWindow],
                                by classifier: any OidoSpeechClassifier) -> [OidoSpeechWindow] {
        unanswered += samples
        answeredUpTo = answered.reduce(answeredUpTo) { max($0, $1.end) }
        let settled = answeredUpTo - (position - unanswered.count)
        if settled > 0 { unanswered.removeFirst(min(settled, unanswered.count)) }
        let silentSeconds = Double(position - answeredUpTo) / Double(Oido.sampleRate)
        let reason = classifier.failure ?? (silentSeconds > Self.classifierSilenceLimitSeconds
            ? "no answer for \(Int(silentSeconds)) s" : nil)
        guard let reason else { return [] }
        Self.log.error("oido speech classifier stopped (\(reason, privacy: .public)); deciding by loudness for the rest of this stream")
        let fallback = OidoLoudnessClassifier()
        self.classifier = fallback
        fellBack = true
        let windows = fallback.analyze(unanswered, at: position - unanswered.count)
        unanswered = []
        return windows
    }

    private func consume(_ scored: [OidoFrameScorer.Scored]) throws -> [URL] {
        var chunks: [OidoChunk] = []
        for frame in scored {
            let spans = segmenter.push(frame.samples, probability: frame.probability)
            // A span the gate closed (not one it split from speech that goes on) ends at a pause.
            let atPause = !segmenter.inSpeech
            for span in spans {
                chunks += builder.add(start: date(ofFrame: span.startFrame), samples: span.samples, atPause: atPause)
            }
            scoredFrames += 1
            // Every 8 frames (≈0.25 s) check for a silence, on the stream's clock: a conversation's
            // 2 s pause shouldn't wait for the next whole second.
            if scoredFrames % 8 == 0, let chunk = builder.tick(now: date(ofFrame: scoredFrames)) { chunks.append(chunk) }
        }
        return try chunks.map { try spool.put($0, encode: encode) }
    }

    private func date(ofFrame frame: Int) -> Date {
        (streamStart ?? Date()).addingTimeInterval(Double(frame) * Oido.frameSeconds)
    }
}
