import AppKit
import ApplicationServices
import HappierKit

/// Agents using this Mac (`ComputerControlRPC`): one thing at a time, whoever asks, on a queue of its own,
/// because the focus, the keyboard and the pasteboard are one for all. It acts on the elements an agent has
/// read, never on coordinates, in the background when the app allows it, and it says when it can't tell
/// that something worked instead of doing it twice.
final class ComputerController: @unchecked Sendable {
    /// What an agent read, to act on it later.
    private struct Known {
        let element: AXElement
        let window: AXElement
        let role: String
        let label: String?
    }

    /// One session's refs. They're those of its last read, but their numbers go on (`ComputerOutline.nextRef`).
    private struct Reading {
        var known: [String: Known] = [:]
        var nextRef = 1
    }

    private static let waitStep: Duration = .milliseconds(400)
    private static let defaultWaitMs = 10_000
    /// Of the sessions, the ones that read last.
    private static let maxReadings = 30

    private let queue = DispatchQueue(label: "dev.happier.screen.computer", qos: .userInitiated)
    private let input: InputInjector
    private let isAllowed: @Sendable () -> Bool
    /// A session is using the Mac: its title, for the menu bar.
    private let used: @Sendable (String) -> Void
    private let log: @Sendable (String) -> Void

    // Only on `queue`.
    private var readings: [String: Reading] = [:]
    private var readers: [String] = []
    private var chromium: [pid_t: Bool] = [:]

    init(input: InputInjector, isAllowed: @escaping @Sendable () -> Bool, used: @escaping @Sendable (String) -> Void, log: @escaping @Sendable (String) -> Void) {
        self.input = input
        self.isAllowed = isAllowed
        self.used = used
        self.log = log
        AXElement.limitWaits(to: 3)
    }

    func handle(_ params: JSONValue) async -> JSONValue {
        do {
            let call = try ComputerControlCall(json: params)
            guard case .wait(let target, let text, let gone, let timeoutMs) = call.request else { return try await run(call) { try self.perform(call) } }
            return try await wait(call, target, text: text, gone: gone, timeoutMs: timeoutMs ?? Self.defaultWaitMs)
        } catch {
            let error = error as? ComputerControlError ?? .init(.unavailable, String(describing: error))
            return ComputerControlRPC.failure(error)
        }
    }

