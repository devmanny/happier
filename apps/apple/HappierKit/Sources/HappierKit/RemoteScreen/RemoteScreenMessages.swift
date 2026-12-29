import CoreGraphics
import Foundation

/// The two WebRTC data channels of a remote-screen session (plan §5). The viewer opens both.
public enum RemoteScreenChannel {
    /// JSON, reliable and ordered: keys, text, buttons, clipboard, settings and the host's notices.
    public static let control = "control"
    /// JSON, unordered and without retransmits (a late move is useless): pointer moves and scrolls.
    public static let pointer = "puntero"
}

public enum RemoteScreenMouseButton: String, Codable, Sendable, CaseIterable {
    case left, right, middle
}

/// Modifier keys held with a key or a click (the Mac's ⌘ ⌥ ⌃ ⇧, caps lock and fn).
public struct RemoteScreenModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = Self(rawValue: 1 << 0)
    public static let option = Self(rawValue: 1 << 1)
    public static let control = Self(rawValue: 1 << 2)
    public static let shift = Self(rawValue: 1 << 3)
    public static let capsLock = Self(rawValue: 1 << 4)
    public static let function = Self(rawValue: 1 << 5)

    static let known: Self = [.command, .option, .control, .shift, .capsLock, .function]
}

/// What the viewer asks of the Mac's resolution (Phase 2; Phase 1 always keeps it).
public enum RemoteScreenResolutionMode: String, Codable, Sendable {
    case keep, match, native
}

/// Messages on the `control` channel. Wire form: a JSON object whose `t` names the message.
public enum RemoteScreenControlMessage: Equatable, Sendable {
    // Viewer → Mac
    case hello(clientName: String, version: Int)
    /// A Mac virtual key code (`kVK_*`) going down or up.
    case key(code: UInt16, down: Bool, modifiers: RemoteScreenModifiers)
    /// Text typed as it is, whatever the Mac's keyboard layout (accents, ñ, emoji).
    case text(String)
    /// `at` from 0 to 1 over the shared display; `clicks` is the click count (2 for a double click).
    case button(RemoteScreenMouseButton, down: Bool, at: CGPoint, clicks: Int, modifiers: RemoteScreenModifiers)
    /// Text for the other side's clipboard (both directions).
    case clipboard(String)
    case resolution(RemoteScreenResolutionMode, viewport: RemoteScreenViewport?)
    case quality(fps: Int, maxKbps: Int)
    case selectDisplay(UInt32)
    /// The sender's clock in milliseconds, echoed back by `pong`.
    case ping(Double)
    // Mac → viewer
    case welcome(display: RemoteScreenDisplay, canControl: Bool, missing: [RemoteScreenPermission])
    case display(RemoteScreenDisplay)
    case pong(Double)
    case notice(code: String, message: String)
    case bye(reason: String)

    /// Characters per `text` message (typing, not pasting: a paste goes through the clipboard).
    public static let maxText = 4_096
    /// UTF-8 bytes of clipboard text: one data channel message holds 256 KiB, and JSON escaping
    /// can double ordinary text.
    public static let maxClipboard = 100_000

    public func encoded() -> Data {
        // Only finite numbers and strings: encoding a JSON tree can't fail.
        (try? json.encoded()) ?? Data("{}".utf8)
    }

    public init(data: Data) throws(RemoteScreenError) {
        let json: JSONValue
        do { json = try JSONValue.parse(data) } catch { throw RemoteScreenError(.invalidRequest, "Not JSON") }
        try self.init(json: json)
    }

