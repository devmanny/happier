import Foundation

/// Where a terminal is opened: in a session's folder, or on a computer by itself (Manny, Dec 2026: to
/// look at something there without finding a session that runs on it).
public enum TerminalPlace: Hashable, Codable, Identifiable, Sendable {
    case session(String)
    case machine(String)

    public var id: Self { self }

    /// What its machine keeps the shell under: every device that opens the same place shows the same one.
    /// A session's is the web app's workspace shell (`SessionEmbeddedTerminalPane`).
    var key: String {
        switch self {
        case .session(let id): "session:\(id):terminal"
        case .machine(let id): "machine:\(id):terminal"
        }
    }
}

extension HappierStore {
    /// The shell of a session on its machine, in its folder, or a computer's own, in its home folder.
    /// Nil for a session that says no machine.
    public func terminal(at place: TerminalPlace) -> MachineTerminal? {
        if let known = terminals[place] { return known }
        let machineId: String, folder: String?
        switch place {
        case .session(let id):
            guard let session = sessions[id], let itsMachine = session.machineId else { return nil }
            (machineId, folder) = (itsMachine, session.path)
        case .machine(let id):
            // Its daemon knows which one that is (`expandHomeDirPath`).
            (machineId, folder) = (id, "~")
        }
        let terminal = MachineTerminal(key: place.key, folder: folder) { [weak self] method, params in
            guard let self else { throw CancellationError() }
            return try await self.machineRPC(machineId, method: method, params: params)
        }
        terminals[place] = terminal
        return terminal
    }
}
