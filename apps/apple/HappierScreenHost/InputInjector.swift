import AppKit
import CoreGraphics
import Foundation
import HappierKit
import HappierScreenKit

/// The viewer's input as HID-level events: the Mac takes them as if from its own keyboard and
/// mouse (also at the login window's SecurityAgent, Phase 0). Needs Accessibility; without it
/// macOS drops them silently, which is why the host checks before applying any.
final class InputInjector: ScreenInputSink, @unchecked Sendable {
    /// `CGEventKeyboardSetUnicodeString` takes at most 20 UTF-16 units per event.
    static let unicodeChunk = 20

    private let source = CGEventSource(stateID: .hidSystemState)
    private let clipboard: @Sendable (String) -> Void

    init(clipboard: @escaping @Sendable (String) -> Void) {
        self.clipboard = clipboard
    }

    func move(to point: CGPoint, dragging button: RemoteScreenMouseButton?) {
        let type: CGEventType = switch button {
        case nil: .mouseMoved
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle: .otherMouseDragged
        }
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: Self.cgButton(button ?? .left))?
            .post(tap: .cghidEventTap)
    }

    func button(_ button: RemoteScreenMouseButton, down: Bool, at point: CGPoint, clicks: Int, modifiers: RemoteScreenModifiers) {
        let type: CGEventType = switch (button, down) {
        case (.left, true): .leftMouseDown
        case (.left, false): .leftMouseUp
        case (.right, true): .rightMouseDown
        case (.right, false): .rightMouseUp
        case (.middle, true): .otherMouseDown
        case (.middle, false): .otherMouseUp
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: Self.cgButton(button)) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        event.flags = Self.flags(modifiers)
        event.post(tap: .cghidEventTap)
    }

    func scroll(dx: Double, dy: Double, at point: CGPoint) {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
        event.location = point
        event.post(tap: .cghidEventTap)
    }

    func key(_ code: UInt16, down: Bool, modifiers: RemoteScreenModifiers) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        // A modifier key carries its own flag while held; the rest carry the viewer's.
        var flags = Self.flags(modifiers)
        if down, let own = RemoteScreenKeymap.modifier(forKeyCode: code) { flags.formUnion(Self.flags(own)) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    func type(_ text: String) {
        let units = Array(text.utf16)
        var start = 0
        while start < units.count {
            var end = min(start + Self.unicodeChunk, units.count)
            // Never split a surrogate pair.
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            let chunk = Array(units[start..<end])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                event.post(tap: .cghidEventTap)
            }
            start = end
        }
    }

    func setClipboard(_ text: String) {
        clipboard(text)
    }

    private static func cgButton(_ button: RemoteScreenMouseButton) -> CGMouseButton {
        switch button {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }

    static func flags(_ modifiers: RemoteScreenModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }
}
