import Foundation
import Observation
import os

/// A shell on one of your machines, run by its daemon (`daemon.terminal.*`,
/// `packages/protocol/src/daemonTerminal.ts`; the web app's `useMachineTerminalSession.ts`).
/// The daemon keeps the shell and what it printed under `key`: opening the same key again, here or
/// on another device, shows the same shell with its output from the start.
@MainActor @Observable
public final class MachineTerminal {
    public enum State: Equatable, Sendable {
        case opening
        case running
        /// The shell ended; `restart` starts another.
        case exited(code: Int?)
        /// The machine refused (`code`, a `DaemonTerminalErrorCode`) or couldn't be reached.
        case failed(code: String?, message: String)
    }

    /// One call to the machine's daemon and its answer, as `HappierStore.machineRPC` gives it.
    public typealias Call = @MainActor (_ method: String, _ params: JSONValue) async throws -> JSONValue

    public private(set) var state: State = .opening
    /// The shell is as wide as it started and its machine can't change that (a daemon from before
    /// its PTY relays took resizes, `relayPtyProcess.ts`), while this screen is another width: long
    /// lines wrap wrong until `restart`. Height alone isn't said: the keyboard changes it all the
    /// time and only full-screen programs notice.
    public var keepsAnotherWidth: Bool { !canResize && shellSize?.cols != size?.cols }
    /// What the shell prints, in order, for the screen to draw.
    @ObservationIgnored public var onOutput: @MainActor (String) -> Void = { _ in }
    /// The output starts over from a shell's beginning (a new shell, or this one read again): the
    /// screen clears what it drew.
    @ObservationIgnored public var onRestart: @MainActor () -> Void = {}

    private struct Size: Equatable {
        let cols: Int
        let rows: Int
    }

    @ObservationIgnored private let key: String
    @ObservationIgnored private let folder: String?
    @ObservationIgnored private let call: Call
    /// This screen's size, and the shell's as far as this device knows it (nil: a shell another
    /// device or an earlier launch started).
    private var size: Size?
    private var shellSize: Size?
    private var canResize = true
    @ObservationIgnored private var terminalId: String?
    /// The reader of the open shell; nil while the screen is closed.
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// The reader's pause between empty reads, ended early when something was typed.
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var emptyReads = 0
    /// Typed and not sent yet. One call at a time carries it, which is what keeps its order.
    @ObservationIgnored private var typed = ""
    @ObservationIgnored private var typing = false
    @ObservationIgnored private var resizing = false

    /// `folder`: where the shell starts (nil: the daemon's own folder).
    public init(key: String, folder: String?, call: @escaping Call) {
        self.key = key
        self.folder = folder
        self.call = call
    }

    /// Opens the shell, the one already running under this key when there is one, for a screen of
    /// `cols`×`rows`, and reads what it prints from the start. Does nothing while open.
    public func open(cols: Int, rows: Int) {
        size = Size(cols: cols, rows: rows)
        guard reading == nil else { return }
        start("daemon.terminal.ensure")
    }

    /// Ends the running shell and starts another at this screen's size.
    public func restart() {
        start("daemon.terminal.restart")
    }

    /// Asks the machine again after it refused or couldn't be reached.
    public func retry() {
        start("daemon.terminal.ensure")
    }

    /// Stops reading. The shell stays on its machine, as with the web app: opening it again
    /// continues it, and the daemon ends the ones nobody used for a while (`terminalPtyConfig.ts`).
    public func close() {
        reading?.cancel()
        reading = nil
        nap?.cancel()
        typed = ""
    }

    /// What you typed or pasted, for the shell, in the order typed.
    public func send(_ text: String) {
        guard !text.isEmpty, state == .opening || state == .running else { return }
        typed += text
        sendTyped()
    }

    /// This screen's size now. The shell follows where its machine can change it.
    public func resize(cols: Int, rows: Int) {
        let next = Size(cols: cols, rows: rows)
        guard next != size else { return }
        size = next
        sendSize()
    }

    // MARK: - The shell

    private func start(_ method: String) {
        reading?.cancel()
        nap?.cancel()
        typed = ""
        state = .opening
        // Asked again with every shell: the daemon may have been updated since.
        canResize = true
        reading = Task { [weak self] in await self?.read(launching: method) }
    }

    /// Asks the machine for the shell: nil, and `failed`, when it gives none.
    private func launch(_ method: String) async -> String? {
        let asked = size
        var params: [String: JSONValue] = ["terminalKey": .string(key)]
        if let folder { params["cwd"] = .string(folder) }
        if let asked {
            params["cols"] = .number(Double(asked.cols))
            params["rows"] = .number(Double(asked.rows))
        }
        do {
            let answer = try await call(method, .object(params))
            guard !Task.isCancelled else { return nil }
            guard answer["ok"]?.boolValue == true, let id = answer["terminalId"]?.stringValue else {
                fail(code: answer["errorCode"]?.stringValue)
                return nil
            }
            // A new shell has the size asked. One found running has its own, which only this
            // device's earlier look at it can tell.
            if answer["reused"]?.boolValue != true { shellSize = asked } else if id != terminalId { shellSize = nil }
            terminalId = id
            state = .running
            onRestart()
            sendSize()
            sendTyped()
            return id
        } catch {
            if !Task.isCancelled { fail(error) }
            return nil
        }
    }

