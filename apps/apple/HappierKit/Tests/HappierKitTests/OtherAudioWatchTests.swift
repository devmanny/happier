import Foundation
import Testing
@testable import HappierKit

/// What happened to another app's audio (a video, music) while a message was read: iOS only says
/// whether something else is playing, so it's asked every half second and the moment it stops kept.
@Suite struct OtherAudioWatchTests {
    private func step(_ name: String, _ seconds: Double, category: String = "playback") -> OtherAudioWatch.Step {
        .init(name: name, at: seconds, category: category, options: ["duckOthers"], route: ["Speaker"])
    }

    @Test func aVideoThatStoppedIsReportedWithTheStepBeforeIt() throws {
        var watch = OtherAudioWatch(othersPlaying: true)
        watch.note(step("read", 0))
        watch.sample(othersPlaying: true, at: 0.5)
        watch.sample(othersPlaying: false, at: 1)
        watch.note(step("raise", 6))
        watch.sample(othersPlaying: true, at: 6.5)

        let report = try JSONValue.parse(try #require(watch.report()))
        #expect(report["kind"]?.stringValue == "otherAudioStopped")
        #expect(report["stoppedAfter"]?.stringValue == "read")
        #expect(report["stoppedAt"]?.doubleValue == 1)
        #expect(report["resumedAt"]?.doubleValue == 6.5)
        #expect(report["steps"]?.arrayValue?.count == 2)
        #expect(report["steps"]?.arrayValue?.first?["category"]?.stringValue == "playback")
        #expect(report["steps"]?.arrayValue?.first?["route"]?.arrayValue?.first?.stringValue == "Speaker")
    }

    @Test func nothingIsReportedWhenItWentOnOrNothingWasPlaying() {
        var wentOn = OtherAudioWatch(othersPlaying: true)
        wentOn.note(step("read", 0))
        wentOn.sample(othersPlaying: true, at: 0.5)
        #expect(wentOn.report() == nil)

        var silence = OtherAudioWatch(othersPlaying: false)
        silence.note(step("read", 0))
        silence.sample(othersPlaying: false, at: 0.5)
        // Started by the user while the message was read, then stopped: not ours to explain.
        silence.sample(othersPlaying: true, at: 1)
        silence.sample(othersPlaying: false, at: 2)
        #expect(silence.report() == nil)
    }
}
