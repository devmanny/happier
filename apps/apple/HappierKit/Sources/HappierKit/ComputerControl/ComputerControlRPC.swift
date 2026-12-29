import Foundation

/// An agent using a Mac: reading a window, clicking, typing. Mirrors
/// `packages/protocol/src/deviceComputer/deviceComputerRpc.ts` (the canonical contract).
///
/// Happier Screen registers `<machineId>:device.computer.v1` on the relay next to its screen methods,
/// sealed with that machine's content key. It always answers: with the switch off
/// (`ComputerControlSwitch`), that agents may not use this Mac.
public enum ComputerControlRPC {
    public static let method = "device.computer.v1"
    /// `DEVICE_COMPUTER_MAX_WAIT_MS`: inside the relay's 300 s forward.
    public static let maxWaitMs = 120_000

    public static func registration(machineId: String) -> String { "\(machineId):\(method)" }

    /// The Mac a registered method belongs to; nil for another method.
    public static func machineId(of registration: String) -> String? {
        guard registration.hasSuffix(":" + method) else { return nil }
        let machineId = String(registration.dropLast(method.count + 1))
        return machineId.isEmpty ? nil : machineId
    }

    public static func failure(_ error: ComputerControlError) -> JSONValue {
        ["ok": false, "errorCode": .string(error.code.rawValue), "error": .string(error.message)]
    }
}

public struct ComputerControlError: Error, Equatable, Sendable {
    public enum Code: String, Sendable {
        case invalidRequest = "invalid_request"
        /// The user hasn't let agents use this Mac, or stopped them.
        case disabled
        case permissionMissing = "permission_missing"
        case appNotFound = "app_not_found"
        case windowNotFound = "window_not_found"
        /// The ref is from an earlier read, or what it named is gone or changed.
        case elementNotFound = "element_not_found"
        /// It would be wrong to do it: something covers the element, it's off, it's a password.
        case refused
        /// It was done and can't be seen to have worked: look before trying again.
        case notVerified = "not_verified"
        case timeout
        case unavailable
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// One request and the session it acts for, which the CLI sets: agents never supply it.
public struct ComputerControlCall: Equatable, Sendable {
    public let sessionId: String
    /// What the menu bar calls it.
    public let sessionTitle: String?
    public let request: ComputerControlRequest

    public init(json: JSONValue) throws(ComputerControlError) {
        guard let sessionId = json["sessionId"]?.stringValue, !sessionId.isEmpty else { throw .init(.invalidRequest, "sessionId is required") }
        self.sessionId = sessionId
        sessionTitle = json["sessionTitle"]?.stringValue
        request = try ComputerControlRequest(json: json)
    }
}

public enum ComputerControlRequest: Equatable, Sendable {
    /// A window by its id, or an app's (by name, bundle id or process id) focused one; with neither, the
    /// one in front.
    public struct Target: Equatable, Sendable {
        public let app: String?
        public let window: String?

        public init(app: String? = nil, window: String? = nil) {
            self.app = app
            self.window = window
        }

