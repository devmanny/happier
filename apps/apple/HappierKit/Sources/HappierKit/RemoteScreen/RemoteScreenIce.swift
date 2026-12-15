import CryptoKit
import Foundation

/// A STUN or TURN server for the direct link, as WebRTC takes it (plan Phase 3).
public struct RemoteScreenIceServer: Codable, Equatable, Sendable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    /// A TURN relay (the rest are STUN, which only tells a device its public address).
    public var isRelay: Bool { urls.contains { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") } }
}

/// The relay's STUN and TURN service, for devices that aren't on one network or on Tailscale. The
/// Mac's helper reads it from the CLI's folder (`~/.happier/servers/<id>/screen-ice.json`); a Mac
/// without the file works as before, on one network or Tailscale.
///
/// The TURN secret stays on the Mac. The helper signs a username that expires (coturn's
/// `use-auth-secret`, the "TURN REST API" scheme) for itself and for the viewer, which gets it
/// inside the encrypted `status` answer.
public struct RemoteScreenIceConfig: Codable, Equatable, Sendable {
    public struct Turn: Codable, Equatable, Sendable {
        public var urls: [String]
        public var secret: String

        public init(urls: [String], secret: String) {
            self.urls = urls
            self.secret = secret
        }
    }

    public var stun: [String]
    public var turn: Turn?

    public init(stun: [String] = [], turn: Turn? = nil) {
        self.stun = stun
        self.turn = turn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stun = try c.decodeIfPresent([String].self, forKey: .stun) ?? []
        turn = try c.decodeIfPresent(Turn.self, forKey: .turn)
    }

    public static let fileName = "screen-ice.json"
    /// How long a signed username works. coturn checks it again each time the relayed address is
    /// refreshed (every few minutes), so it has to outlast the session; a day covers the longest.
    public static let credentialLifetime: TimeInterval = 24 * 60 * 60

    /// Next to the server's `access.key`.
    public static func path(home: URL, serverId: String) -> URL {
        RemoteScreenHostCredentials.accessKeyPath(home: home, serverId: serverId).deletingLastPathComponent().appending(path: fileName)
    }

    /// The servers to give WebRTC now. `label` names who the TURN username is for in coturn's log.
    public func servers(label: String, now: Date = .now) -> [RemoteScreenIceServer] {
        var servers: [RemoteScreenIceServer] = []
        if !stun.isEmpty { servers.append(RemoteScreenIceServer(urls: stun)) }
        if let turn, !turn.urls.isEmpty {
            let expires = Int(now.addingTimeInterval(Self.credentialLifetime).timeIntervalSince1970)
            let username = "\(expires):\(label)"
            let signature = HMAC<Insecure.SHA1>.authenticationCode(for: Data(username.utf8), using: SymmetricKey(data: Data(turn.secret.utf8)))
            servers.append(RemoteScreenIceServer(urls: turn.urls, username: username, credential: Data(signature).base64EncodedString()))
        }
        return servers
    }
}
