import Foundation
import Testing
@testable import HappierKit

/// Agents using a Mac through Happier Screen: what they may ask, and how a window reads as text.
struct ComputerControlTests {
    private func call(_ json: JSONValue) throws(ComputerControlError) -> ComputerControlRequest {
        guard case .object(var object) = json else { throw ComputerControlError(.invalidRequest, "") }
        object["sessionId"] = "s1"
        return try ComputerControlCall(json: .object(object)).request
    }

    private func refusal(_ json: JSONValue) -> ComputerControlError.Code? {
        do { _ = try call(json); return nil } catch { return error.code }
    }

    // MARK: Requests

    @Test func readsEachOperation() throws {
        #expect(try call(["op": "apps"]) == .apps)
        #expect(try call(["op": "read", "app": "Spark", "maxChars": 500, "image": true]) == .read(.init(app: "Spark"), maxChars: 500, image: true))
        #expect(try call(["op": "screenshot"]) == .screenshot(nil))
        #expect(try call(["op": "screenshot", "window": "w12"]) == .screenshot(.init(window: "w12")))
        #expect(try call(["op": "click", "ref": "e3"]) == .click(ref: "e3", button: .left, count: 1, toFront: false))
        #expect(try call(["op": "click", "ref": "e3", "button": "right", "count": 2, "bringToFront": true])
            == .click(ref: "e3", button: .right, count: 2, toFront: true))
        // The text goes as it is, spaces and line breaks included.
        #expect(try call(["op": "type", "ref": "e1", "text": " a\nb ", "replace": true]) == .type(ref: "e1", text: " a\nb ", replace: true, submit: false, toFront: false))
        #expect(try call(["op": "menu", "app": "TextEdit", "path": ["File", "Open…"]]) == .menu(.init(app: "TextEdit"), ref: nil, path: ["File", "Open…"], toFront: false))
        #expect(try call(["op": "open", "app": "TextEdit"]) == .open(app: "TextEdit", url: nil, toFront: false))
        #expect(try call(["op": "wait", "app": "Mail", "text": "Sent", "gone": true, "timeoutMs": 900]) == .wait(.init(app: "Mail"), text: "Sent", gone: true, timeoutMs: 900))
    }

    /// Shortcuts go through the menu bar, which an app only has in front: it would do nothing, in silence.
    @Test func onlyPlainKeysReachAnAppThatIsBehind() throws {
        for key in ["return", "x", "shift+left", "pagedown"] { #expect(!(try ComputerKey(key)).needsFront) }
        for key in ["cmd+a", "cmd+shift+t", "ctrl+cmd+f"] { #expect(try ComputerKey(key).needsFront) }
    }

    @Test func findsAnAppByTheNamePeopleUse() {
        let running = ["Spark Mail", "Safari", "Safari Technology Preview", "Notes"]
        func found(_ name: String) -> String? { ComputerControlRequest.Target.match(name, among: running) }
        #expect(found("spark") == "Spark Mail")
        // The whole name wins, and a doubt isn't resolved by guessing.
        #expect(found("Safari") == "Safari")
        #expect(found("saf") == nil)
        #expect(found("Mail") == nil)
    }

    @Test func menuGoesToTheFrontWhenAsked() throws {
        #expect(try call(["op": "menu", "app": "TextEdit", "path": ["Edit", "Copy"], "bringToFront": true])
            == .menu(.init(app: "TextEdit"), ref: nil, path: ["Edit", "Copy"], toFront: true))
    }

    @Test func refusesWhatIsIncomplete() {
        #expect(refusal(["op": "click"]) == .invalidRequest)
        #expect(refusal(["op": "click", "ref": "e1", "count": 9]) == .invalidRequest)
        #expect(refusal(["op": "type", "ref": "e1"]) == .invalidRequest)
        #expect(refusal(["op": "key", "app": "Mail", "key": "hyper+x"]) == .invalidRequest)
        // A key with nowhere to go would land wherever the user is.
        #expect(refusal(["op": "key", "key": "return"]) == .invalidRequest)
        #expect(refusal(["op": "menu", "app": "Mail", "path": []]) == .invalidRequest)
        #expect(refusal(["op": "open"]) == .invalidRequest)
        #expect(refusal(["op": "wait", "app": "Mail", "text": "x", "timeoutMs": 999_999]) == .invalidRequest)
        #expect(refusal(["op": "format-disk"]) == .invalidRequest)
        #expect(throws: ComputerControlError.self) { try ComputerControlCall(json: ["op": "apps"]) }
    }

    @Test func namesTheMethodOfOneMac() {
        #expect(ComputerControlRPC.registration(machineId: "m1") == "m1:device.computer.v1")
        #expect(ComputerControlRPC.machineId(of: "m1:device.computer.v1") == "m1")
        #expect(ComputerControlRPC.machineId(of: "m1:device.screen.v1.status") == nil)
        #expect(ComputerControlRPC.failure(.init(.disabled, "Off")) == ["ok": false, "errorCode": "disabled", "error": "Off"])
    }

    // MARK: Keys

    @Test func readsKeysByName() throws {
        #expect(try ComputerKey("return") == ComputerKey(code: 0x24, modifiers: []))
        #expect(try ComputerKey("Cmd+Shift+T") == ComputerKey(code: 0x11, modifiers: [.command, .shift]))
        #expect(try ComputerKey("ctrl+alt+left") == ComputerKey(code: 0x7B, modifiers: [.control, .option]))
        #expect(try ComputerKey("f5").code == 0x60)
        for bad in ["", "cmd", "cmd+", "a+b", "cmd+,"] { #expect(throws: ComputerControlError.self) { try ComputerKey(bad) } }
    }

    // MARK: The window as text

    private func node(_ id: Int, _ role: String, _ label: String? = nil, value: String? = nil, _ children: [ComputerNode] = []) -> ComputerNode {
        ComputerNode(id: id, role: role, label: label, value: value, children: children)
    }

    private func node(_ id: Int, _ role: String, _ children: [ComputerNode]) -> ComputerNode { ComputerNode(id: id, role: role, children: children) }

    @Test func aWindowReadsAsAnOutline() {
        var search = node(5, "AXTextField", "Search", value: "tax \"2026\"")
        search.isFocused = true
        var send = node(6, "AXButton", "Send", [node(7, "AXStaticText", value: "Send")])
        send.isEnabled = false
        var urgent = node(8, "AXCheckBox", "Urgent", value: "1")
        urgent.isChecked = true
        let window = node(1, "AXWindow", "Inbox", [
            node(2, "AXGroup", [node(3, "AXScrollArea", [node(4, "AXStaticText", value: "Hello\nthere")])]),
            search, send, urgent, node(9, "AXScrollBar", [node(10, "AXButton", "Up")]),
        ])
        let outline = ComputerOutline(window)
        #expect(outline.text == """
        - window "Inbox" [e1]
          - text "Hello\\nthere" [e2]
          - text field "Search" value="tax \\"2026\\"" focused [e3]
          - button "Send" disabled [e4]
          - checkbox "Urgent" checked [e5]
        """)
        #expect(outline.refs == ["e1": 1, "e2": 4, "e3": 5, "e4": 6, "e5": 8])
        #expect(!outline.isTruncated)
    }

    @Test func aRowOfTextIsOneLine() {
        var row = node(2, "AXRow", [node(3, "AXCell", [node(4, "AXStaticText", value: "Report.pdf")]), node(5, "AXCell", [node(6, "AXStaticText", value: "2 MB")])])
        row.isSelected = true
        let withButton = node(7, "AXRow", [node(8, "AXCell", [node(9, "AXStaticText", value: "Old"), node(10, "AXButton", "Delete")])])
        #expect(ComputerOutline(node(1, "AXTable", "Files", [row, withButton])).text == """
        - table "Files" [e1]
          - row "Report.pdf · 2 MB" selected [e2]
          - row [e3]
            - text "Old" [e4]
            - button "Delete" [e5]
        """)
    }

    @Test func aNamelessButtonSaysWhatItIs() {
        var close = node(1, "AXButton")
        close.subrole = "AXCloseButton"
        var tab = node(2, "AXRadioButton", "General")
        tab.subrole = "AXTabButton"
        #expect(ComputerOutline(node(0, "AXWindow", [close, tab])).text == """
        - window [e1]
          - close button [e2]
          - tab "General" [e3]
        """)
    }

    @Test func aPasswordIsNeverInTheOutline() {
        var password = node(1, "AXTextField", "Password", value: "hunter2")
        password.isSecure = true
        #expect(ComputerOutline(password).text == "- password field \"Password\" [e1]")
    }

    /// A number is never used twice, so an old one can't quietly mean something else after reading again.
    @Test func refsGoOnFromWhereTheyWere() {
        let first = ComputerOutline(node(1, "AXButton", "A"))
        let second = ComputerOutline(node(9, "AXButton", "B"), firstRef: first.nextRef)
        #expect(second.refs == ["e2": 9])
        #expect(second.nextRef == 3)
    }

    @Test func aLongWindowIsCutBetweenLines() {
        let rows = (1...50).map { node($0, "AXButton", "Button \($0)") }
        let outline = ComputerOutline(node(0, "AXWindow", "W", rows), maxChars: 100)
        #expect(outline.isTruncated)
        #expect(outline.text.count <= 100)
        #expect(outline.text.hasSuffix("]"))
        #expect(outline.refs.count == outline.text.split(separator: "\n").count)
    }

    // MARK: Whether what was typed is there

    @Test func tellsWhetherTheTextLanded() {
        func outcome(_ before: String, _ after: String, _ text: String, replace: Bool = false) -> ComputerTyping.Outcome {
            ComputerTyping.outcome(before: before, after: after, text: text, replace: replace)
        }
        #expect(outcome("", "Hola", "Hola") == .landed)
        #expect(outcome("Hola ", "Hola Ana", "Ana") == .landed)
        #expect(outcome("viejo", "nuevo", "nuevo", replace: true) == .landed)
        // Editors add a line break of their own, or their own spaces.
        #expect(outcome("\n", "Hola\u{a0}Ana\n", "Hola Ana", replace: true) == .landed)
        // A number field that adds instead of replacing.
        #expect(outcome("1800", "18001200", "1200", replace: true) == .different)
        #expect(outcome("Hola", "Hola", "Hola") == .unchanged)
        #expect(outcome("", "", "Hola") == .unchanged)
        #expect(outcome("", "Ho", "Hola") == .different)
    }

    // MARK: The switch

    @Test func agentsAreOffUntilTheUserTurnsThemOn() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!ComputerControlSwitch.isOn(in: folder))
        try ComputerControlSwitch.set(true, in: folder)
        #expect(ComputerControlSwitch.isOn(in: folder))
        try ComputerControlSwitch.set(false, in: folder)
        #expect(!ComputerControlSwitch.isOn(in: folder))
        try Data("not json".utf8).write(to: folder.appending(path: ComputerControlSwitch.fileName))
        #expect(!ComputerControlSwitch.isOn(in: folder))
    }
}
