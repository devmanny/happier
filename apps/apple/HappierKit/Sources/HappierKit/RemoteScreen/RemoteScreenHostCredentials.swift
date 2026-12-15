import Foundation

/// The relay credentials of the Mac's CLI, which the screen helper reuses (plan §2–3): it adds no
/// secret of its own. Mirrors the CLI's readers (`apps/cli/src/persistence.ts#readCredentials`,
/// `daemon/resolveMachineIdForServerFromSettings.ts`). Takes the files' bytes; the helper reads
/// them. Neither the token nor the key ever appears in a description or an error.
public struct RemoteScreenHostCredentials: Sendable, CustomStringConvertible {
    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        /// `~/.happier/settings.json` missing or unreadable: the CLI isn't signed in here.
        case settingsUnreadable
        case noServer(String)
        case noMachineId(String)
        /// `access.key` has a shape this helper doesn't know (a newer CLI changed it).
        case accessKeyFormatChanged(String)
        /// Signed in without account encryption keys: machine RPC can't be sealed.
        case noEncryption

        public var description: String {
            switch self {
            case .settingsUnreadable:
                "~/.happier/settings.json is missing or isn't JSON; sign in with `happier auth login`."
            case .noServer(let detail):
                "settings.json names no usable server (\(detail))."
            case .noMachineId(let serverId):
                "settings.json has no machine id for server \(serverId); start the Happier daemon once."
            case .accessKeyFormatChanged(let detail):
                "access.key format changed (\(detail)); this Happier Screen can't use it. Update Happier on this Mac."
            case .noEncryption:
                "access.key has no encryption keys; sign in again with `happier auth login`."
            }
        }
    }

    public let serverId: String
    public let serverURL: URL
    public let machineId: String
    public let token: String
    public let cipher: ContentCipher

    public static let defaultServerURL = URL(string: "https://api.happier.dev")!

    public static func accessKeyPath(home: URL, serverId: String) -> URL {
        home.appending(path: "servers").appending(path: serverId).appending(path: "access.key")
    }

    /// The active server, its URL and this machine's id on it, from `settings.json`.
    public static func activeServer(settings: Data) throws(Failure) -> (serverId: String, serverURL: URL, machineId: String) {
        guard let object = try? JSONValue.parse(settings), object.objectValue != nil else { throw Failure.settingsUnreadable }
        let serverId = object["activeServerId"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "cloud"
        guard !serverId.contains("/"), !serverId.contains("..") else { throw Failure.noServer("unsafe server id") }
        let serverURL: URL
        if let text = object["servers"]?[serverId]?["serverUrl"]?.stringValue {
            guard let url = URL(string: text), url.scheme == "https" || url.scheme == "http", url.host() != nil else {
                throw Failure.noServer("serverUrl of \(serverId) isn't a URL")
            }
            serverURL = url
        } else if serverId == "cloud" {
            serverURL = defaultServerURL
        } else {
            throw Failure.noServer("no profile for \(serverId)")
        }
        // Per account when the CLI keeps that map (schema v6), else per server.
        let machineId: String?
        if let byAccount = object["machineIdByServerIdByAccountId"]?[serverId], byAccount.objectValue != nil {
            let account = object["lastTokenSubByServerId"]?[serverId]?.stringValue?.trimmingCharacters(in: .whitespaces)
            machineId = account.flatMap { byAccount[$0]?.stringValue }
        } else {
            machineId = object["machineIdByServerId"]?[serverId]?.stringValue
        }
        guard let machineId = machineId?.trimmingCharacters(in: .whitespacesAndNewlines), !machineId.isEmpty else {
            throw Failure.noMachineId(serverId)
        }
        return (serverId, serverURL, machineId)
    }

    public init(settings: Data, accessKey: Data) throws(Failure) {
        let active = try Self.activeServer(settings: settings)
        guard let key = try? JSONValue.parse(accessKey), key.objectValue != nil else {
            throw Failure.accessKeyFormatChanged("not a JSON object")
        }
        guard let token = key["token"]?.stringValue, !token.isEmpty else { throw Failure.accessKeyFormatChanged("no token") }
        let cipher: ContentCipher
        if let secret = key["secret"]?.stringValue {
            guard let bytes = Data(base64Encoded: secret), bytes.count == 32 else {
                throw Failure.accessKeyFormatChanged("legacy secret isn't 32 bytes of base64")
            }
            cipher = .secretbox(key: bytes)
        } else if let encryption = key["encryption"], encryption.objectValue != nil {
            guard let text = encryption["machineKey"]?.stringValue else {
                throw Failure.accessKeyFormatChanged("no encryption.machineKey")
            }
            guard let bytes = Data(base64Encoded: text), bytes.count == 32 else {
                throw Failure.accessKeyFormatChanged("encryption.machineKey isn't 32 bytes of base64")
            }
            cipher = .aesGCM(key: bytes)
        } else if key["encryption"]?.isNull == true {
            throw Failure.noEncryption
        } else {
            throw Failure.accessKeyFormatChanged("neither encryption nor secret")
        }
        serverId = active.serverId
        serverURL = active.serverURL
        machineId = active.machineId
        self.token = token
        self.cipher = cipher
    }

    public var description: String {
        let variant = if case .aesGCM = cipher { "dataKey" } else { "legacy" }
        return "server \(serverId) (\(serverURL.host() ?? "?")), machine \(machineId), \(variant) key"
    }
}