        /// Of these apps, the one called `name`, or the only one whose name begins with that word ("Spark" for
        /// "Spark Mail").
        public static func match(_ name: String, among names: [String]) -> String? {
            func same(_ other: String) -> Bool { other.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            if let exact = names.first(where: same) { return exact }
            let begin = names.filter { $0.range(of: name + " ", options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil }
            return begin.count == 1 ? begin[0] : nil
        }
    }

    case apps
    case read(Target, maxChars: Int?, image: Bool)
    /// Nil: the whole main display.
    case screenshot(Target?)
    case click(ref: String, button: RemoteScreenMouseButton, count: Int, toFront: Bool)
    case type(ref: String, text: String, replace: Bool, submit: Bool, toFront: Bool)
    case key(ComputerKey, Target, ref: String?, toFront: Bool)
    /// From the app's menu bar, or from the pop-up menu `ref` opens.
    case menu(Target, ref: String?, path: [String], toFront: Bool)
    case open(app: String?, url: String?, toFront: Bool)
    case wait(Target, text: String, gone: Bool, timeoutMs: Int?)

    init(json: JSONValue) throws(ComputerControlError) {
        func invalid(_ message: String) -> ComputerControlError { .init(.invalidRequest, message) }
        func string(_ key: String) throws(ComputerControlError) -> String? {
            guard let value = json[key], !value.isNull else { return nil }
            guard let text = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw invalid("\(key) must be text") }
            return text
        }
        func required(_ key: String) throws(ComputerControlError) -> String {
            guard let text = try string(key) else { throw invalid("\(key) is required") }
            return text
        }
        func positive(_ key: String, max: Int) throws(ComputerControlError) -> Int? {
            guard let value = json[key], !value.isNull else { return nil }
            guard let number = value.doubleValue, number == number.rounded(), (1...Double(max)).contains(number) else { throw invalid("\(key) must be from 1 to \(max)") }
            return Int(number)
        }
        func flag(_ key: String) -> Bool { json[key]?.boolValue ?? false }

        let target = Target(app: try string("app"), window: try string("window"))
        let toFront = flag("bringToFront")
        switch json["op"]?.stringValue {
        case "apps":
            self = .apps
        case "read":
            self = .read(target, maxChars: try positive("maxChars", max: 200_000), image: flag("image"))
        case "screenshot":
            self = .screenshot(target == Target() ? nil : target)
        case "click":
            let name = try string("button") ?? "left"
            guard let button = RemoteScreenMouseButton(rawValue: name), button != .middle else { throw invalid("button must be left or right") }
            self = .click(ref: try required("ref"), button: button, count: try positive("count", max: 3) ?? 1, toFront: toFront)
        case "type":
            guard let text = json["text"]?.stringValue else { throw invalid("text is required") }
            self = .type(ref: try required("ref"), text: text, replace: flag("replace"), submit: flag("submit"), toFront: toFront)
        case "key":
            let ref = try string("ref")
            guard ref != nil || target != Target() else { throw invalid("Say where the key goes: ref, app or window") }
            self = .key(try ComputerKey(try required("key")), target, ref: ref, toFront: toFront)
        case "menu":
            let path = (json["path"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
            guard !path.isEmpty else { throw invalid("path is required: the menu's items in order") }
            let ref = try string("ref")
            guard ref != nil || target != Target() else { throw invalid("Say whose menu: app, window or ref") }
            self = .menu(target, ref: ref, path: path, toFront: toFront)
        case "open":
            let app = try string("app"), url = try string("url")
            guard app != nil || url != nil else { throw invalid("app or url is required") }
            self = .open(app: app, url: url, toFront: toFront)
        case "wait":
            self = .wait(target, text: try required("text"), gone: flag("gone"), timeoutMs: try positive("timeoutMs", max: ComputerControlRPC.maxWaitMs))
        case let op:
            throw invalid("Unknown operation \(op ?? "")")
        }
    }
}

/// A key with its modifiers, as agents write it: `return`, `cmd+shift+t`. By position on the keyboard, as
/// Mac shortcuts are; punctuation depends on the layout, so it isn't here (a menu item is the way).
public struct ComputerKey: Equatable, Sendable {
    public let code: UInt16
    public let modifiers: RemoteScreenModifiers

    init(code: UInt16, modifiers: RemoteScreenModifiers) {
        self.code = code
        self.modifiers = modifiers
    }

    /// Shortcuts go through the menu bar, which only works for the app in front: one behind lets them pass
    /// without a word. Plain keys do reach it.
    public var needsFront: Bool { modifiers.contains(.command) }

    private static let modifierNames: [String: RemoteScreenModifiers] = [
        "cmd": .command, "command": .command, "⌘": .command, "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option, "ctrl": .control, "control": .control, "⌃": .control,
    ]
    private static let names: [String: UInt16] = {
        typealias Key = RemoteScreenKeymap.Key
        var names: [String: UInt16] = [
            "return": Key.returnKey, "enter": Key.returnKey, "tab": Key.tab, "space": Key.space, "delete": Key.delete, "backspace": Key.delete,
            "escape": Key.escape, "esc": Key.escape, "forwarddelete": Key.forwardDelete, "home": Key.home, "end": Key.end,
            "pageup": Key.pageUp, "pagedown": Key.pageDown, "left": Key.left, "right": Key.right, "up": Key.up, "down": Key.down,
        ]
        for (index, code) in [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F].enumerated() { names["f\(index + 1)"] = UInt16(code) }
        return names
    }()

    public init(_ text: String) throws(ComputerControlError) {
        let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        var modifiers: RemoteScreenModifiers = []
        for part in parts.dropLast() {
            guard let modifier = Self.modifierNames[part] else { throw .init(.invalidRequest, "Unknown modifier \(part) in \(text)") }
            modifiers.formUnion(modifier)
        }
        guard let last = parts.last, let code = Self.names[last] ?? (last.count == 1 ? last.first.flatMap(RemoteScreenKeymap.keyCode(forCharacter:)) : nil) else {
            throw .init(.invalidRequest, "Unknown key \(text): letters, digits, return, tab, space, delete, escape, arrows, home, end, pageup, pagedown and f1 to f12. For other shortcuts choose the menu item, and to write use computer_type.")
        }
        self.init(code: code, modifiers: modifiers)
    }
}

/// Whether agents may use this Mac: the user's switch in the Mac app's settings, which the menu bar's Stop
/// turns off too. A file in the App Group, next to Happier Screen's status; missing or unreadable is off.
public enum ComputerControlSwitch {
    public static let fileName = "computer-control.json"

    private struct Saved: Codable { let allowed: Bool }

    public static func isOn(in folder: URL?) -> Bool {
        guard let folder, let data = try? Data(contentsOf: folder.appending(path: fileName)) else { return false }
        return (try? JSONDecoder().decode(Saved.self, from: data))?.allowed ?? false
    }

    public static func set(_ allowed: Bool, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(Saved(allowed: allowed)).write(to: folder.appending(path: fileName), options: .atomic)
    }
}
