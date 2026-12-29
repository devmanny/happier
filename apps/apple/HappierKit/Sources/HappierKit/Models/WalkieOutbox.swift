#if canImport(AVFoundation)
import AVFoundation
import Foundation
import os

/// What was said with the walkie-talkie, kept on the watch until its message is in the conversation:
/// not when the iPhone takes it, nor when the computer does. Whoever talked for ten minutes doesn't
/// have to say it again because something on the way failed.
///
/// Each recording is a file named after itself (`WalkieRecording.fileName`). While it's being said, the
/// same audio also goes, uncompressed, to a file beside it: an AAC file can't be read until it's closed,
/// so if the app is closed first the recording is rebuilt from that one, and waits to be sent by hand.
///
/// Not thread-safe: for the main actor, except `rebuild`.
public final class WalkieOutbox {
    public struct Item: Identifiable, Equatable, Sendable {
        public let recording: WalkieRecording
        /// When the iPhone took it.
        public let handedOverAt: Date?
        /// Cut short by the app closing: it goes only if asked to.
        public let isHeld: Bool
        public var id: String { recording.id }
    }

    private struct State: Codable {
        var handedOverAt: Date?
        var held = false
        var times: Int?
    }

    /// Taken by the iPhone but not in the conversation after this: worth saying so…
    static let lateSeconds = 120.0
    /// …and after this, worth sending again (every step ignores one it already has).
    static let againSeconds = 600.0
    /// By itself; after that it's kept, and goes when you ask.
    static let maxTimes = 3
    /// Less than this wasn't talking.
    static let shortestSeconds = 0.4

    private static let log = Logger(subsystem: "dev.happier.watch", category: "walkie")
    public let folder: URL
    private var states: [String: State]
    /// Left half-said by an earlier run, seen before this one starts any.
    public let leftovers: [WalkieRecording]

    public init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        states = (try? JSONDecoder().decode([String: State].self, from: Data(contentsOf: folder.appending(path: "outbox.json")))) ?? [:]
        leftovers = Self.names(in: folder).filter { $0.hasSuffix(".pcm") }.compactMap { WalkieRecording(fileName: $0.dropLast(4) + ".m4a") }
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    public func url(_ recording: WalkieRecording) -> URL { folder.appending(path: recording.fileName) }

    /// Oldest first.
    public var items: [Item] {
        Self.names(in: folder).compactMap { WalkieRecording(fileName: $0) }.map {
            Item(recording: $0, handedOverAt: states[$0.id]?.handedOverAt, isHeld: states[$0.id]?.held ?? false)
        }
    }

    // MARK: While it's said

    public func start(_ recording: WalkieRecording) throws -> WalkieWriter {
        try WalkieWriter(audio: Self.partial(recording, in: folder), backup: Self.backup(recording, in: folder))
    }

    /// Said: from here it's kept until it arrives.
    public func finish(_ recording: WalkieRecording, writer: WalkieWriter) throws {
        writer.close()
        do {
            try FileManager.default.moveItem(at: Self.partial(recording, in: folder), to: url(recording))
        } catch {
            guard Self.rebuild(recording, in: folder) else { throw error }
        }
        try? FileManager.default.removeItem(at: Self.backup(recording, in: folder))
    }

    public func abandon(_ recording: WalkieRecording, writer: WalkieWriter) {
        writer.close()
        try? FileManager.default.removeItem(at: Self.partial(recording, in: folder))
        try? FileManager.default.removeItem(at: Self.backup(recording, in: folder))
    }

    // MARK: On its way

    /// What the iPhone should get now: new, or handed over long ago without its message showing up.
    public func toSend(now: Date = .now) -> [WalkieRecording] {
        items.filter { item in
            guard !item.isHeld, states[item.id]?.times ?? 0 < Self.maxTimes else { return false }
            return item.handedOverAt.map { now.timeIntervalSince($0) >= Self.againSeconds } ?? true
        }.map(\.recording)
    }

    public func handedOver(_ recording: WalkieRecording, at date: Date = .now) {
        var state = states[recording.id] ?? State()
        state.handedOverAt = date
        state.times = (state.times ?? 0) + 1
        states[recording.id] = state
        save()
    }