    /// On the queue, if agents may.
    private func run(_ call: ComputerControlCall, _ work: @escaping @Sendable () throws -> JSONValue) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try self.checkAllowed()
                    self.used(call.sessionTitle ?? "An agent")
                    return try work()
                })
            }
        }
    }

    private func checkAllowed() throws(ComputerControlError) {
        guard isAllowed() else {
            throw .init(.disabled, "The user doesn't let agents use this Mac now (Happier for Mac, Settings, Remote Screen, Let Agents Use This Mac). Don't look for another way in: ask them.")
        }
        guard AXIsProcessTrusted() else {
            throw .init(.permissionMissing, "Happier Screen doesn't have Accessibility on this Mac. The user gives it in Happier for Mac, Settings, Remote Screen.")
        }
    }

    private func perform(_ call: ComputerControlCall) throws -> JSONValue {
        switch call.request {
        case .apps:
            return answer(apps())
        case .read(let target, let maxChars, let image):
            return try read(target, for: call.sessionId, maxChars: maxChars ?? ComputerOutline.defaultMaxChars, image: image)
        case .screenshot(let target):
            guard CGPreflightScreenCaptureAccess() else {
                throw ComputerControlError(.permissionMissing, "Happier Screen doesn't have Screen Recording on this Mac. The user gives it in Happier for Mac, Settings, Remote Screen.")
            }
            guard let target else { return answer("The main display.", image: try .take(of: nil)) }
            let window = try find(target)
            return answer("", window: window, image: try picture(of: window))
        case .click(let ref, let button, let count, let toFront):
            let known = try known(ref, for: call.sessionId)
            record("click", known, call)
            return answer(try click(known, button: button, count: count, toFront: toFront), window: known.window)
        case .type(let ref, let text, let replace, let submit, let toFront):
            let known = try known(ref, for: call.sessionId)
            record("type", known, call)
            return answer(try type(text, into: known, replace: replace, submit: submit, toFront: toFront), window: known.window)
        case .key(let key, let target, let ref, let toFront):
            let known = try ref.map { try self.known($0, for: call.sessionId) }
            let window = try known?.window ?? find(target)
            log("agent control: key in \(appName(window.pid)) for session \(call.sessionId)")
            return answer(try press(key, in: window, on: known, toFront: toFront), window: window)
        case .menu(let target, let ref, let path, let toFront):
            if let ref {
                let known = try known(ref, for: call.sessionId)
                record("menu", known, call)
                if toFront { try bringToFront(known.window) }
                return answer(try choose(path, fromMenuOf: known), window: known.window)
            }
            let app = try findApp(target)
            log("agent control: menu in \(appName(app.pid)) for session \(call.sessionId)")
            if toFront { try bringToFront(try find(target)) }
            return answer(try choose(path, fromMenuBarOf: app))
        case .open(let app, let url, let toFront):
            log("agent control: open \(app ?? "a link") for session \(call.sessionId)")
            return answer(try open(app: app, url: url, toFront: toFront))
        case .wait:
            throw ComputerControlError(.invalidRequest, "")
        }
    }

    /// What was done and where; never what was written.
    private func record(_ what: String, _ known: Known, _ call: ComputerControlCall) {
        log("agent control: \(what) on a \(known.role) in \(appName(known.element.pid)) for session \(call.sessionId)")
    }

    private func answer(_ text: String, window: AXElement? = nil, image: MacPicture? = nil, truncated: Bool = false) -> JSONValue {
        var object: [String: JSONValue] = ["ok": true, "computer": .string(Host.current().localizedName ?? "Mac"), "text": .string(text)]
        if let window {
            var about: [String: JSONValue] = ["app": .string(appName(window.pid)), "title": .string(window.string(kAXTitleAttribute) ?? "")]
            if let id = MacWindow.matching(window, among: MacWindow.all())?.ref { about["id"] = .string(id) }
            object["window"] = .object(about)
        }
        if let image { object["image"] = image.json }
        if truncated { object["truncated"] = true }
        return .object(object)
    }

    // MARK: Finding

    private func appName(_ pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)" }

    private func apps() -> String {
        let windows = Dictionary(grouping: MacWindow.all(), by: \.pid)
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return running.sorted { ($0.processIdentifier == front ? 0 : 1, $0.localizedName ?? "") < ($1.processIdentifier == front ? 0 : 1, $1.localizedName ?? "") }.map { app in
            let pid = app.processIdentifier
            let head = "- \(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "no bundle id"), pid \(pid))" + (pid == front ? " in front" : "")
            return ([head] + (windows[pid] ?? []).map { window in
                "  - \"\(window.title)\" [\(window.ref)] \(Int(window.frame.width))×\(Int(window.frame.height))" + (window.isOnScreen ? "" : " not on screen")
            }).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private func findApp(_ target: ComputerControlRequest.Target) throws -> AXElement {
        if target.window != nil { return AXElement(pid: try find(target).pid) }
        guard let wanted = target.app else {
            guard let front = NSWorkspace.shared.frontmostApplication else { throw ComputerControlError(.appNotFound, "No app is in front.") }
            return AXElement(pid: front.processIdentifier)
        }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
        func named(_ policy: NSApplication.ActivationPolicy) -> NSRunningApplication? {
            let apps = running.filter { $0.activationPolicy == policy }
            let name = ComputerControlRequest.Target.match(wanted, among: apps.compactMap(\.localizedName))
            return name.flatMap { name in apps.first { $0.localizedName == name } }
        }
        let found = running.first { String($0.processIdentifier) == wanted || $0.bundleIdentifier?.caseInsensitiveCompare(wanted) == .orderedSame }
            ?? named(.regular) ?? named(.accessory)
        guard let found else { throw ComputerControlError(.appNotFound, "\(wanted) isn't running. See computer_apps, or open it with computer_open.") }
        return AXElement(pid: found.processIdentifier)
    }

    /// The window asked for, or the one its app has in use.
    private func find(_ target: ComputerControlRequest.Target) throws -> AXElement {
        guard let id = target.window else {
            let app = try findApp(target)
            prepare(app)
            guard let window = app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute) ?? app.elements(kAXWindowsAttribute).first else {
                throw ComputerControlError(.windowNotFound, "\(appName(app.pid)) has no window open here.")
            }
            return window
        }
        let all = MacWindow.all()
        guard let wanted = all.first(where: { $0.ref == id }) else { throw ComputerControlError(.windowNotFound, "Window \(id) isn't there any more. See computer_apps.") }
        let app = AXElement(pid: wanted.pid)
        prepare(app)
        guard let window = app.elements(kAXWindowsAttribute).first(where: { MacWindow.matching($0, among: all)?.id == wanted.id }) else {
            throw ComputerControlError(.windowNotFound, "Window \(id) of \(appName(wanted.pid)) can't be reached: it may be minimized or in another Space.")
        }
        return window
    }

    /// Chromium and the apps made with it (Slack, Spark…) describe their windows only to who asks.
    private func prepare(_ app: AXElement) {
        guard chromium[app.pid] == nil else { return }
        let isChromium = Self.isChromium(app.pid)
        chromium[app.pid] = isChromium
        guard isChromium else { return }
        if app.set("AXManualAccessibility", kCFBooleanTrue) != .success { app.set("AXEnhancedUserInterface", kCFBooleanTrue) }
        Thread.sleep(forTimeInterval: 1)
    }

    private static func isChromium(_ pid: pid_t) -> Bool {
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL,
              let frameworks = try? FileManager.default.contentsOfDirectory(atPath: bundle.appending(path: "Contents/Frameworks").path) else { return false }
        return frameworks.contains { $0.contains(/^(Electron|Chromium|Google Chrome|Microsoft Edge|Brave Browser|Arc|Vivaldi|Opera).* Framework\.framework$|^Electron Framework\.framework$/) }
    }

    private func known(_ ref: String, for sessionId: String) throws -> Known {
        guard let known = readings[sessionId]?.known[ref] else {
            throw ComputerControlError(.elementNotFound, "\(ref) isn't from your last computer_read. Read the window again and use its refs.")
        }
        guard known.element.role == known.role, Self.label(of: known.element) == known.label else {
            throw ComputerControlError(.elementNotFound, "What \(ref) named isn't there any more, or it changed. Read the window again.")
        }
        return known
    }

    /// What tells an element from another that took its place. A field's value may change; a text is its value.
    private static func label(of element: AXElement) -> String? {
        element.role == kAXStaticTextRole ? element.text : element.string(kAXTitleAttribute)?.nonEmpty ?? element.string(kAXDescriptionAttribute)
    }

    // MARK: Reading

    private func read(_ target: ComputerControlRequest.Target, for sessionId: String, maxChars: Int, image: Bool) throws -> JSONValue {
        let window = try find(target)
        var reader = WindowReader()
        guard var root = reader.read(window) else { throw ComputerControlError(.unavailable, "\(appName(window.pid)) doesn't answer.") }
        // An open menu hangs from the app, not from the window.
        root.children += AXElement(pid: window.pid).elements(kAXChildrenAttribute).filter { $0.role == kAXMenuRole }.compactMap { reader.read($0) }
        let outline = ComputerOutline(root, firstRef: readings[sessionId]?.nextRef ?? 1, maxChars: maxChars)
        var reading = Reading(nextRef: outline.nextRef)
        for (ref, id) in outline.refs {
            let element = reader.elements[id]
            reading.known[ref] = Known(element: element, window: window, role: element.role, label: Self.label(of: element))
        }
        readings[sessionId] = reading
        readers.removeAll { $0 == sessionId }
        readers.append(sessionId)
        while readers.count > Self.maxReadings { readings[readers.removeFirst()] = nil }

        // The text is worth it even if there's no picture to go with it.
        let picture = image && CGPreflightScreenCaptureAccess() ? try? picture(of: window) : nil
        let note = image && picture == nil ? "\n(No picture: this Mac didn't let Happier Screen take it.)" : ""
        return answer(outline.text + note, window: window, image: picture, truncated: outline.isTruncated || reader.isIncomplete)
    }

    private func picture(of window: AXElement) throws -> MacPicture {
        guard let id = MacWindow.matching(window, among: MacWindow.all())?.id else { throw ComputerControlError(.windowNotFound, "That window can't be captured.") }
        return try .take(of: id)
    }

    private func wait(_ call: ComputerControlCall, _ target: ComputerControlRequest.Target, text: String, gone: Bool, timeoutMs: Int) async throws -> JSONValue {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while true {
            let isThere = try await run(call) {
                var reader = WindowReader()
                guard let window = try? self.find(target), let root = reader.read(window) else { return false }
                return .bool(ComputerOutline(root, maxChars: 200_000).text.localizedCaseInsensitiveContains(text))
            }
            if isThere.boolValue != gone { return answer(gone ? "\"\(text)\" is gone." : "\"\(text)\" is there.") }
            guard ContinuousClock.now < deadline else { throw ComputerControlError(.timeout, "\"\(text)\" \(gone ? "is still there" : "didn't appear") after \(timeoutMs) ms.") }
            try await Task.sleep(for: Self.waitStep)
        }
    }

    // MARK: Clicking

    private func click(_ known: Known, button: RemoteScreenMouseButton, count: Int, toFront: Bool) throws -> String {
        let element = known.element
        guard element.flag(kAXEnabledAttribute) != false else { throw ComputerControlError(.refused, "It's disabled.") }
        let isPlain = button == .left && count == 1 && !toFront
        // Apps made with Chromium say yes to a press and do nothing.
        if isPlain, chromium[element.pid] != true {
            if element.actions.contains(kAXPressAction) {
                let result = element.perform(kAXPressAction)
                // An app that opens a dialog or a menu answers when it closes.
                guard result == .success || result == .cannotComplete else { throw ComputerControlError(.notVerified, "\(appName(element.pid)) refused the press (\(result.rawValue)). Read the window to see how it is.") }
                return "Pressed."
            }
            if let row = element.lineage.first(where: { $0.role == kAXRowRole }), row.canSet(kAXSelectedAttribute) {
                row.set(kAXSelectedAttribute, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 0.1)
                if row.flag(kAXSelectedAttribute) == true { return "Selected the row." }
            }
        }
        try pointAndClick(known, button: button, count: count)
        return "Clicked, with \(appName(element.pid)) in front."
    }

    /// The pointer goes to the middle of the element, clicks and comes back. Only if a click there is for it.
    private func pointAndClick(_ known: Known, button: RemoteScreenMouseButton, count: Int) throws {
        let element = known.element
        try bringToFront(known.window)
        if element.actions.contains("AXScrollToVisible") {
            _ = element.perform("AXScrollToVisible")
            Thread.sleep(forTimeInterval: 0.15)
        }
        guard let frame = element.frame, !frame.isEmpty, let around = known.window.frame else { throw ComputerControlError(.elementNotFound, "It isn't on screen any more. Read the window again.") }
        let visible = frame.intersection(around)
        guard !visible.isEmpty else { throw ComputerControlError(.refused, "It's out of view. Scroll to it (pagedown or arrows with computer_key) and read the window again.") }
        let point = CGPoint(x: visible.midX, y: visible.midY)
        guard let hit = AXElement.at(point), hit.pid == element.pid, isClear(hit, over: element) else {
            let what = AXElement.at(point).map { " (\($0.role)\(Self.label(of: $0)?.nonEmpty.map { " \"\($0.prefix(60))\"" } ?? "") of \(appName($0.pid)))" } ?? ""
            throw ComputerControlError(.refused, "Something covers it\(what), so the click would land there. Read the window, or take a screenshot of the display.")
        }
        try checkAllowed()
        let before = CGEvent(source: nil)?.location
        input.move(to: point, dragging: nil)
        Thread.sleep(forTimeInterval: 0.05)
        for click in 1...count {
            input.button(button, down: true, at: point, clicks: click, modifiers: [])
            Thread.sleep(forTimeInterval: 0.03)
            input.button(button, down: false, at: point, clicks: click, modifiers: [])
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let before { input.move(to: before, dragging: nil) }
    }

    /// Whether a click on `hit`, what macOS says is at that point, is for `element`. Chromium often answers with
    /// what holds it. In its windows' top bar it answers with the bare view that lets it be dragged, which isn't
    /// part of the page and lets the clicks on the page's buttons through.
    private func isClear(_ hit: AXElement, over element: AXElement) -> Bool {
        if hit.isInside(element) || element.isInside(hit) { return true }
        return chromium[element.pid] == true && hit.role == kAXGroupRole && hit.elements(kAXChildrenAttribute).isEmpty
            && !hit.lineage.contains { $0.role == "AXWebArea" }
    }

    /// The app's keys go to it, or to a dialog of its own.
    private static func isInUse(_ window: AXElement, of app: AXElement) -> Bool { app.element(kAXFocusedWindowAttribute)?.isInside(window) == true }

    private func bringToFront(_ window: AXElement) throws {
        let app = AXElement(pid: window.pid)
        func isReady() -> Bool { app.flag(kAXFrontmostAttribute) == true && Self.isInUse(window, of: app) }
        if isReady() { return }
        try checkAllowed()
        // An app that was opened behind the others takes its time the first time.
        for turn in 0..<30 {
            if turn % 10 == 0 {
                app.set(kAXFrontmostAttribute, kCFBooleanTrue)
                _ = window.perform(kAXRaiseAction)
                window.set(kAXMainAttribute, kCFBooleanTrue)
            }
            Thread.sleep(forTimeInterval: 0.1)
            if isReady() { return Thread.sleep(forTimeInterval: 0.15) }
        }
        throw ComputerControlError(.refused, "\(appName(window.pid)) didn't come to the front.")
    }

    // MARK: Writing

    private func type(_ text: String, into known: Known, replace: Bool, submit: Bool, toFront: Bool) throws -> String {
        let element = known.element
        guard !element.isSecure else { throw ComputerControlError(.refused, "It's a password field. The user writes their own passwords: leave it ready and ask them.") }
        guard element.flag(kAXEnabledAttribute) != false else { throw ComputerControlError(.refused, "It's disabled.") }
        // Web editors ignore a value set from outside, and take a line break typed as a key for Send: what they
        // take is a paste, which is a shortcut (`ComputerKey.needsFront`).
        let pastes = chromium[element.pid] == true || element.lineage.contains { $0.role == "AXWebArea" }
            || !(element.canSet(kAXValueAttribute) || element.canSet(kAXSelectedTextAttribute))
        if toFront || pastes { try bringToFront(known.window) }
        try focus(known)
        let before = element.text
        if pastes {
            try paste(text, into: element, replacingAll: replace && !before.isEmpty)
        } else if replace {
            element.set(kAXValueAttribute, text as CFString)
        } else {
            element.set(kAXSelectedTextAttribute, text as CFString)
        }
        var outcome = ComputerTyping.Outcome.unchanged
        for _ in 0..<15 {
            outcome = ComputerTyping.outcome(before: before, after: element.text, text: text, replace: replace)
            if outcome == .landed { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        switch outcome {
        case .landed: break
        case .unchanged:
            throw ComputerControlError(.notVerified, "The field is as it was: \(appName(element.pid)) didn't take the text. " + (toFront || pastes ? "Read the window to see how it is." : "Try with bringToFront."))
        case .different:
            throw ComputerControlError(.notVerified, "The field changed, but not into that text. Read the window before writing again.")
        }
        let how = pastes ? "Written, with \(appName(element.pid)) in front" : "Written"
        guard submit else { return how + "." }
        try checkAllowed()
        press(.returnKey, for: element.pid)
        return how + ", and Return pressed."
    }

    private func focus(_ known: Known) throws {
        let element = known.element, app = AXElement(pid: element.pid)
        func hasFocus() -> Bool { element.flag(kAXFocusedAttribute) == true || app.element(kAXFocusedUIElementAttribute) == element }
        known.window.set(kAXMainAttribute, kCFBooleanTrue)
        element.set(kAXFocusedAttribute, kCFBooleanTrue)
        for _ in 0..<5 where !hasFocus() { Thread.sleep(forTimeInterval: 0.1) }
        if !hasFocus() {
            try pointAndClick(known, button: .left, count: 1)
            for _ in 0..<5 where !hasFocus() { Thread.sleep(forTimeInterval: 0.1) }
        }
        guard hasFocus() else { throw ComputerControlError(.refused, "It doesn't take the keyboard, so writing could land somewhere else.") }
    }

    /// Through the pasteboard, which gets back what it had.
    private func paste(_ text: String, into element: AXElement, replacingAll: Bool) throws {
        try checkAllowed()
        if replacingAll {
            press(.selectAll, for: element.pid)
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard !text.isEmpty else { return replacingAll ? press(.delete, for: element.pid) : () }
        let saved = DispatchQueue.main.sync { PasteboardLoan.take(for: text) }
        press(.paste, for: element.pid)
        // The app reads it when it gets to the key.
        Thread.sleep(forTimeInterval: 0.6)
        DispatchQueue.main.sync { saved.giveBack() }
    }

    private func press(_ key: ComputerKey, in window: AXElement, on known: Known?, toFront: Bool) throws -> String {
        let app = AXElement(pid: window.pid)
        if toFront { try bringToFront(window) }
        guard !key.needsFront || app.flag(kAXFrontmostAttribute) == true else {
            throw ComputerControlError(.refused, "Shortcuts don't reach an app that's behind the others. Use bringToFront, or choose the item with computer_menu.")
        }
        if let known { try focus(known) } else { window.set(kAXMainAttribute, kCFBooleanTrue) }
        // Keys go to the window the app has in use.
        guard Self.isInUse(window, of: app) else { throw ComputerControlError(.refused, "\(appName(window.pid)) has another window in use. Bring this one with bringToFront.") }
        if app.element(kAXFocusedUIElementAttribute)?.isSecure == true, !key.leavesPassword {
            throw ComputerControlError(.refused, "The keyboard is in a password field. The user writes their own passwords.")
        }
        try checkAllowed()
        press(key, for: window.pid)
        return "Pressed. Read the window to see what it did."
    }

    /// To the app itself, whatever is in front.
    private func press(_ key: ComputerKey, for pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: down) else { continue }
            event.flags = InputInjector.flags(key.modifiers)
            event.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.02)
        }
        // So that reading right after sees what it did.
        Thread.sleep(forTimeInterval: 0.15)
    }

    // MARK: Menus

    private func choose(_ path: [String], fromMenuBarOf app: AXElement) throws -> String {
        guard let bar = app.element(kAXMenuBarAttribute) else { throw ComputerControlError(.unavailable, "\(appName(app.pid)) has no menu bar.") }
        return try choose(path, in: bar.elements(kAXChildrenAttribute))
    }

    private func choose(_ path: [String], fromMenuOf known: Known) throws -> String {
        let element = known.element
        // A web page's menu hangs from what holds the page; other apps', from the element or from the app.
        let holders = [element] + element.lineage.drop { $0.role != "AXWebArea" }.dropFirst() + [AXElement(pid: element.pid)]
        func menu() -> AXElement? { holders.lazy.flatMap { $0.elements(kAXChildrenAttribute) }.first { $0.role == kAXMenuRole } }
        if menu() == nil {
            // It answers once the menu closes.
            _ = element.perform(element.actions.contains(kAXShowMenuAction) && !element.actions.contains(kAXPressAction) ? kAXShowMenuAction : kAXPressAction)
            for _ in 0..<20 where menu() == nil { Thread.sleep(forTimeInterval: 0.1) }
        }
        guard let menu = menu() else { throw ComputerControlError(.elementNotFound, "It didn't open a menu that can be read. Click it and read the window.") }
        do { return try choose(path, in: menu.elements(kAXChildrenAttribute)) } catch {
            _ = menu.perform(kAXCancelAction)
            throw error
        }
    }

    private func choose(_ path: [String], in items: [AXElement]) throws -> String {
        func plain(_ title: String) -> String { title.replacing("...", with: "…").trimmingCharacters(in: .whitespaces).lowercased() }
        var items = items
        for (index, name) in path.enumerated() {
            guard let item = items.first(where: { plain($0.string(kAXTitleAttribute) ?? "") == plain(name) }) else {
                let there = items.compactMap { $0.string(kAXTitleAttribute)?.nonEmpty }.joined(separator: ", ")
                throw ComputerControlError(.elementNotFound, "There's no \"\(name)\". There is: \(there)")
            }
            guard index == path.count - 1 else {
                items = item.elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute) ?? []
                continue
            }
            guard item.flag(kAXEnabledAttribute) != false else {
                let isBehind = AXElement(pid: item.pid).flag(kAXFrontmostAttribute) != true
                throw ComputerControlError(.refused, "\"\(name)\" is disabled now." + (isBehind ? " Apps that are behind disable what acts on the selection: try with bringToFront." : ""))
            }
            try checkAllowed()
            let result = item.perform(kAXPressAction)
            guard result == .success || result == .cannotComplete else { throw ComputerControlError(.notVerified, "The menu didn't take it (\(result.rawValue)).") }
        }
        return "Chose \(path.joined(separator: " › "))."
    }

    // MARK: Opening

    private func open(app: String?, url: String?, toFront: Bool) throws -> String {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = toFront
        let link: URL? = try url.map {
            guard let link = $0.hasPrefix("/") || $0.hasPrefix("~") ? URL(filePath: ($0 as NSString).expandingTildeInPath) : URL(string: $0), link.scheme != nil else {
                throw ComputerControlError(.invalidRequest, "\($0) isn't a link or a path.")
            }
            return link
        }
        let program = try app.map { name in
            guard let found = Self.program(named: name) else { throw ComputerControlError(.appNotFound, "There's no app called \(name) on this Mac.") }
            return found
        }
        nonisolated(unsafe) var problem: Error?
        let done = DispatchSemaphore(value: 0)
        let finish: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, error in
            problem = error
            done.signal()
        }
        switch (link, program) {
        case (let link?, let program?): NSWorkspace.shared.open([link], withApplicationAt: program, configuration: configuration, completionHandler: finish)
        case (let link?, nil): NSWorkspace.shared.open(link, configuration: configuration, completionHandler: finish)
        case (nil, let program?): NSWorkspace.shared.openApplication(at: program, configuration: configuration, completionHandler: finish)
        case (nil, nil): throw ComputerControlError(.invalidRequest, "app or url is required")
        }
        guard done.wait(timeout: .now() + 20) == .success else { throw ComputerControlError(.timeout, "macOS is still opening it.") }
        if let problem { throw ComputerControlError(.unavailable, problem.localizedDescription) }
        return "Opened."
    }

    private static func program(named name: String) -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }) { return running.bundleURL }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", home + "/Applications"].lazy
            .map { URL(filePath: "\($0)/\(name).app") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

private extension ComputerKey {
    static let returnKey = try! ComputerKey("return")
    static let selectAll = try! ComputerKey("cmd+a")
    static let paste = try! ComputerKey("cmd+v")
    static let delete = try! ComputerKey("delete")

    /// Allowed with the keyboard in a password field: it moves on without writing in it.
    var leavesPassword: Bool {
        [RemoteScreenKeymap.Key.returnKey, RemoteScreenKeymap.Key.tab, RemoteScreenKeymap.Key.escape].contains(code)
    }
}

/// The pasteboard, borrowed to write a text: what was there is kept aside and put back.
struct PasteboardLoan: @unchecked Sendable {
    /// Clipboard managers, and Happier's own to the device watching (`ClipboardBridge`), leave this alone.
    static let passing = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let items: [[(NSPasteboard.PasteboardType, Data)]]
    private let change: Int

    static func take(for text: String) -> PasteboardLoan {
        let pasteboard = NSPasteboard.general
        let items = (pasteboard.pasteboardItems ?? []).map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: passing)
        return PasteboardLoan(items: items, change: pasteboard.changeCount)
    }

    /// Unless something else was copied meanwhile.
    func giveBack() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == change else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }
}
