import Testing
@testable import HappierKit

/// How loud the voice looks. An iPhone hands over a voice much quieter than an iPad does.
struct VoiceMeterTests {
    /// The heights of 100 ms slices, after a second of the room alone.
    private func heights(room: Float, voice: [Float]) -> (room: [Float], voice: [Float]) {
        var meter = VoiceMeter()
        let quiet = (0..<10).map { _ in meter.height(ofDecibels: room, lasting: 0.1) }
        return (quiet, voice.map { meter.height(ofDecibels: $0, lasting: 0.1) })
    }

    /// Two seconds of words: syllables around `loudness`, with the dips between them.
    private func words(_ loudness: Float) -> [Float] {
        (0..<20).map { loudness + [0, -4, 2, -14][$0 % 4] }
    }

    @Test(arguments: [(-62, -41), (-48, -20)] as [(Float, Float)])
    func aVoiceShowsHoweverQuietTheMicrophone(room: Float, loudness: Float) throws {
        let (quiet, voice) = heights(room: room, voice: words(loudness))
        #expect(try #require(quiet.max()) < 0.1)
        #expect(try #require(voice.max()) > 0.7)
        // The dips between syllables are what makes it move.
        #expect(try #require(voice.max()) - #require(voice.min()) > 0.4)
    }

    @Test func wordsFromTheFirstInstantShow() throws {
        // No quiet before them to measure the room by.
        var meter = VoiceMeter()
        let voice = words(-41).map { meter.height(ofDecibels: $0, lasting: 0.1) }
        #expect(try #require(voice.prefix(3).max()) > 0.4)
    }

    @Test func aSteadyNoiseSettlesDown() throws {
        // A fan that starts mid-take is the room, not a voice.
        var meter = VoiceMeter()
        let fan = (0..<150).map { _ in meter.height(ofDecibels: -45, lasting: 0.1) }
        #expect(try #require(fan.last) < 0.1)
    }

    @Test func aQuietVoiceAfterAShoutShowsAgain() throws {
        var meter = VoiceMeter()
        _ = (words(-12) + words(-40) + words(-40)).map { meter.height(ofDecibels: $0, lasting: 0.1) }
        let after = words(-40).map { meter.height(ofDecibels: $0, lasting: 0.1) }
        #expect(try #require(after.max()) > 0.4)
    }

    @Test func silenceIsNothing() {
        var meter = VoiceMeter()
        #expect(meter.height(ofDecibels: -120, lasting: 0.1) == 0)
        #expect(meter.height(ofDecibels: -.infinity, lasting: 0.1) == 0)
    }
}
