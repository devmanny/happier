import Foundation

/// The computer a session runs on, as the top of its conversation shows it, and the ones it could go to.
public struct SessionComputer: Equatable, Sendable {
    /// Another computer of the account.
    public struct Destination: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let host: String?
        public let isOnline: Bool
    }

    public let name: String
    /// nil while nothing is known of it: the machines haven't arrived, or it's no longer one of them.
    public let isOnline: Bool?
    /// The ones that are off too: they show as such. Empty when the session can't move.
    public let destinations: [Destination]

    /// nil for a session that doesn't say where it runs. `movable`: whether it can change computers now.
    public init?(of session: Session, among machines: [Machine], movable: Bool, at now: Date) {
        let machine = machines.first { $0.id == session.machineId }
        guard let name = machine?.name ?? session.host ?? session.machineId else { return nil }
        self.name = name
        isOnline = machine?.isOnline(at: now)
        destinations = movable ? machines.filter { $0.id != session.machineId }.map {
            Destination(id: $0.id, name: $0.name, host: $0.host, isOnline: $0.isOnline(at: now))
        } : []
    }
}
