import Foundation

/// A piece of what the Apple Watch heard. The watch has no relay and no speech classifier: it
/// records in pieces of a few minutes and hands each finished one to the iPhone
/// (`WCSession.transferFile`), which chunks it like its own microphone (`OidoPipeline.ingest`) under
/// the watch's `device_id`. The file name carries everything about a piece (its start, and whether it
/// ends the recording), so the folders on both sides need nothing beside the audio.
public struct OidoWatchRecording: Equatable, Sendable {
    /// What the transcripts call the watch (`Oído · reloj · 10:31–10:33`).
    public static let deviceId = "reloj"
    public static let source = "happier-watchos"
    private static let metadataKey = "oidoRecording"

    public let id: String
    /// To the millisecond, as the name keeps it.
    public let startedAt: Date
    /// The last piece of a recording: the server extracts its pending items right away.
    public let final: Bool

    public init(startedAt: Date, final: Bool, id: String = UUID().uuidString.lowercased()) {
        self.id = id
        self.startedAt = Date(timeIntervalSince1970: (startedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        self.final = final
    }

    /// `<startMs>_<id>.m4a`, or `<startMs>_<id>_final.m4a` for the last piece.
    public var fileName: String {
        "\(Int64((startedAt.timeIntervalSince1970 * 1000).rounded()))_\(id)\(final ? "_final" : "").m4a"
    }

    /// Only a name this type writes: the iPhone saves the file under it, so nothing that could leave
    /// its folder.
    public init?(fileName: String) {
        guard fileName.hasSuffix(".m4a") else { return nil }
        var parts = fileName.dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
        let final = parts.count == 3 && parts[2] == "final"
        if final { parts.removeLast() }
        guard parts.count == 2, let ms = Int64(parts[0]), ms >= 0,
              UUID(uuidString: String(parts[1])) != nil, parts[1] == parts[1].lowercased() else { return nil }
        self.init(startedAt: Date(timeIntervalSince1970: Double(ms) / 1000), final: final, id: String(parts[1]))
    }

    /// What travels with the file (`WCSessionFile.metadata`): the receiving side may rename it.
    public var metadata: [String: Any] { [Self.metadataKey: fileName] }

    public init?(metadata: [String: Any]?) {
        guard let name = metadata?[Self.metadataKey] as? String else { return nil }
        self.init(fileName: name)
    }
}
