import Foundation

/// How loud a voice is for the eye (the keyboard's dots, push to talk's bars), 0…1. Against the take's
/// own room and its loudest lately, not a fixed scale: an iPhone hands over a voice so much quieter than
/// an iPad that on one scale for both its dots barely moved.
public struct VoiceMeter: Equatable, Sendable {
    /// The room without the voice (dBFS): falls at once, and rises slowly, so a pause between words
    /// finds it and a fan that starts mid-take becomes part of it.
    private var room: Float?
    /// The loudest lately (dBFS): rises at once, and comes back down after a shout.
    private var loudest: Float = -120

    /// Until a pause tells, a room no louder than this: words from the first instant show.
    private static let assumedRoom: Float = -55
    /// The microphone's first slices can be digital silence, which is no room.
    private static let quietestRoom: Float = -65
    /// The room's own ups and downs aren't a voice.
    private static let margin: Float = 6
    /// The least a voice stands above the room, so a quiet room's noises don't fill the scale.
    private static let leastRange: Float = 22
    private static let roomRisesPerSecond: Float = 1
    private static let loudestFallsPerSecond: Float = 6

    public init() {}

    /// The height for a slice of audio `seconds` long, `decibels` loud (dBFS).
    public mutating func height(ofDecibels decibels: Float, lasting seconds: Float) -> Float {
        let room = max(min(decibels, self.room.map { $0 + Self.roomRisesPerSecond * seconds } ?? Self.assumedRoom), Self.quietestRoom)
        let loudest = max(decibels, self.loudest - Self.loudestFallsPerSecond * seconds, room + Self.leastRange)
        self.room = room
        self.loudest = loudest
        return min(max((decibels - room - Self.margin) / (loudest - room - Self.margin), 0), 1)
    }
}
