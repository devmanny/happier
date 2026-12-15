import Foundation

/// What the transcribing Mac heard lately, from every device: the `oido` server rewrites
/// `<data_dir>/live/feed.json` after each chunk (the last 20 minutes), and the app reads it through
/// the daemon's `readFile` RPC. Its `bindings` are the server's: which Happier sessions get what a
/// device hears, and how sending it to them is going.
public struct OidoLiveFeed: Decodable, Sendable, Equatable {
    public struct Source: Decodable, Sendable, Equatable, Identifiable {
        public var deviceId: String
        public var source: String?
        public var mode: String?
        /// When the server received this device's latest chunk.
        public var lastChunkAt: Date?
        public var lastHeardAt: Date?
        public var speakers: [String]

        public var id: String { deviceId }
        public var isConversation: Bool { mode == "conversation" }

        /// A conversation's chunks arrive every few seconds of speech; a minute without one means
        /// it isn't hearing anything now.
        public func isLive(at now: Date) -> Bool {
            guard let lastChunkAt else { return false }
            return now.timeIntervalSince(lastChunkAt) < 60
        }

        enum CodingKeys: String, CodingKey {
            case source, mode, speakers
            case deviceId = "device_id", lastChunkAt = "last_chunk_at", lastHeardAt = "last_heard_at"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceId = try c.decode(String.self, forKey: .deviceId)
            source = try c.decodeIfPresent(String.self, forKey: .source)
            mode = try c.decodeIfPresent(String.self, forKey: .mode)
            lastChunkAt = try c.decodeIfPresent(Double.self, forKey: .lastChunkAt).map(Date.init(timeIntervalSince1970:))
            lastHeardAt = try c.decodeIfPresent(Double.self, forKey: .lastHeardAt).map(Date.init(timeIntervalSince1970:))
            speakers = try c.decodeIfPresent([String].self, forKey: .speakers) ?? []
        }
    }

    public struct Segment: Decodable, Sendable, Equatable, Identifiable {
        public var id: Int
        public var deviceId: String
        public var speaker: String?
        public var startTs: Double
        public var endTs: Double
        public var text: String

        enum CodingKeys: String, CodingKey {
            case id, speaker, text
            case deviceId = "device_id", startTs = "start_ts", endTs = "end_ts"
        }
    }

    public struct Binding: Decodable, Sendable, Equatable {
        public var sessionId: String
        public var deviceId: String
        public var active: Bool
        public var since: Double?
        public var title: String?
        public var lastDeliveryAt: Double?
        public var lastError: String?

        enum CodingKeys: String, CodingKey {
            case active, since, title
            case sessionId = "session_id", deviceId = "device_id", lastDeliveryAt = "last_delivery_at", lastError = "last_error"
        }
    }

    /// One speaker's consecutive phrases, read as one line.
    public struct Line: Sendable, Equatable, Identifiable {
        public var id: Int
        public var speaker: String?
        public var start: Date
        public var text: String
    }

    /// The file isn't there (no server yet, or one without the live feed) or couldn't be read.
    public struct Unavailable: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
        public init(message: String) { self.message = message }
    }

    public var generatedAt: Date
    public var sources: [Source]
    public var segments: [Segment]
    public var bindings: [Binding]

    enum CodingKeys: String, CodingKey {
        case sources, segments, bindings
        case generatedAt = "generated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .generatedAt))
        sources = try c.decodeIfPresent([Source].self, forKey: .sources) ?? []
        segments = try c.decodeIfPresent([Segment].self, forKey: .segments) ?? []
        bindings = try c.decodeIfPresent([Binding].self, forKey: .bindings) ?? []
    }

    public init(json: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: json)
    }

    /// The daemon's `readFile` answer: `{success, content (base64)}` or `{success: false, error}`.
    public init(readFileAnswer answer: JSONValue) throws {
        guard answer["success"]?.boolValue == true, let content = answer["content"]?.stringValue,
              let data = Data(base64Encoded: content)
        else { throw Unavailable(message: answer["error"]?.stringValue ?? "The live transcript couldn't be read.") }
        try self.init(json: data)
    }

    public func binding(for sessionId: String) -> Binding? {
        bindings.first { $0.sessionId == sessionId && $0.active }
    }

    /// A device's transcript, oldest first, one line per stretch of one speaker (phrases at most
    /// `joinWithin` seconds apart).
    public func lines(for deviceId: String, joinWithin: Double = 4) -> [Line] {
        var lines: [Line] = []
        var lastEnd = -Double.infinity
        for segment in segments where segment.deviceId == deviceId {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if var last = lines.last, last.speaker == segment.speaker, segment.startTs - lastEnd <= joinWithin {
                last.text += " " + text
                lines[lines.count - 1] = last
            } else {
                lines.append(Line(id: segment.id, speaker: segment.speaker,
                                  start: Date(timeIntervalSince1970: segment.startTs), text: text))
            }
            lastEnd = segment.endTs
        }
        return lines
    }
}

/// Where the `oido` server keeps its files on the transcribing Mac: beside the inbox the app
/// uploads chunks to (relative to that Mac's home folder, or absolute).
public struct OidoPaths: Sendable, Equatable {
    public let dataDirectory: String

    public init(inbox: String) {
        var parts = inbox.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        while parts.count > 1, parts.last?.isEmpty == true { parts.removeLast() }
        if parts.count > 1 { parts.removeLast() }
        dataDirectory = parts.joined(separator: "/")
    }

    public var feed: String { dataDirectory + "/live/feed.json" }

    public func binding(sessionId: String) -> String { dataDirectory + "/bindings/\(sessionId).json" }
}

/// A Happier session listening to one device: the server sends it what that device hears, every
/// `intervalSeconds`, for its agent to give feedback on. `active: false` stops it.
public struct OidoSessionBinding: Encodable, Sendable, Equatable {
    public var v = 1
    public var sessionId: String
    public var deviceId: String
    public var active: Bool
    public var since: Double
    public var intervalSeconds: Double
    public var title: String?

    public init(sessionId: String, deviceId: String, active: Bool, since: Date, intervalSeconds: Double = 90, title: String? = nil) {
        self.sessionId = sessionId
        self.deviceId = deviceId
        self.active = active
        self.since = since.timeIntervalSince1970.rounded()
        self.intervalSeconds = intervalSeconds
        self.title = title
    }

    enum CodingKeys: String, CodingKey {
        case v, active, since, title
        case sessionId = "session_id", deviceId = "device_id", intervalSeconds = "interval_s"
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
