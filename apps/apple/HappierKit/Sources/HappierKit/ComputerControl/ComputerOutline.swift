import Foundation

/// An element of a window as macOS describes it to assistive apps, read by Happier Screen.
public struct ComputerNode: Equatable, Sendable {
    /// The reader's own number for it.
    public let id: Int
    /// `AXButton`, `AXGroup`…
    public var role: String
    public var subrole: String?
    public var label: String?
    public var value: String?
    public var isEnabled = true
    public var isFocused = false
    public var isSelected = false
    /// A password field: its value is never shown.
    public var isSecure = false
    /// Of a checkbox, a radio button or a switch.
    public var isChecked: Bool?
    public var children: [ComputerNode]

    public init(id: Int, role: String, subrole: String? = nil, label: String? = nil, value: String? = nil, children: [ComputerNode] = []) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.label = label
        self.value = value
        self.children = children
    }
}

/// A window as text for an agent: one line per element that says or does something, nested, each with a
/// ref to act on it. What only lays things out is left out and what it holds takes its place.
///
///     - window "Inbox" [e1]
///       - text field "Search" value="tax" focused [e2]
///       - row "Report.pdf · 2 MB" selected [e3]
public struct ComputerOutline: Equatable, Sendable {
    public private(set) var text = ""
    /// Each ref with its node's id.
    public private(set) var refs: [String: Int] = [:]
    /// There was more than `maxChars`.
    public private(set) var isTruncated = false
    /// The number to go on from in the next outline: refs aren't used twice.
    public private(set) var nextRef: Int

    public static let defaultMaxChars = 20_000
    private static let longestLabel = 400
    private static let longestValue = 2_000

    private let maxChars: Int
    private var length = 0

    public init(_ root: ComputerNode, firstRef: Int = 1, maxChars: Int = Self.defaultMaxChars) {
        nextRef = firstRef
        self.maxChars = maxChars
        var lines: [String] = []
        write(root, depth: 0, under: nil, into: &lines)
        text = lines.joined(separator: "\n")
    }

    /// Only layout: what's inside stands on its own, unless it has a name.
    private static let layout: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXCell", "AXUnknown", "AXSection"]
    /// Nothing in them for an agent.
    private static let ignored: Set<String> = ["AXScrollBar", "AXSplitter", "AXValueIndicator", "AXGrowArea", "AXMatte", "AXRuler", "AXColumn"]
    /// Shown in one line when all they hold is text.
    private static let folding: Set<String> = ["AXRow", "AXLink", "AXButton", "AXMenuItem", "AXRadioButton", "AXCell", "AXHeading"]

    private static let names: [String: String] = [
        "AXStaticText": "text", "AXTextField": "text field", "AXTextArea": "text area", "AXSearchField": "search field", "AXComboBox": "combo box",
        "AXCheckBox": "checkbox", "AXRadioButton": "radio button", "AXPopUpButton": "pop-up button", "AXMenuButton": "menu button",
        "AXWebArea": "web page", "AXTabGroup": "tabs", "AXTabButton": "tab", "AXSwitch": "switch", "AXDisclosureTriangle": "disclosure",
    ]

    private mutating func write(_ node: ComputerNode, depth: Int, under parent: String?, into lines: inout [String]) {
        guard !isTruncated, !Self.ignored.contains(node.role) else { return }
        var label = Self.clean(node.label, longest: Self.longestLabel)
        var value = Self.clean(node.value, longest: Self.longestValue)
        if node.role == "AXStaticText" {
            // What a text says is its value; a name of its own, when it has one, says the same.
            label = value ?? label
            value = nil
            // Its container was already called that.
            guard let text = label, text != parent else { return }
        }
        if Self.layout.contains(node.role), label == nil {
            for child in node.children { write(child, depth: depth, under: parent, into: &lines) }
            return
        }
        var children = node.children
        if label == nil, Self.folding.contains(node.role), let texts = Self.texts(in: children) {
            if !texts.isEmpty { label = Self.clean(texts.joined(separator: " · "), longest: Self.longestLabel) }
            children = []
        }

        var line = String(repeating: "  ", count: depth) + "- " + Self.name(of: node)
        if let label { line += " " + Self.quoted(label) }
        if let isChecked = node.isChecked {
            line += isChecked ? " checked" : " unchecked"
        } else if let value, value != label, !node.isSecure {
            line += " value=" + Self.quoted(value)
        }
        if node.isSelected { line += " selected" }
        if node.isFocused { line += " focused" }
        if !node.isEnabled { line += " disabled" }
        let ref = "e\(nextRef)"
        line += " [\(ref)]"
        guard length + line.count + (lines.isEmpty ? 0 : 1) <= maxChars else {
            isTruncated = true
            return
        }
        length += line.count + (lines.isEmpty ? 0 : 1)
        lines.append(line)
        refs[ref] = node.id
        nextRef += 1
        for child in children { write(child, depth: depth + 1, under: label ?? parent, into: &lines) }
    }

    /// The texts in there, when there's nothing else that says or does something.
    private static func texts(in nodes: [ComputerNode]) -> [String]? {
        var texts: [String] = []
        for node in nodes {
            if ignored.contains(node.role) { continue }
            if node.role == "AXStaticText" {
                if let text = clean(node.value, longest: longestLabel) ?? clean(node.label, longest: longestLabel) { texts.append(text) }
            } else if node.role == "AXImage", node.children.isEmpty {
                if let text = clean(node.label, longest: longestLabel) { texts.append(text) }
            } else if layout.contains(node.role), clean(node.label, longest: longestLabel) == nil {
                guard let inner = self.texts(in: node.children) else { return nil }
                texts += inner
            } else {
                return nil
            }
        }
        return texts
    }

    private static func name(of node: ComputerNode) -> String {
        if node.isSecure { return "password field" }
        if let subrole = node.subrole {
            if let name = names[subrole] { return name }
            // A window's own buttons have no name, but what they are: AXCloseButton → close button
            if node.role == "AXButton", node.label == nil { return words(subrole) }
        }
        return names[node.role] ?? words(node.role)
    }

    /// AXMenuItem → menu item
    private static func words(_ name: String) -> String {
        name.replacing(/^AX/, with: "").replacing(/([a-z])([A-Z])/) { "\($0.output.1) \($0.output.2)" }.lowercased()
    }

    private static func clean(_ text: String?, longest: Int) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.count <= longest ? text : text.prefix(longest) + "…"
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("\n", with: "\\n") + "\""
    }
}

/// Whether what an agent typed is in the field: many editors ignore what they're given without a word.
public enum ComputerTyping {
    public enum Outcome: Equatable, Sendable {
        case landed
        /// The field is as it was: nothing was typed.
        case unchanged
        /// It changed into something else.
        case different
    }

    public static func outcome(before: String, after: String, text: String, replace: Bool) -> Outcome {
        let before = plain(before), after = plain(after), text = plain(text)
        if replace {
            if after == text { return .landed }
            return after == before ? .unchanged : .different
        }
        if after == before { return .unchanged }
        return count(of: text, in: after) > count(of: text, in: before) ? .landed : .different
    }

    /// Editors put their own spaces and line breaks.
    private static func plain(_ text: String) -> String {
        text.replacing("\u{fffc}", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func count(of text: String, in whole: String) -> Int { text.isEmpty ? 0 : whole.ranges(of: text).count }
}
