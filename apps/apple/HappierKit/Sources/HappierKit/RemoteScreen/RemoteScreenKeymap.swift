import CoreGraphics
import Foundation

/// Keys for the Mac: hardware keyboards (iPad) report USB HID usages, the Mac takes virtual key
/// codes (`kVK_*` in Carbon's `Events.h`). Positions, not characters: the Mac's own layout decides
/// what a key types, as with a keyboard plugged into it. Typed text that isn't a key press (the
/// software keyboard, dictation) goes as `text` instead.
public enum RemoteScreenKeymap {
    /// Mac virtual key codes the viewer sends by name.
    public enum Key {
        public static let returnKey: UInt16 = 0x24
        public static let tab: UInt16 = 0x30
        public static let space: UInt16 = 0x31
        public static let delete: UInt16 = 0x33
        public static let escape: UInt16 = 0x35
        public static let forwardDelete: UInt16 = 0x75
        public static let home: UInt16 = 0x73
        public static let end: UInt16 = 0x77
        public static let pageUp: UInt16 = 0x74
        public static let pageDown: UInt16 = 0x79
        public static let left: UInt16 = 0x7B
        public static let right: UInt16 = 0x7C
        public static let down: UInt16 = 0x7D
        public static let up: UInt16 = 0x7E
        public static let q: UInt16 = 0x0C
        public static let c: UInt16 = 0x08
        public static let v: UInt16 = 0x09
    }

    /// The Mac key code at a HID usage (page 7, keyboard), or nil for keys the Mac has no code for.
    public static func macKeyCode(hidUsage: Int) -> UInt16? { hidToMac[hidUsage] }

    /// The key a letter, digit or space is on (US positions), for a character typed on a touch
    /// keyboard while toolbar modifiers are held: ⌘ then "c" is the key, not the text "c".
    public static func keyCode(forCharacter character: Character) -> UInt16? {
        guard let scalar = character.lowercased().unicodeScalars.first, character.unicodeScalars.count == 1, scalar.isASCII else { return nil }
        let value = Int(scalar.value)
        let usage: Int? = switch scalar {
        case "a"..."z": 0x04 + value - Int(UnicodeScalar("a").value)
        case "1"..."9": 0x1E + value - Int(UnicodeScalar("1").value)
        case "0": 0x27
        case " ": 0x2C
        default: nil
        }
        return usage.flatMap(macKeyCode(hidUsage:))
    }

    /// The modifier a key code is (left and right alike), or nil for ordinary keys.
    public static func modifier(forKeyCode code: UInt16) -> RemoteScreenModifiers? { modifierKeys[code] }

    /// Typed text as the Mac should get it: return and tab as key presses (fields and terminals
    /// expect the keys), the rest as text.
    public enum Typed: Equatable, Sendable {
        case text(String)
        case key(UInt16)
    }

    public static func typing(_ text: String) -> [Typed] {
        var pieces: [Typed] = []
        var run = ""
        for character in text {
            let key: UInt16? = switch character {
            case "\n", "\r", "\r\n": Key.returnKey
            case "\t": Key.tab
            default: nil
            }
            if let key {
                if !run.isEmpty { pieces.append(.text(run)); run = "" }
                pieces.append(.key(key))
            } else {
                run.append(character)
            }
        }
        if !run.isEmpty { pieces.append(.text(run)) }
        return pieces
    }

    /// The toolbar's menu: keys a touch keyboard doesn't have, or the system takes before Happier.
    public enum Shortcut: String, CaseIterable, Sendable {
        case appSwitcher, spotlight, missionControl, lockScreen, copy, paste

        public var key: UInt16 {
            switch self {
            case .appSwitcher: Key.tab
            case .spotlight: Key.space
            case .missionControl: Key.up
            case .lockScreen: Key.q
            case .copy: Key.c
            case .paste: Key.v
            }
        }

        public var modifiers: RemoteScreenModifiers {
            switch self {
            case .appSwitcher, .spotlight, .copy, .paste: .command
            case .missionControl: .control
            case .lockScreen: [.control, .command]
            }
        }

