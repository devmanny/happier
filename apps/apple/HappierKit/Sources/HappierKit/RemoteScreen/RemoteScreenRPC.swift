import CoreGraphics
import Foundation

/// Seeing and controlling a Mac from another device (plan `planes/pantalla-remota.md` §5).
///
/// The Mac's helper (HappierScreenHost) registers `<machineId>:device.screen.v1.<method>` on the
/// relay with the CLI's own credentials and answers like any machine RPC: params and result are
/// sealed with that machine's content key, so the relay only forwards them. Only the WebRTC offer
/// and answer travel this way, in one round (no trickle ICE); video and input then go directly
/// between the two devices, and the DTLS fingerprints inside the sealed SDPs authenticate that link.
public enum RemoteScreenRPC {
    public enum Method: String, CaseIterable, Sendable {
        case status, connect, disconnect
    }

    public static let prefix = "device.screen.v1."
    /// Both sides report it (`status.protocolVersion`, `hello`); bumped only for a breaking change.
    public static let protocolVersion = 1

    /// What a viewer passes to `machineRPC` (the relay call adds the machine id).
    public static func name(_ method: Method) -> String { prefix + method.rawValue }

    /// What the host registers on the relay.
    public static func registration(machineId: String, _ method: Method) -> String { "\(machineId):\(name(method))" }

    public static func registrations(machineId: String) -> [String] {
        Method.allCases.map { registration(machineId: machineId, $0) }
    }

    public static func parse(method: String) -> (machineId: String, method: Method)? {
        guard let colon = method.firstIndex(of: ":") else { return nil }
        let machineId = String(method[..<colon])
        let suffix = method[method.index(after: colon)...]
        guard !machineId.isEmpty, suffix.hasPrefix(prefix),
              let parsed = Method(rawValue: String(suffix.dropFirst(prefix.count))) else { return nil }
        return (machineId, parsed)
    }

    /// Relay codes meaning nobody serves the method: that Mac doesn't offer its screen (helper off,
    /// not installed, or not running).
    public static let notServedCodes: Set<String> = ["RPC_METHOD_NOT_AVAILABLE", "RPC_METHOD_NOT_FOUND"]

    /// A successful answer: the value's fields plus `ok: true`.
    public static func success<T: Encodable>(_ value: T) throws -> JSONValue {
        guard case .object(var object) = try JSONValue.from(value) else {
            throw RemoteScreenError(.invalidRequest, "A result must be an object")
        }
        object["ok"] = true
        return .object(object)
    }

    /// A refusal, shaped like the other device RPCs (`ok: false`, `errorCode`, `error`).
    public static func failure(_ error: RemoteScreenError) -> JSONValue {
        ["ok": false, "errorCode": .string(error.code.rawValue), "error": .string(error.message)]
    }

    /// Opens an answer: its value, or the host's refusal as a `RemoteScreenError`.
    public static func decodeResult<T: Decodable>(_ type: T.Type, from result: JSONValue) throws(RemoteScreenError) -> T {
        if result["ok"]?.boolValue == false {
            let code = RemoteScreenError.Code(rawValue: result["errorCode"]?.stringValue ?? "") ?? .unavailable
            throw RemoteScreenError(code, result["error"]?.stringValue ?? "The Mac refused the request.")
        }
        do { return try result.decode(T.self) } catch {
            throw RemoteScreenError(.invalidRequest, "The Mac's answer couldn't be read.")
        }
    }

    /// Reads a request's params on the host.
    public static func decodeParams<T: Decodable>(_ type: T.Type, from params: JSONValue) throws(RemoteScreenError) -> T {
        do { return try params.decode(T.self) } catch {
            throw RemoteScreenError(.invalidRequest, "Malformed \(T.self) params")
        }
    }
}

public struct RemoteScreenError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Sendable {
        case invalidRequest = "invalid_request"
        /// `ts` more than a minute away from the Mac's clock.
        case staleRequest = "stale_request"
        /// A nonce already used: the relay (or anyone) replaying a sealed request.
        case replayedRequest = "replayed_request"
        case screenPermissionMissing = "screen_permission_missing"
        case noDisplay = "no_display"
        case negotiationFailed = "negotiation_failed"
        case unknownSession = "unknown_session"
        case unavailable
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

/// A display of the Mac. Sizes are in points (where clicks land); `scale` is pixels per point.
public struct RemoteScreenDisplay: Codable, Equatable, Sendable, Identifiable {
    public let id: UInt32
    public var name: String
    public var width: Double
    public var height: Double
    public var scale: Double
    public var main: Bool
    /// The sizes it can take. Absent from an older Happier Screen, which can't change it.
    public var sizes: [RemoteScreenSize]?
    /// How it was before a viewer changed it; nil while it's as the Mac has it.
    public var original: RemoteScreenSize?

    public init(id: UInt32, name: String, width: Double, height: Double, scale: Double, main: Bool,
                sizes: [RemoteScreenSize]? = nil, original: RemoteScreenSize? = nil) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scale = scale
        self.main = main
        self.sizes = sizes
        self.original = original
    }

    public var size: CGSize { CGSize(width: width, height: height) }
    public var pixelSize: CGSize { CGSize(width: (width * scale).rounded(), height: (height * scale).rounded()) }
}

public enum RemoteScreenPermission: String, Codable, Sendable, CaseIterable {
    /// Screen & System Audio Recording: needed to see the screen at all.
    case screen
    /// Accessibility, called «System & App Protection Override» since macOS 27: needed to control.
    case accessibility
}

public struct RemoteScreenPermissions: Codable, Equatable, Sendable {
    public var screen: Bool
    public var accessibility: Bool

    public init(screen: Bool, accessibility: Bool) {
        self.screen = screen
        self.accessibility = accessibility
    }

