import AVFoundation
import Foundation
import os
import Testing
@testable import HappierKit

struct SpeechStreamTests {
    @Test func aLongMessageIsReadAFewSentencesAtATime() {
        let markdown = "**Listo.** Ya cambié el encabezado.\n\n- Quedó el botón\n- Quedó la foto\n\n" + String(repeating: "Esta es otra frase más. ", count: 40)
        let pieces = SpokenText.pieces(markdown: markdown)
        #expect(pieces.first == "Listo.")
        #expect(pieces.count < 8 && pieces.allSatisfy { $0.count <= 300 })
        #expect(pieces.joined(separator: " ").contains("Quedó el botón. Quedó la foto"))
        #expect(SpokenText.pieces(markdown: "```\ncode\n```").isEmpty)
    }

    /// Manny, Dec 2026: long messages came out of the watch in bursts, with silences in between. Needs the
    /// system's voices and an audio output, so not on GitHub; silent.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
    func severalMessagesAreOneStreamWithoutHoles() async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]())
        let stream = SpeechStream(volume: 0) { id in order.withLock { $0.append(id) } }
        // What really comes out of the player, with its silences.
        let loudness = OSAllocatedUnfairLock(initialState: [Bool]())
        stream.player.installTap(onBus: 0, bufferSize: 2_400, format: nil) { @Sendable buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let loud = (0..<Int(buffer.frameLength)).contains { abs(samples[$0]) > 0.002 }
            loudness.withLock { $0.append(loud) }
        }
        try stream.start()
        let voice: (String, [String]) -> SpeechStream.Message = { .init(id: $0, pieces: $1, voiceId: nil, language: "es-MX", rate: 0.6) }
        stream.say(voice("a", ["Uno.", "Esta es la primera frase del mensaje. Y esta es la segunda.", "Aquí termina el primero."]))
        stream.say(voice("b", ["Este es el segundo mensaje, justo después."]))
        for _ in 0..<400 where order.withLock({ $0.last }) != .some(nil) { try await Task.sleep(for: .milliseconds(100)) }
        stream.stop()
        #expect(order.withLock { $0 } == ["a", "b", nil])
        let heard = loudness.withLock { $0 }
        let first = try #require(heard.firstIndex(of: true)), last = try #require(heard.lastIndex(of: true))
        var hole = 0, longest = 0
        for loud in heard[first...last] {
            hole = loud ? 0 : hole + 1
            longest = max(longest, hole)
        }
        // A tenth of a second each: the pauses between sentences, nothing longer.
        #expect(last - first > 40)
        #expect(longest < 12)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
    func stoppingForgetsWhatWasWaitingAndItCanTalkAgain() async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]())
        let stream = SpeechStream(volume: 0) { id in order.withLock { $0.append(id) } }
        try stream.start()
        stream.say(.init(id: "a", pieces: [String(repeating: "Un mensaje muy largo que nadie termina. ", count: 20)], voiceId: nil, language: "es-MX", rate: 0.6))
        for _ in 0..<100 where order.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(50)) }
        stream.clear()
        stream.say(.init(id: "b", pieces: ["Otro."], voiceId: nil, language: "es-MX", rate: 0.6))
        for _ in 0..<200 where order.withLock({ $0.last }) != .some(nil) { try await Task.sleep(for: .milliseconds(50)) }
        stream.stop()
        #expect(order.withLock { $0 } == ["a", "b", nil])
    }
}
