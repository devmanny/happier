import Foundation

extension HappierStore {
    /// The session's shell on its machine, in its folder: the web app's workspace shell
    /// (`SessionEmbeddedTerminalPane`), under the same key, so both apps and every device show the
    /// same one. Nil for a session that says no machine.
    public func terminal(forSession id: String) -> MachineTerminal? {
        if let known = terminals[id] { return known }
        guard let session = sessions[id], let machineId = session.machineId else { return nil }
        let terminal = MachineTerminal(key: "session:\(id):terminal", folder: session.path) { [weak self] method, params in
            guard let self else { throw CancellationError() }
            return try await self.machineRPC(machineId, method: method, params: params)
        }
        terminals[id] = terminal
        return terminal
    }
}