        /// The key going down and up with its modifiers.
        public var messages: [RemoteScreenControlMessage] {
            [.key(code: key, down: true, modifiers: modifiers), .key(code: key, down: false, modifiers: modifiers)]
        }
    }

    private static let modifierKeys: [UInt16: RemoteScreenModifiers] = [
        0x37: .command, 0x36: .command, 0x3A: .option, 0x3D: .option, 0x3B: .control, 0x3E: .control,
        0x38: .shift, 0x3C: .shift, 0x39: .capsLock, 0x3F: .function,
    ]

    /// USB HID usage table, keyboard page (0x07) → `kVK_*`.
    private static let hidToMac: [Int: UInt16] = {
        var table: [Int: UInt16] = [:]
        // a…z
        let letters: [UInt16] = [0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
                                 0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06]
        for (offset, code) in letters.enumerated() { table[0x04 + offset] = code }
        // 1…9, 0
        let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D]
        for (offset, code) in digits.enumerated() { table[0x1E + offset] = code }
        let rest: [Int: UInt16] = [
            0x28: 0x24, 0x29: 0x35, 0x2A: 0x33, 0x2B: 0x30, 0x2C: 0x31, 0x2D: 0x1B, 0x2E: 0x18, 0x2F: 0x21,
            0x30: 0x1E, 0x31: 0x2A, 0x32: 0x2A, 0x33: 0x29, 0x34: 0x27, 0x35: 0x32, 0x36: 0x2B, 0x37: 0x2F,
            0x38: 0x2C, 0x39: 0x39,
            // F1…F12
            0x3A: 0x7A, 0x3B: 0x78, 0x3C: 0x63, 0x3D: 0x76, 0x3E: 0x60, 0x3F: 0x61, 0x40: 0x62, 0x41: 0x64,
            0x42: 0x65, 0x43: 0x6D, 0x44: 0x67, 0x45: 0x6F,
            // Print Screen, Scroll Lock, Pause are F13–F15 on a Mac; Insert is Help.
            0x46: 0x69, 0x47: 0x6B, 0x48: 0x71, 0x49: 0x72,
            0x4A: 0x73, 0x4B: 0x74, 0x4C: 0x75, 0x4D: 0x77, 0x4E: 0x79,
            0x4F: 0x7C, 0x50: 0x7B, 0x51: 0x7D, 0x52: 0x7E,
            // Keypad
            0x53: 0x47, 0x54: 0x4B, 0x55: 0x43, 0x56: 0x4E, 0x57: 0x45, 0x58: 0x4C,
            0x59: 0x53, 0x5A: 0x54, 0x5B: 0x55, 0x5C: 0x56, 0x5D: 0x57, 0x5E: 0x58, 0x5F: 0x59, 0x60: 0x5B,
            0x61: 0x5C, 0x62: 0x52, 0x63: 0x41, 0x67: 0x51,
            // ISO section key, context menu
            0x64: 0x0A, 0x65: 0x6E,
            // F13…F20
            0x68: 0x69, 0x69: 0x6B, 0x6A: 0x71, 0x6B: 0x6A, 0x6C: 0x40, 0x6D: 0x4F, 0x6E: 0x50, 0x6F: 0x5A,
            // Mute, volume up, volume down
            0x7F: 0x4A, 0x80: 0x48, 0x81: 0x49,
            // JIS: ro, yen, keypad comma, kana, eisu
            0x87: 0x5E, 0x89: 0x5D, 0x85: 0x5F, 0x90: 0x68, 0x91: 0x66,
            // Left control, shift, option, command; right control, shift, option, command
            0xE0: 0x3B, 0xE1: 0x38, 0xE2: 0x3A, 0xE3: 0x37, 0xE4: 0x3E, 0xE5: 0x3C, 0xE6: 0x3D, 0xE7: 0x36,
        ]
        table.merge(rest) { _, new in new }
        return table
    }()
}

/// The toolbar's ⌘ ⌥ ⌃ ⇧: a tap holds the modifier for the next key or click, a second tap keeps
/// it held until tapped again (like the system's Sticky Keys).
public struct RemoteScreenStickyModifiers: Equatable, Sendable {
    public enum State: Sendable { case off, once, locked }

