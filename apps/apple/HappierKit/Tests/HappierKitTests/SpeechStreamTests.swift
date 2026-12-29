import AVFoundation
import Foundation
import os
import Testing
@testable import HappierKit

@Suite(.serialized) struct SpeechStreamTests {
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

    /// Says each piece with a tone, and ends it as the documentation says: an empty buffer, and only
    /// afterwards the delegate, by when the next piece is already being written.
    private final class DocumentedSynthesizer: AVSpeechSynthesizer, @unchecked Sendable {
        static let written = OSAllocatedUnfairLock(initialState: [String]())
        /// This one never says anything.
        nonisolated(unsafe) static var mute: String?
        override func write(_ utterance: AVSpeechUtterance, toBufferCallback bufferCallback: @escaping AVSpeechSynthesizer.BufferCallback) {
            nonisolated(unsafe) let utterance = utterance, callback = bufferCallback
            Self.written.withLock { $0.append(utterance.speechString) }
            if utterance.speechString == Self.mute { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
                let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
                let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 6_615)!
                tone.frameLength = 6_615
                for i in 0..<6_615 { tone.floatChannelData![0][i] = 0.3 * sin(Float(i) * 0.1) }
                callback(tone)
                let end = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
                end.frameLength = 0
                callback(end)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { self.delegate?.speechSynthesizer?(self, didFinish: utterance) }
            }
        }
    }

    /// Manny, 27 Dec 2026, on the watch: "it stays on one phrase and says nothing else".
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
    func everyPieceIsHeardWhicheverWayTheSystemSaysItEnded() async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]())
        let stream = SpeechStream(volume: 0, makeSynthesizer: { DocumentedSynthesizer() }) { id in order.withLock { $0.append(id) } }
        let loud = OSAllocatedUnfairLock(initialState: 0)
        stream.player.installTap(onBus: 0, bufferSize: 2_400, format: nil) { @Sendable buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let count = (0..<Int(buffer.frameLength)).count { abs(samples[$0]) > 0.002 }
            loud.withLock { $0 += count }
        }
        try stream.start()
        stream.say(.init(id: "a", pieces: (1...10).map { "Frase \($0)." }, voiceId: nil, language: "es-MX", rate: 0.5))
        for _ in 0..<200 where order.withLock({ $0.last }) != .some(nil) { try await Task.sleep(for: .milliseconds(50)) }
        stream.stop()
        // Ten pieces of three tenths of a second.
        let seconds = Double(loud.withLock { $0 }) / SpeechStream.sampleRate
        #expect(seconds > 2.7, "heard \(seconds) s of 3")
    }

    /// A notification's sound, a call, Siri: it goes on from the phrase it was in. And a phrase the
    /// synthesizer never answers for doesn't take the rest with it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
    func itGoesOnAfterAnInterruptionAndPastAPieceThatNeverComes() async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]()), trace = OSAllocatedUnfairLock(initialState: [String]())
        DocumentedSynthesizer.mute = "Tema 6."
        defer { DocumentedSynthesizer.mute = nil }
        let stream = SpeechStream(volume: 0, patience: 0.5, makeSynthesizer: { DocumentedSynthesizer() }, onTrace: { line in trace.withLock { $0.append(line) } }) { id in
            order.withLock { $0.append(id) }
        }
        try stream.start()
        stream.say(.init(id: "a", pieces: (1...8).map { "Tema \($0)." }, voiceId: nil, language: "es-MX", rate: 0.5))
        try await Task.sleep(for: .milliseconds(800))
        stream.interrupt()
        // Said meanwhile: it waits its turn.
        stream.say(.init(id: "b", pieces: ["Y ya."], voiceId: nil, language: "es-MX", rate: 0.5))
        try await Task.sleep(for: .milliseconds(400))
        #expect(order.withLock { $0 } == ["a"])
        try stream.resume()
        for _ in 0..<300 where order.withLock({ $0.last }) != .some(nil) { try await Task.sleep(for: .milliseconds(50)) }
        stream.stop()
        #expect(order.withLock { $0 } == ["a", "b", nil])
        let written = DocumentedSynthesizer.written.withLock { $0.filter { $0.hasPrefix("Tema") || $0 == "Y ya." } }
        for piece in (1...8).map({ "Tema \($0)." }) + ["Y ya."] { #expect(written.contains(piece)) }
        #expect(written.filter { $0 == "Tema 6." }.count >= 2)
        let lines = trace.withLock { $0 }
        #expect(lines.contains { $0.hasPrefix("interrupted at 0.") } && lines.contains("resumed") && lines.contains { $0.hasPrefix("stuck at 0.5") } && lines.last == "all said", "\(lines)")
    }

    enum Silence: CaseIterable { case player, engine }

    /// Manny, 27 Dec 2026, on the watch: "it reads just a bit and then nothing". The system stops the sound
    /// without telling anyone (the app frozen when the screen dims): it goes on from that phrase.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)), arguments: Silence.allCases)
    func itGoesOnWhenTheSoundStopsByItself(_ silence: Silence) async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]()), trace = OSAllocatedUnfairLock(initialState: [String]())
        let holder = OSAllocatedUnfairLock<SpeechStream?>(initialState: nil)
        let name = "Corte \(silence)"
        let stream = SpeechStream(volume: 0, patience: 0.8, makeSynthesizer: { DocumentedSynthesizer() }, onTrace: { line in trace.withLock { $0.append(line) } },
                                  onSilenced: { DispatchQueue.global().async { try? holder.withLock { $0 }?.resume() } }) { id in
            order.withLock { $0.append(id) }
        }
        holder.withLock { $0 = stream }
        try stream.start()
        stream.say(.init(id: "a", pieces: (1...8).map { "\(name) \($0)." }, voiceId: nil, language: "es-MX", rate: 0.5))
        try await Task.sleep(for: .milliseconds(900))
        switch silence {
        case .player: stream.player.pause()
        case .engine: stream.player.engine?.stop()
        }
        for _ in 0..<120 where order.withLock({ $0.last }) != .some(nil) { try await Task.sleep(for: .milliseconds(50)) }
        stream.stop()
        let lines = trace.withLock { $0 }
        #expect(order.withLock { $0 } == ["a", nil], "\(lines)")
        #expect(lines.contains { $0.hasPrefix("went silent at 0.") } && lines.last == "all said", "\(lines)")
    }

    /// 27 Dec 2026, on the watch: the app closed three seconds into a message, when it first looks whether the
    /// sound goes on. AVFAudio raises an exception for a time that isn't one, which closes the app.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil))
    func anOutputWithoutATimeYetIsNotAsked() throws {
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        engine.mainMixerNode.outputVolume = 0
        try engine.start()
        player.play()
        #expect(SpeechStream.position(of: player, at: AVAudioTime()) == nil)
        #expect(SpeechStream.position(of: player, at: nil) == nil)
        engine.stop()
    }

    /// Nothing can be heard whatever it does: it says so instead of trying for ever.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil), .timeLimit(.minutes(1)))
    func itGivesUpWhenTheSoundNeverComesBack() async throws {
        let order = OSAllocatedUnfairLock(initialState: [String?]()), trace = OSAllocatedUnfairLock(initialState: [String]())
        let holder = OSAllocatedUnfairLock<SpeechStream?>(initialState: nil)
        let stream = SpeechStream(volume: 0, patience: 0.4, makeSynthesizer: { DocumentedSynthesizer() }, onTrace: { line in trace.withLock { $0.append(line) } },
                                  onSilenced: { DispatchQueue.global().async { try? holder.withLock { $0 }?.resume() } }) { id in
            order.withLock { $0.append(id) }
        }
        holder.withLock { $0 = stream }
        try stream.start()
        stream.say(.init(id: "a", pieces: (1...8).map { "Mudo \($0)." }, voiceId: nil, language: "es-MX", rate: 0.5))
        for _ in 0..<600 where order.withLock({ $0.last }) != .some(nil) {
            stream.player.pause()
            try await Task.sleep(for: .milliseconds(5))
        }
        stream.stop()
        #expect(order.withLock { $0 } == ["a", nil])
        #expect(trace.withLock { $0.last } == "gave up")
    }

    @Test func aReadingCutShortIsReportedAndAWholeOneIsNot() {
        var whole = SpeechTrace()
        for event in ["say 3 pieces", "dimmed", "bright", "phase inactive, dimmed", "all said"] { whole.note(event, after: 1) }
        #expect(!whole.isWorthReporting)
        for trouble in ["stopped halfway: touched", "went silent at 0.2", "asleep 41 s", "app gone", "awake ended: 3", "not awake", "interrupted at 0.1 of 1", "gave up"] {
            var cut = whole
            cut.note(trouble, after: 9.25)
            #expect(cut.isWorthReporting, "\(trouble)")
            #expect(cut.events.last?.hasSuffix(trouble) == true)
        }
        for index in 0..<300 { whole.note("dimmed \(index)", after: 1) }
        #expect(whole.events.count == 120 && whole.events.last?.hasSuffix("299") == true)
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