    public var missing: [RemoteScreenPermission] {
        RemoteScreenPermission.allCases.filter { !(($0 == .screen) ? screen : accessibility) }
    }
}

/// `device.screen.v1.status`: what the Mac can share and whether someone is already watching.
public struct RemoteScreenStatus: Codable, Equatable, Sendable {
    public struct Busy: Codable, Equatable, Sendable {
        public var clientName: String
        public init(clientName: String) { self.clientName = clientName }
    }

    public var hostVersion: String
    public var protocolVersion: Int
    public var displays: [RemoteScreenDisplay]
    public var permissions: RemoteScreenPermissions
    public var busy: Busy?
    public var features: [String]
    /// The relay's STUN and TURN, for a viewer on another network: it needs them before it makes
    /// its offer. Empty from a Mac with none set up, absent from an older Happier Screen.
    public var iceServers: [RemoteScreenIceServer]

    public init(hostVersion: String, protocolVersion: Int = RemoteScreenRPC.protocolVersion, displays: [RemoteScreenDisplay],
                permissions: RemoteScreenPermissions, busy: Busy? = nil, features: [String] = [], iceServers: [RemoteScreenIceServer] = []) {
        self.hostVersion = hostVersion
        self.protocolVersion = protocolVersion
        self.displays = displays
        self.permissions = permissions
        self.busy = busy
        self.features = features
        self.iceServers = iceServers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostVersion = try c.decode(String.self, forKey: .hostVersion)
        protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? RemoteScreenRPC.protocolVersion
        displays = try c.decode([RemoteScreenDisplay].self, forKey: .displays)
        permissions = try c.decode(RemoteScreenPermissions.self, forKey: .permissions)
        busy = try c.decodeIfPresent(Busy.self, forKey: .busy)
        features = try c.decodeIfPresent([String].self, forKey: .features) ?? []
        iceServers = try c.decodeIfPresent([RemoteScreenIceServer].self, forKey: .iceServers) ?? []
    }

    public var mainDisplay: RemoteScreenDisplay? { displays.first(where: \.main) ?? displays.first }
}

/// The kind of device watching.
public enum RemoteScreenIdiom: String, Codable, Sendable {
    case phone, pad, mac
}

/// The viewer's drawing area in points, and its pixels per point.
public struct RemoteScreenViewport: Codable, Equatable, Sendable {
    public var w: Double
    public var h: Double
    public var scale: Double

    public init(w: Double, h: Double, scale: Double) {
        self.w = w
        self.h = h
        self.scale = scale
    }
}

/// `device.screen.v1.connect`: the viewer's complete offer (all its ICE candidates included).
public struct RemoteScreenConnectRequest: Codable, Equatable, Sendable {
    /// This device, stable across launches: a reconnect from the same device replaces its session.
    public var clientId: String
    public var clientName: String
    public var idiom: RemoteScreenIdiom
    public var viewport: RemoteScreenViewport
    public var offerSdp: String
    /// Milliseconds since 1970 when sealed, and a single-use nonce (`RemoteScreenReplayGuard`).
    public var ts: Double
    public var nonce: String

    public init(clientId: String, clientName: String, idiom: RemoteScreenIdiom, viewport: RemoteScreenViewport, offerSdp: String,
                now: Date = .now, nonce: String = UUID().uuidString) {
        self.clientId = clientId
        self.clientName = clientName
        self.idiom = idiom
        self.viewport = viewport
        self.offerSdp = offerSdp
        ts = (now.timeIntervalSince1970 * 1000).rounded()
        self.nonce = nonce
    }
}

public struct RemoteScreenConnectResponse: Codable, Equatable, Sendable {
    public var sessionId: String
    public var answerSdp: String
    /// The display being shared.
    public var display: RemoteScreenDisplay
    /// False while the helper lacks Accessibility: the viewer watches but can't click or type.
    public var canControl: Bool
    public var missing: [RemoteScreenPermission]

    public init(sessionId: String, answerSdp: String, display: RemoteScreenDisplay, canControl: Bool, missing: [RemoteScreenPermission]) {
        self.sessionId = sessionId
        self.answerSdp = answerSdp
        self.display = display
        self.canControl = canControl
        self.missing = missing
    }
}

/// `device.screen.v1.disconnect`.
public struct RemoteScreenDisconnectRequest: Codable, Equatable, Sendable {
    public var sessionId: String
    public init(sessionId: String) { self.sessionId = sessionId }
}

/// Refuses a `connect` sealed long ago or seen before (§5): a `ts` more than a minute away from the
/// Mac's clock, or a nonce already used in the last five minutes. The seal already keeps out anyone
/// without the machine key; this keeps the relay from replaying a real request later.
public struct RemoteScreenReplayGuard: Sendable {
    public static let maxSkew: TimeInterval = 60
    public static let window: TimeInterval = 300

    private var seen: [String: Date] = [:]

    public init() {}

    public var remembered: Int { seen.count }

    public mutating func admit(nonce: String, ts: Double, now: Date = .now) throws(RemoteScreenError) {
        seen = seen.filter { now.timeIntervalSince($0.value) < Self.window }
        guard !nonce.isEmpty, nonce.count <= 128 else { throw RemoteScreenError(.invalidRequest, "Missing nonce") }
        let sealed = Date(timeIntervalSince1970: ts / 1000)
        guard abs(now.timeIntervalSince(sealed)) <= Self.maxSkew else {
            throw RemoteScreenError(.staleRequest, "The request is more than a minute old, or this device's clock is off.")
        }
        guard seen[nonce] == nil else { throw RemoteScreenError(.replayedRequest, "This request was already used.") }
        seen[nonce] = now
    }
}