    private var once: RemoteScreenModifiers = []
    private var locked: RemoteScreenModifiers = []

    public init() {}

    public var active: RemoteScreenModifiers { once.union(locked) }

    public func state(of modifier: RemoteScreenModifiers) -> State {
        if locked.isSuperset(of: modifier) { return .locked }
        return once.isSuperset(of: modifier) ? .once : .off
    }

    public mutating func tap(_ modifier: RemoteScreenModifiers) {
        switch state(of: modifier) {
        case .off: once.formUnion(modifier)
        case .once: once.subtract(modifier); locked.formUnion(modifier)
        case .locked: locked.subtract(modifier)
        }
    }

    /// The modifiers for one key or click; those held only once are let go.
    public mutating func consume() -> RemoteScreenModifiers {
        let current = active
        once = []
        return current
    }
}

/// What the Mac holds down for this viewer, so a session never ends with a stuck key or button
/// (plan §5: on disconnect, always release).
public struct RemoteScreenPressedInputs: Sendable {
    public private(set) var keys: Set<UInt16> = []
    public private(set) var buttons: Set<RemoteScreenMouseButton> = []

    public init() {}

    /// Whether to post the event: a repeated down, or an up for a key not held here, is dropped.
    @discardableResult
    public mutating func key(_ code: UInt16, down: Bool) -> Bool {
        down ? keys.insert(code).inserted : keys.remove(code) != nil
    }

    @discardableResult
    public mutating func button(_ button: RemoteScreenMouseButton, down: Bool) -> Bool {
        down ? buttons.insert(button).inserted : buttons.remove(button) != nil
    }

    /// The button a move drags with (left first).
    public var heldButton: RemoteScreenMouseButton? {
        RemoteScreenMouseButton.allCases.first(where: buttons.contains)
    }

    /// Everything held, to release: ordinary keys, then modifiers (so no shortcut fires on the
    /// way), then buttons. Forgets them.
    public mutating func releaseAll() -> (keys: [UInt16], buttons: [RemoteScreenMouseButton]) {
        let ordinary = keys.filter { RemoteScreenKeymap.modifier(forKeyCode: $0) == nil }.sorted()
        let modifiers = keys.filter { RemoteScreenKeymap.modifier(forKeyCode: $0) != nil }.sorted()
        let held = RemoteScreenMouseButton.allCases.filter(buttons.contains)
        keys = []
        buttons = []
        return (ordinary + modifiers, held)
    }
}

/// Keeps the pointer channel at no more than 120 messages a second (plan §5): moves in between are
/// replaced by the latest, scrolls added up. The caller flushes what's pending when its timer fires.
public struct RemoteScreenPointerThrottle: Sendable {
    public static let interval: TimeInterval = 1.0 / 120

    private var lastSent = -TimeInterval.infinity
    private var move: CGPoint?
    private var scroll: (dx: Double, dy: Double, at: CGPoint, inFocus: Bool)?

    public init() {}

    public var hasPending: Bool { move != nil || scroll != nil }

    /// What to send now (possibly nothing until the next flush).
    public mutating func offer(_ message: RemoteScreenPointerMessage, at time: TimeInterval) -> [RemoteScreenPointerMessage] {
        switch message {
        case .move(let point): move = point
        case .scroll(let dx, let dy, let point, let inFocus):
            scroll = ((scroll?.dx ?? 0) + dx, (scroll?.dy ?? 0) + dy, point, inFocus)
        }
        return flush(at: time)
    }

    public mutating func flush(at time: TimeInterval) -> [RemoteScreenPointerMessage] {
        guard hasPending, time - lastSent >= Self.interval else { return [] }
        lastSent = time
        return drain()
    }

    /// Everything pending, now (before a click, so the pointer is where it lands).
    public mutating func drain() -> [RemoteScreenPointerMessage] {
        var out: [RemoteScreenPointerMessage] = []
        if let move { out.append(.move(move)) }
        if let scroll { out.append(.scroll(dx: scroll.dx, dy: scroll.dy, at: scroll.at, inFocus: scroll.inFocus)) }
        move = nil
        scroll = nil
        return out
    }
}
