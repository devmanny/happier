import Foundation
import Testing
@testable import HappierKit

/// `MachineTerminal` against the machine's daemon as `daemon.terminal.*` answers it
/// (`terminalPtySessionManager.ts`). Only the daemon is simulated; the terminal's own logic is real.
@MainActor @Suite struct MachineTerminalTests {
    @Test func itShowsWhatTheShellPrintsFromTheStartAndSendsWhatYouType() async throws {
        let daemon = Daemon()
        let (terminal, screen) = open(daemon)
        // Typed before the machine answered: kept for the shell, not lost.
        terminal.send("ls\r")
        try await until { terminal.state == .running }

        // The shell is the session's: its key, its folder, this screen's size.
        let launch = try #require(daemon.launches.first)
        #expect(launch.method == "daemon.terminal.ensure")
        #expect(launch.params["terminalKey"] == "session:s1:terminal" && launch.params["cwd"] == "/tmp/radar")
        #expect(launch.params["cols"] == 80 && launch.params["rows"] == 24)

        try await until { screen.text.contains("ls\r") }
        daemon.prints("README.md\r\n")
        try await until { screen.text.hasSuffix("README.md\r\n") }
        #expect(screen.text == "$ ls\rREADME.md\r\n")

        // Keys pressed while one is on its way reach the shell after it, in order, in one call.
        daemon.holdsInput = true
        terminal.send("a")
        try await until { daemon.waitingInputs == 1 }
        terminal.send("b")
        terminal.send("c")
        daemon.releaseInput()
        try await until { daemon.typed.joined() == "ls\rabc" }
        #expect(daemon.typed == ["ls\r", "a", "bc"])
        terminal.close()
    }

    @Test func aShellThatEndsSaysSoAndStartsAgainWhenAsked() async throws {
        let daemon = Daemon()
        let (terminal, screen) = open(daemon)
        try await until { terminal.state == .running }
        daemon.ends(code: 3)
        try await until { terminal.state == .exited(code: 3) }
        // Nothing to type into: keys after the end aren't kept for the next shell.
        terminal.send("x")

        terminal.restart()
        // The new shell's output on a clean screen.
        try await until { terminal.state == .running && screen.text == "$ " && daemon.launches.count == 2 }
        #expect(daemon.launches.last?.method == "daemon.terminal.restart" && screen.clears == 2)
        #expect(daemon.typed.isEmpty)
        terminal.close()
    }

    @Test func aShellTheMachineDroppedIsOpenedAgainAndARefusalIsSaid() async throws {
        let daemon = Daemon()
        let (terminal, screen) = open(daemon)
        try await until { screen.text == "$ " }
        // The daemon ended it (unused for a while, or it restarted): the next read finds none.
        daemon.drops()
        try await until { daemon.launches.count == 2 }
        try await until { terminal.state == .running && screen.text == "$ " && screen.clears == 2 }
        terminal.close()

        let off = Daemon()
        off.refusal = "terminal_disabled"
        let (refused, _) = open(off)
        try await until { if case .failed = refused.state { true } else { false } }
        guard case .failed(let code, _) = refused.state else { return }
        #expect(code == "terminal_disabled")

        let away = Daemon()
        away.unreachable = true
        let (unreached, _) = open(away)
        try await until { if case .failed = unreached.state { true } else { false } }
    }

    @Test func theShellFollowsTheScreensSizeWhereItsMachineCan() async throws {
        let daemon = Daemon()
        let (terminal, _) = open(daemon)
        try await until { terminal.state == .running }
        // A window being dragged: the machine ends at the last size.
        terminal.resize(cols: 90, rows: 24)
        terminal.resize(cols: 100, rows: 30)
        try await until { daemon.shellSize == "100x30" }
        #expect(!terminal.keepsAnotherWidth)
        terminal.close()

        // The installed daemon's PTY relay can't resize (`pythonPtyRelayProvider.ts`): the shell
        // keeps the width it started with, which matters once the screen's is another.
        let fixed = Daemon()
        fixed.canResize = false
        let (narrow, _) = open(fixed)
        try await until { narrow.state == .running }
        narrow.resize(cols: 80, rows: 12)   // the keyboard came up: same width
        try await until { fixed.refusedSizes == ["80x12"] }
        #expect(!narrow.keepsAnotherWidth)
        narrow.resize(cols: 120, rows: 12)  // the phone turned
        #expect(narrow.keepsAnotherWidth)
        // Starting it again gives it this screen's size.
        narrow.restart()
        try await until { narrow.state == .running && fixed.shellSize == "120x12" }
        #expect(!narrow.keepsAnotherWidth)
        narrow.close()
    }