    /// Reads the shell until it ends, the screen closes, or its machine stops answering. The pace
    /// is the web app's (`useMachineTerminalSession.ts`): at once while it prints, then every
    /// 70 to 160 ms.
    private func read(launching method: String) async {
        guard var id = await launch(method) else { return }
        var cursor = 0
        // The daemon drops a shell nobody used for a while, and all of them when it restarts: the
        // first read that finds none opens it again, once per shell that did answer.
        var canReopen = false
        emptyReads = 0
        while !Task.isCancelled {
            let answer: JSONValue
            do {
                answer = try await call("daemon.terminal.stream.read", ["terminalId": .string(id), "cursor": .number(Double(cursor))])
            } catch {
                if !Task.isCancelled { fail(error) }
                return
            }
            guard !Task.isCancelled else { return }
            guard answer["ok"]?.boolValue == true else {
                let code = answer["errorCode"]?.stringValue
                guard code == "terminal_not_found", canReopen else { return fail(code: code) }
                canReopen = false
                guard let again = await launch("daemon.terminal.ensure") else { return }
                id = again
                cursor = 0
                continue
            }
            canReopen = true
            cursor = answer["nextCursor"]?.intValue ?? cursor
            let events = answer["events"]?.arrayValue ?? []
            var ended: State? = answer["done"]?.boolValue == true ? .exited(code: nil) : nil
            for event in events {
                switch event["t"]?.stringValue {
                case "data": onOutput(event["data"]?.stringValue ?? "")
                // The daemon keeps a bounded stretch of output (`bufferMaxBytes`); older is gone.
                case "gap": onOutput("\r\n[Output truncated]\r\n")
                case "exit": ended = .exited(code: event["exitCode"]?.intValue)
                // "url": links the daemon noticed; the screen finds them in the text itself.
                default: break
                }
            }
            if let ended {
                state = ended
                return
            }
            if events.isEmpty {
                emptyReads = min(10, emptyReads + 1)
                let pause = Task { [emptyReads] in _ = try? await Task.sleep(for: .milliseconds(60 + emptyReads * 10)) }
                nap = pause
                await pause.value
            } else {
                emptyReads = 0
            }
        }
    }

    private func sendTyped() {
        guard !typing, state == .running, !typed.isEmpty else { return }
        typing = true
        Task {
            while state == .running, let id = terminalId, !typed.isEmpty {
                let text = typed
                typed = ""
                do {
                    let answer = try await call("daemon.terminal.input", ["terminalId": .string(id), "data": .string(text)])
                    if answer["ok"]?.boolValue != true {
                        // The shell is gone; the reader says so or opens another. These keys were
                        // for the one that's gone.
                        Self.log.error("terminal input refused: \(answer["errorCode"]?.stringValue ?? "-", privacy: .public)")
                    }
                } catch {
                    Self.log.error("terminal input failed: \(error.localizedDescription, privacy: .public)")
                }
                // Its echo is about ready: read it now, not after the idle pause.
                emptyReads = 0
                nap?.cancel()
            }
            typing = false
        }
    }

    private func sendSize() {
        guard !resizing, state == .running, canResize, size != shellSize else { return }
        resizing = true
        Task {
            // The latest size each time: a window being dragged ends at the last one.
            while state == .running, canResize, let id = terminalId, let wanted = size, wanted != shellSize {
                let answer = try? await call("daemon.terminal.resize", ["terminalId": .string(id), "cols": .number(Double(wanted.cols)),
                                                                       "rows": .number(Double(wanted.rows))])
                if answer?["ok"]?.boolValue == true {
                    shellSize = wanted
                } else if answer?["errorCode"]?.stringValue == "terminal_resize_unavailable" {
                    canResize = false
                } else {
                    break  // gone or unreachable: the reader says so
                }
            }
            resizing = false
        }
    }

    private func fail(code: String?) {
        let message = switch code {
        case "terminal_disabled": String(localized: "Terminals are turned off on this machine.")
        case "terminal_cwd_denied": String(localized: "This machine doesn't open terminals in this folder.")
        case "terminal_spawn_failed": String(localized: "The machine couldn't start a shell.")
        default: String(localized: "The machine couldn't open the terminal.")
        }
        state = .failed(code: code, message: message)
    }

    private func fail(_ error: any Error) {
        state = .failed(code: (error as? HappierStore.RPCError)?.code, message: error.localizedDescription)
    }

    private static let log = Logger(subsystem: "dev.happier.apple", category: "terminal")
}
