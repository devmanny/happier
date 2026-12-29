import AppKit
import ApplicationServices
import HappierKit

/// An element of an app as the Accessibility API gives it. Only used on `ComputerController`'s queue.
struct AXElement: Equatable, @unchecked Sendable {
    let raw: AXUIElement

    init(_ raw: AXUIElement) { self.raw = raw }
    init(pid: pid_t) { raw = AXUIElementCreateApplication(pid) }

    static func == (a: Self, b: Self) -> Bool { CFEqual(a.raw, b.raw) }

    /// A hung app doesn't hold the agent, nor the ones waiting after it, for longer than this per question.
    static func limitWaits(to seconds: Float) { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds) }

    /// What a click at `point` would land on.
    static func at(_ point: CGPoint) -> AXElement? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found) == .success else { return nil }
        return found.map(AXElement.init)
    }

    subscript(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(raw, name as CFString, &value) == .success ? value : nil
    }

    /// Several attributes in one question; what isn't there is nil.
    func values(_ names: [String]) -> [CFTypeRef?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(raw, names as CFArray, AXCopyMultipleAttributeOptions(), &values) == .success,
              let found = values as? [CFTypeRef], found.count == names.count else { return names.map { _ in nil } }
        return found.map { value in
            // A missing attribute comes back as an error in its place.
            CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == .axError ? nil : value
        }
    }

    func string(_ name: String) -> String? { self[name] as? String }
    func flag(_ name: String) -> Bool? { self[name] as? Bool }

    func element(_ name: String) -> AXElement? { self[name].flatMap(Self.element) }

    static func element(_ value: CFTypeRef) -> AXElement? {
        CFGetTypeID(value) == AXUIElementGetTypeID() ? AXElement(value as! AXUIElement) : nil
    }

    func elements(_ name: String) -> [AXElement] { (self[name] as? [CFTypeRef])?.compactMap(Self.element) ?? [] }

    var role: String { string(kAXRoleAttribute) ?? "" }
    var isSecure: Bool { string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole }
    var parent: AXElement? { element(kAXParentAttribute) }

    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(raw, &pid)
        return pid
    }

    /// On screen, in points from the top left of the main display.
    var frame: CGRect? {
        let found = values([kAXPositionAttribute, kAXSizeAttribute])
        guard let position = found[0], let size = found[1], CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin), AXValueGetValue(size as! AXValue, .cgSize, &frame.size) else { return nil }
        return frame
    }

    var actions: [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(raw, &names) == .success ? names as? [String] ?? [] : []
    }

    func perform(_ action: String) -> AXError { AXUIElementPerformAction(raw, action as CFString) }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> AXError { AXUIElementSetAttributeValue(raw, name as CFString, value) }

    func canSet(_ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(raw, name as CFString, &settable) == .success && settable.boolValue
    }

    /// Itself, then what holds it, up to the app.
    var lineage: some Sequence<AXElement> { sequence(first: self) { $0.parent }.prefix(80) }

    func isInside(_ other: AXElement) -> Bool { lineage.contains(other) }

    /// The text of an element's value.
    var text: String { (self[kAXValueAttribute] as? String) ?? (self[kAXValueAttribute] as? NSAttributedString)?.string ?? "" }
}

/// Reads a window into nodes for `ComputerOutline`, and keeps the element each one stands for.
struct WindowReader {
    /// An endless page isn't walked whole.
    private static let maxElements = 6_000
    private static let maxSeconds = 15.0
    private static let maxDepth = 120
    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXEnabledAttribute,
        kAXFocusedAttribute, kAXSelectedAttribute, kAXPlaceholderValueAttribute, kAXTitleUIElementAttribute, kAXChildrenAttribute,
    ]
    private static let checkable: Set<String> = [kAXCheckBoxRole, kAXRadioButtonRole]

    private(set) var elements: [AXElement] = []
    /// It stopped before reading everything.
    private(set) var isIncomplete = false
    private let deadline = Date.now.addingTimeInterval(maxSeconds)

    mutating func read(_ element: AXElement, depth: Int = 0) -> ComputerNode? {
        guard elements.count < Self.maxElements, depth < Self.maxDepth, Date.now < deadline else {
            isIncomplete = true
            return nil
        }
        let found = element.values(Self.attributes)
        guard let role = found[0] as? String else { return nil }
        let id = elements.count
        elements.append(element)

        func text(_ index: Int) -> String? { (found[index] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var node = ComputerNode(id: id, role: role, subrole: text(1), label: text(2) ?? text(3))
        node.isSecure = node.subrole == kAXSecureTextFieldSubrole
        if Self.checkable.contains(role) {
            node.isChecked = (found[4] as? NSNumber).map { $0.intValue != 0 }
        } else if !node.isSecure {
            node.value = text(4) ?? (found[4] as? NSAttributedString)?.string ?? (found[4] as? NSNumber)?.stringValue
        }
        node.isEnabled = found[5] as? Bool ?? true
        node.isFocused = found[6] as? Bool ?? false
        node.isSelected = found[7] as? Bool ?? false
        if node.label == nil { node.label = found[9].flatMap(AXElement.element)?.text.nonEmpty ?? text(8) }

        // Of a long list, the rows that are there to be seen.
        let children: [AXElement] = switch role {
        case kAXTableRole, kAXOutlineRole: element.elements(kAXVisibleRowsAttribute).nonEmpty ?? Self.children(found[10])
        default: Self.children(found[10])
        }
        node.children = children.compactMap { read($0, depth: depth + 1) }
        return node
    }

    private static func children(_ value: CFTypeRef?) -> [AXElement] { (value as? [CFTypeRef])?.compactMap(AXElement.element) ?? [] }
}

extension Collection {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