    public var json: JSONValue {
        switch self {
        case .hello(let name, let version):
            return ["t": "hello", "clientName": .string(name), "version": .number(Double(version))]
        case .key(let code, let down, let modifiers):
            return ["t": "key", "code": .number(Double(code)), "down": .bool(down), "flags": .number(Double(modifiers.rawValue))]
        case .text(let text):
            return ["t": "text", "s": .string(text)]
        case .button(let button, let down, let point, let clicks, let modifiers):
            return ["t": "button", "b": .string(button.rawValue), "down": .bool(down), "x": .number(Double(point.x)),
                    "y": .number(Double(point.y)), "clicks": .number(Double(clicks)), "flags": .number(Double(modifiers.rawValue))]
        case .clipboard(let text):
            return ["t": "clipboard", "s": .string(text)]
        case .resolution(let mode, let viewport):
            var object: [String: JSONValue] = ["t": "resolution", "mode": .string(mode.rawValue)]
            if let viewport, let encoded = try? JSONValue.from(viewport) { object["viewport"] = encoded }
            return .object(object)
        case .quality(let fps, let maxKbps):
            return ["t": "quality", "fps": .number(Double(fps)), "maxKbps": .number(Double(maxKbps))]
        case .selectDisplay(let id):
            return ["t": "display", "id": .number(Double(id))]
        case .ping(let ts):
            return ["t": "ping", "ts": .number(ts)]
        case .welcome(let display, let canControl, let missing):
            return ["t": "welcome", "display": (try? JSONValue.from(display)) ?? .null, "canControl": .bool(canControl),
                    "missing": .array(missing.map { .string($0.rawValue) })]
        case .display(let display):
            return ["t": "display", "display": (try? JSONValue.from(display)) ?? .null]
        case .pong(let ts):
            return ["t": "pong", "ts": .number(ts)]
        case .notice(let code, let message):
            return ["t": "notice", "code": .string(code), "message": .string(message)]
        case .bye(let reason):
            return ["t": "bye", "reason": .string(reason)]
        }
    }

    public init(json: JSONValue) throws(RemoteScreenError) {
        let fields = RemoteScreenWire(json)
        switch try fields.string("t") {
        case "hello":
            self = .hello(clientName: try fields.string("clientName"), version: try fields.int("version"))
        case "key":
            let code = try fields.int("code")
            guard (0...0xFFFF).contains(code) else { throw RemoteScreenWire.invalid("code") }
            self = .key(code: UInt16(code), down: try fields.bool("down"), modifiers: fields.modifiers())
        case "text":
            let text = try fields.string("s")
            guard text.count <= Self.maxText else { throw RemoteScreenError(.invalidRequest, "Text too long") }
            self = .text(text)
        case "button":
            guard let button = RemoteScreenMouseButton(rawValue: try fields.string("b")) else { throw RemoteScreenWire.invalid("b") }
            self = .button(button, down: try fields.bool("down"), at: try fields.point(), clicks: min(max(try fields.int("clicks"), 1), 3),
                           modifiers: fields.modifiers())
        case "clipboard":
            let text = try fields.string("s")
            guard text.utf8.count <= Self.maxClipboard else { throw RemoteScreenError(.invalidRequest, "Clipboard too big") }
            self = .clipboard(text)
        case "resolution":
            guard let mode = RemoteScreenResolutionMode(rawValue: try fields.string("mode")) else { throw RemoteScreenWire.invalid("mode") }
            self = .resolution(mode, viewport: json["viewport"].flatMap { try? $0.decode(RemoteScreenViewport.self) })
        case "quality":
            self = .quality(fps: try fields.int("fps"), maxKbps: try fields.int("maxKbps"))
        case "display":
            if let display = json["display"], !display.isNull {
                guard let decoded = try? display.decode(RemoteScreenDisplay.self) else { throw RemoteScreenWire.invalid("display") }
                self = .display(decoded)
            } else {
                let id = try fields.int("id")
                guard id >= 0, id <= Int(UInt32.max) else { throw RemoteScreenWire.invalid("id") }
                self = .selectDisplay(UInt32(id))
            }
        case "ping":
            self = .ping(try fields.number("ts"))
        case "welcome":
            guard let display = try? json["display"]?.decode(RemoteScreenDisplay.self) else { throw RemoteScreenWire.invalid("display") }
            let missing = (json["missing"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(RemoteScreenPermission.init(rawValue:)) }
            self = .welcome(display: display, canControl: try fields.bool("canControl"), missing: missing)
        case "pong":
            self = .pong(try fields.number("ts"))
        case "notice":
            self = .notice(code: try fields.string("code"), message: try fields.string("message"))
        case "bye":
            self = .bye(reason: try fields.string("reason"))
        case let other:
            throw RemoteScreenError(.invalidRequest, "Unknown message \(other)")
        }
    }
}

/// Messages on the `puntero` channel; points from 0 to 1 over the shared display.
public enum RemoteScreenPointerMessage: Equatable, Sendable {
    case move(CGPoint)
    /// `dx`, `dy` in points of the Mac's display; positive `dy` scrolls up (content moves down). `inFocus`:
    /// for the window in use even if the point is outside it. An older helper scrolls what's at the point.
    case scroll(dx: Double, dy: Double, at: CGPoint, inFocus: Bool = false)