    public func isLate(_ recording: WalkieRecording, now: Date = .now) -> Bool {
        states[recording.id]?.handedOverAt.map { now.timeIntervalSince($0) >= Self.lateSeconds } ?? false
    }

    public func unconfirmed(in sessionId: String) -> [String] {
        items.filter { $0.recording.sessionId == sessionId && $0.handedOverAt != nil }.map(\.id)
    }

    /// Their messages are in the conversation.
    public func arrived(_ ids: [String]) {
        for item in items where ids.contains(item.id) { discard(item.recording) }
    }

    public func sendAgain(_ recording: WalkieRecording) {
        states[recording.id] = State()
        save()
    }

    public func discard(_ recording: WalkieRecording) {
        try? FileManager.default.removeItem(at: url(recording))
        states[recording.id] = nil
        save()
    }

    // MARK: After the app was closed halfway

    /// Rebuilds `leftovers` and keeps them for whoever said them to decide.
    public func recover() { hold(leftovers.filter { Self.rebuild($0, in: folder) }) }

    public func hold(_ recordings: [WalkieRecording]) {
        for recording in recordings { states[recording.id, default: State()].held = true }
        save()
    }

    /// From the uncompressed copy. False when there's nothing worth keeping. A ten-minute one takes a
    /// moment: not for the main thread.
    public static func rebuild(_ recording: WalkieRecording, in folder: URL) -> Bool {
        let backup = backup(recording, in: folder), partial = partial(recording, in: folder)
        defer {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.removeItem(at: partial)
        }
        let final = folder.appending(path: recording.fileName)
        if FileManager.default.fileExists(atPath: final.path) { return false }
        do {
            let samples = try Data(contentsOf: backup, options: .mappedIfSafe)
            guard Double(samples.count / 2) / Double(Oido.sampleRate) >= shortestSeconds else { return false }
            try? FileManager.default.removeItem(at: partial)
            let writer = try OidoM4AWriter(url: partial)
            var offset = 0
            while offset + 1 < samples.count {
                let end = min(offset + 2 * Oido.sampleRate, samples.count - samples.count % 2)
                try writer.append(samples.subdata(in: offset..<end).withUnsafeBytes { bytes in
                    bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_767 }
                })
                offset = end
            }
            writer.close()
            try FileManager.default.moveItem(at: partial, to: final)
            return true
        } catch {
            log.error("walkie-talkie recording not recovered: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    // `.m4a` so the file is AAC, and not a recording's name until it's closed.
    private static func partial(_ recording: WalkieRecording, in folder: URL) -> URL { folder.appending(path: "\(recording.id).partial.m4a") }
    private static func backup(_ recording: WalkieRecording, in folder: URL) -> URL { folder.appending(path: recording.fileName.dropLast(4) + ".pcm") }

    private func save() {
        do { try JSONEncoder().encode(states).write(to: folder.appending(path: "outbox.json"), options: .atomic) } catch {
            Self.log.error("walkie-talkie outbox not saved: \(String(describing: error), privacy: .public)")
        }
    }
}

/// One recording as it's said: compressed to send, and as it comes in case the app closes first. Fed
/// from a single queue.
public final class WalkieWriter {
    private let audio: OidoM4AWriter
    private let backup: FileHandle
    public private(set) var sampleCount = 0
    public var seconds: Double { Double(sampleCount) / Double(Oido.sampleRate) }

    init(audio: URL, backup: URL) throws {
        self.audio = try OidoM4AWriter(url: audio)
        guard FileManager.default.createFile(atPath: backup.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        self.backup = try FileHandle(forWritingTo: backup)
    }

    public func append(_ samples: [Float]) throws {
        let raw = samples.map { Int16(max(-1, min(1, $0)) * 32_767).littleEndian }
        // Straight to the system: it's there even if the app goes away right after.
        try backup.write(contentsOf: raw.withUnsafeBytes { Data($0) })
        try audio.append(samples)
        sampleCount += samples.count
    }

    func close() {
        audio.close()
        try? backup.close()
    }
}
#endif
