import Foundation

/// One upload: speech spans joined with short silent gaps, and the map back to wall-clock time
/// (`oido/chunker.py` `Chunk`). `speechMap` entries are `[chunkOffset, wallOffset, length]` in
/// seconds, `wallOffset` relative to `startedAt`, so the Mac mini dates every transcribed word.
public struct OidoChunk: Sendable, Equatable {
    public let clientChunkId: String
    public let deviceId: String
    public let source: String
    public let startedAt: Date
    public let samples: [Float]
    public let speechMap: [[Double]]
    public var final: Bool
    /// Cut at pauses for a live conversation (`OidoConversationTiming`), not the all-day chunks.
    public var conversation = false
    /// Seconds at the start that repeat the end of `previousChunkId`: speech that ran on past a
    /// forced cut, so the words there are heard whole.
    public var overlapSeconds: Double = 0
    public var previousChunkId: String?
    /// Who this audio is ("Tú" for the microphone, "Ellos" for a call's other side), when known.
    public var speaker: String?

    public var durationSeconds: Double { Double(samples.count) / Double(Oido.sampleRate) }
    public var speechSeconds: Double { speechMap.reduce(0) { $0 + $1[2] } }
}

/// When a conversation's chunks go, so its transcript shows up while it happens: at a pause of
/// `sendAfterSilenceSeconds`; past `sendAtPauseAfterSeconds` of speech, at the next short pause;
/// at `maximumSeconds` when nobody pauses (the next chunk then repeats the last
/// `overlapSeconds`). An answer shorter than `minimumUtteranceSeconds` waits to join what follows,
/// or goes alone after `holdShortUtteranceSeconds` of quiet (Whisper invents words on a lone "sí").
public struct OidoConversationTiming: Sendable, Equatable, Codable {
    public var sendAfterSilenceSeconds: Double = 2
    public var minimumUtteranceSeconds: Double = 1.5
    public var holdShortUtteranceSeconds: Double = 5
    public var sendAtPauseAfterSeconds: Double = 10
    public var maximumSeconds: Double = 30
    public var overlapSeconds: Double = 5

    public init() {}
}

/// Builds chunks out of speech spans like the Python capture client (`ChunkBuilder`): a chunk
/// closes at `targetSpeechSeconds` of speech, after `flushAfterSilenceSeconds` without speech,
/// or once it spans `maxSpanSeconds` of wall time.
public struct OidoChunkBuilder: Sendable {
    public let deviceId: String
    public let source: String
    public var targetSpeechSeconds: Double
    public var maxSpanSeconds: Double
    public var flushAfterSilenceSeconds: Double
    public var gapSeconds: Double
    /// Conversation chunks instead of the all-day ones (`targetSpeechSeconds`, `flushAfterSilenceSeconds`).
    public var conversation: OidoConversationTiming?
    public var speaker: String?
    private let makeId: @Sendable () -> String

    private var parts: [Float] = []
    private var map: [[Double]] = []
    private var startedAt: Double?
    private var speechSamples = 0
    private var lastEnd: Double?
    /// The chunk whose last seconds open this one, after a forced conversation cut.
    private var overlap: (seconds: Double, chunkId: String)?

    public init(deviceId: String, source: String, targetSpeechSeconds: Double = 180, maxSpanSeconds: Double = 600,
                flushAfterSilenceSeconds: Double = 45, gapSeconds: Double = 0.4,
                conversation: OidoConversationTiming? = nil, speaker: String? = nil,
                makeId: @escaping @Sendable () -> String = { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }) {
        self.deviceId = deviceId
        self.source = source
        self.targetSpeechSeconds = targetSpeechSeconds
        self.maxSpanSeconds = maxSpanSeconds
        self.flushAfterSilenceSeconds = flushAfterSilenceSeconds
        self.gapSeconds = gapSeconds
        self.conversation = conversation
        self.speaker = speaker
        self.makeId = makeId
    }

    public var isEmpty: Bool { startedAt == nil }