    static let maxScroll = 10_000.0

    public func encoded() -> Data {
        let json: JSONValue = switch self {
        case .move(let point): ["t": "move", "x": .number(Double(point.x)), "y": .number(Double(point.y))]
        case .scroll(let dx, let dy, let point, let inFocus):
            ["t": "scroll", "dx": .number(dx), "dy": .number(dy), "x": .number(Double(point.x)), "y": .number(Double(point.y)), "focus": .bool(inFocus)]
        }
        return (try? json.encoded()) ?? Data("{}".utf8)
    }

    public init(data: Data) throws(RemoteScreenError) {
        let json: JSONValue
        do { json = try JSONValue.parse(data) } catch { throw RemoteScreenError(.invalidRequest, "Not JSON") }
        let fields = RemoteScreenWire(json)
        switch try fields.string("t") {
        case "move":
            self = .move(try fields.point())
        case "scroll":
            let clamp = { (value: Double) in min(max(value, -Self.maxScroll), Self.maxScroll) }
            self = .scroll(dx: clamp(try fields.number("dx")), dy: clamp(try fields.number("dy")), at: try fields.point(),
                           inFocus: json["focus"]?.boolValue ?? false)
        case let other:
            throw RemoteScreenError(.invalidRequest, "Unknown pointer message \(other)")
        }
    }
}

/// Field readers for the channels' JSON: a missing or mistyped field is an invalid message.
private struct RemoteScreenWire {
    let json: JSONValue
    init(_ json: JSONValue) { self.json = json }

    static func invalid(_ field: String) -> RemoteScreenError { RemoteScreenError(.invalidRequest, "Invalid \(field)") }

    func string(_ key: String) throws(RemoteScreenError) -> String {
        guard let value = json[key]?.stringValue else { throw Self.invalid(key) }
        return value
    }

    func number(_ key: String) throws(RemoteScreenError) -> Double {
        guard let value = json[key]?.doubleValue, value.isFinite else { throw Self.invalid(key) }
        return value
    }

    func int(_ key: String) throws(RemoteScreenError) -> Int {
        let value = try number(key)
        guard value.rounded() == value, abs(value) < 1e9 else { throw Self.invalid(key) }
        return Int(value)
    }

    func bool(_ key: String) throws(RemoteScreenError) -> Bool {
        guard let value = json[key]?.boolValue else { throw Self.invalid(key) }
        return value
    }

    /// `x`, `y` clamped to the display: a point off the screen is read as its edge.
    func point() throws(RemoteScreenError) -> CGPoint {
        CGPoint(x: min(max(try number("x"), 0), 1), y: min(max(try number("y"), 0), 1))
    }

    func modifiers() -> RemoteScreenModifiers {
        RemoteScreenModifiers(rawValue: (json["flags"]?.intValue ?? 0) & RemoteScreenModifiers.known.rawValue)
    }
}