    private func open(_ daemon: Daemon) -> (MachineTerminal, Screen) {
        let screen = Screen()
        let terminal = MachineTerminal(key: "session:s1:terminal", folder: "/tmp/radar") { method, params in
            try await daemon.call(method, params)
        }
        terminal.onOutput = { screen.text += $0 }
        terminal.onRestart = {
            screen.text = ""
            screen.clears += 1
        }
        terminal.open(cols: 80, rows: 24)
        return (terminal, screen)
    }
}

/// What the terminal's screen was given to draw.
@MainActor private final class Screen {
    var text = ""
    var clears = 0
}

@MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

/// One machine's daemon: a shell per key that prints a prompt, echoes what's typed, and keeps its
/// output from the start, read by cursor.
@MainActor private final class Daemon {
    private(set) var launches: [(method: String, params: JSONValue)] = []
    private(set) var typed: [String] = []
    private(set) var shellSize = ""
    private(set) var refusedSizes: [String] = []
    private(set) var waitingInputs = 0
    var canResize = true
    var refusal: String?
    var unreachable = false
    var holdsInput = false
    private var shellId: String?
    private var events: [JSONValue] = []
    private var made = 0
    private var held: [CheckedContinuation<Void, Never>] = []

    func prints(_ text: String) { events.append(["t": "data", "data": .string(text)]) }
    func ends(code: Int) { events.append(["t": "exit", "exitCode": .number(Double(code)), "signal": .null]) }
    func drops() { shellId = nil }
    func releaseInput() {
        holdsInput = false
        held.forEach { $0.resume() }
        held = []
    }

    func call(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        if unreachable { throw HappierStore.RPCError(message: "Machine is offline", code: nil) }
        let known = params["terminalId"]?.stringValue == shellId && shellId != nil
        switch method {
        case "daemon.terminal.ensure", "daemon.terminal.restart":
            launches.append((method, params))
            if let refusal { return ["ok": false, "errorCode": .string(refusal), "error": .string(refusal)] }
            if method == "daemon.terminal.ensure", let shellId { return ["ok": true, "terminalId": .string(shellId), "reused": true] }
            made += 1
            shellId = "t\(made)"
            events = []
            shellSize = "\(params["cols"]?.intValue ?? 0)x\(params["rows"]?.intValue ?? 0)"
            prints("$ ")
            return ["ok": true, "terminalId": .string("t\(made)"), "reused": false]
        case "daemon.terminal.stream.read":
            guard known else { return ["ok": false, "errorCode": "terminal_not_found", "error": "terminal_not_found"] }
            let cursor = params["cursor"]?.intValue ?? 0
            return ["ok": true, "terminalId": params["terminalId"] ?? .null, "events": .array(Array(events[cursor...])),
                    "nextCursor": .number(Double(events.count)), "done": false]
        case "daemon.terminal.input":
            if holdsInput {
                waitingInputs += 1
                await withCheckedContinuation { held.append($0) }
            }
            guard known else { return ["ok": false, "errorCode": "terminal_not_found", "error": "terminal_not_found"] }
            let text = params["data"]?.stringValue ?? ""
            typed.append(text)
            prints(text)
            return ["ok": true]
        case "daemon.terminal.resize":
            guard known else { return ["ok": false, "errorCode": "terminal_not_found", "error": "terminal_not_found"] }
            let size = "\(params["cols"]?.intValue ?? 0)x\(params["rows"]?.intValue ?? 0)"
            guard canResize else {
                refusedSizes.append(size)
                return ["ok": false, "errorCode": "terminal_resize_unavailable", "error": "terminal_resize_unavailable"]
            }
            shellSize = size
            return ["ok": true]
        default:
            return ["ok": false, "errorCode": "terminal_invalid_request", "error": "terminal_invalid_request"]
        }
    }
}