    /// `start`: wall-clock time of the span's first sample. `atPause`: the speaker stopped after it
    /// (false while the speech goes on and the gate only split a long stretch).
    public mutating func add(start: Date, samples: [Float], atPause: Bool = true) -> [OidoChunk] {
        var out: [OidoChunk] = []
        guard !samples.isEmpty else { return out }
        let startTs = start.timeIntervalSince1970
        let length = Double(samples.count) / Double(Oido.sampleRate)
        if let startedAt, startTs + length - startedAt > maxSpanSeconds { out.append(emit()) }
        if startedAt == nil { startedAt = startTs }
        let wallOffset = startTs - startedAt!
        if let lastEnd, abs(startTs - lastEnd) < 1e-3, !map.isEmpty {
            map[map.count - 1][2] += length
        } else {
            if lastEnd != nil { parts += [Float](repeating: 0, count: Int(gapSeconds * Double(Oido.sampleRate))) }
            map.append([Double(parts.count) / Double(Oido.sampleRate), wallOffset, length])
        }
        parts += samples
        speechSamples += samples.count
        lastEnd = startTs + length
        let speech = Double(speechSamples) / Double(Oido.sampleRate)
        if let conversation {
            if speech >= conversation.maximumSeconds {
                out.append(atPause ? emit() : emitCarryingOverlap(conversation.overlapSeconds))
            } else if atPause, speech >= conversation.sendAtPauseAfterSeconds {
                out.append(emit())
            }
        } else if speech >= targetSpeechSeconds {
            out.append(emit())
        }
        return out
    }

    /// Flushes after a silence (long for all-day chunks, a pause in a conversation) or once the
    /// chunk spans too much wall time.
    public mutating func tick(now: Date) -> OidoChunk? {
        guard let startedAt, let lastEnd else { return nil }
        let t = now.timeIntervalSince1970
        let quiet = t - lastEnd
        if t - startedAt >= maxSpanSeconds { return emit() }
        if let conversation {
            let speech = Double(speechSamples) / Double(Oido.sampleRate)
            let enough = speech >= conversation.minimumUtteranceSeconds
            guard quiet >= (enough ? conversation.sendAfterSilenceSeconds : conversation.holdShortUtteranceSeconds) else { return nil }
            return emit()
        }
        return quiet >= flushAfterSilenceSeconds ? emit() : nil
    }

    public mutating func flush() -> OidoChunk? {
        startedAt == nil ? nil : emit()
    }

    private mutating func emit() -> OidoChunk {
        let round4 = { (v: Double) in (v * 10_000).rounded() / 10_000 }
        var chunk = OidoChunk(clientChunkId: makeId(), deviceId: deviceId, source: source,
                              startedAt: Date(timeIntervalSince1970: startedAt!), samples: parts,
                              speechMap: map.map { $0.map(round4) }, final: false)
        chunk.conversation = conversation != nil
        chunk.speaker = speaker
        if let overlap {
            chunk.overlapSeconds = round4(overlap.seconds)
            chunk.previousChunkId = overlap.chunkId
        }
        parts = []
        map = []
        startedAt = nil
        speechSamples = 0
        lastEnd = nil
        overlap = nil
        return chunk
    }

    /// Cut while someone is still talking: the next chunk starts with this one's last seconds of
    /// that same stretch of speech, so the words at the cut reach Whisper whole.
    private mutating func emitCarryingOverlap(_ seconds: Double) -> OidoChunk {
        guard let startedAt, let run = map.last else { return emit() }
        let count = min(Int((seconds * Double(Oido.sampleRate)).rounded()), Int((run[2] * Double(Oido.sampleRate)).rounded()), parts.count)
        let tail = Array(parts.suffix(count))
        let length = Double(count) / Double(Oido.sampleRate)
        let tailStart = startedAt + run[1] + run[2] - length
        let chunk = emit()
        guard count > 0 else { return chunk }
        parts = tail
        map = [[0, 0, length]]
        self.startedAt = tailStart
        speechSamples = count
        lastEnd = tailStart + length
        overlap = (length, chunk.clientChunkId)
        return chunk
    }
}
