import Foundation
import Testing
@testable import HappierKit

/// What happened to another app's audio (a video, music) while a message was read: iOS only says
/// whether something else is playing, so it's asked every half second and the moment it stops kept.
@MainActor @Suite struct OtherAudioWatchTests {
    private func step(_ name: String, _ seconds: Double, category: String = "playback") -> OtherAudioWatch.Step {
        .init(name: name, at: seconds, category: category, options: ["duckOthers"], route: ["Speaker"])
    }

    @Test func aVideoThatStoppedIsReportedWithTheStepBeforeIt() throws {
        let watch = OtherAudioWatch(othersPlaying: true)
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
        let wentOn = OtherAudioWatch(othersPlaying: true)
        wentOn.note(step("read", 0))
        wentOn.sample(othersPlaying: true, at: 0.5)
        #expect(wentOn.report() == nil)

        let silence = OtherAudioWatch(othersPlaying: false)
        silence.note(step("read", 0))
        silence.sample(othersPlaying: false, at: 0.5)
        // Started by the user while the message was read, then stopped: not ours to explain.
        silence.sample(othersPlaying: true, at: 1)
        silence.sample(othersPlaying: false, at: 2)
        #expect(silence.report() == nil)
    }

    /// Build 202612260943 closed on every message auto read spoke: the time of the step was read from
    /// the watch while the step was being added to it, which Swift stops the app for.
    @Test func aStepsTimeIsAskedOfTheWatchWhileItIsAdded() throws {
        final class Speaker { var watch: OtherAudioWatch? }
        let speaker = Speaker()
        var seconds = 0.0
        speaker.watch = OtherAudioWatch(othersPlaying: true, seconds: { seconds })
        speaker.watch?.note(step("read", speaker.watch?.seconds ?? -1))
        seconds = 2
        speaker.watch?.sample(othersPlaying: false, at: speaker.watch?.seconds ?? -1)
        let report = try JSONValue.parse(try #require(speaker.watch?.report()))
        #expect(report["steps"]?.arrayValue?.first?["at"]?.doubleValue == 0)
        #expect(report["stoppedAt"]?.doubleValue == 2)
    }

    @Test func theClockStartsWithTheWatch() {
        let watch = OtherAudioWatch(othersPlaying: true)
        #expect(watch.seconds >= 0 && watch.seconds < 5)
    }
}
