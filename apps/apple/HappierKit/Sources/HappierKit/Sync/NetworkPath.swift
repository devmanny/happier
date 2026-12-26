import Foundation
import Network

/// This device's network, as the system describes it.
public struct NetworkPathStatus: Equatable, Sendable {
    /// Whether there is a usable network at all.
    public var satisfied: Bool
    /// Cellular, or another phone's Personal Hotspot (which joins as Wi-Fi).
    public var isExpensive: Bool
    /// Low Data Mode is on for this network.
    public var isConstrained: Bool

    public init(satisfied: Bool, isExpensive: Bool = false, isConstrained: Bool = false) {
        self.satisfied = satisfied
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

/// Whether the relay is reached is `connection`'s: the store words its offline notice with the
/// path ("no network" or "the server doesn't answer") and decides with it what comes down unasked.
public protocol NetworkPathMonitor: AnyObject, Sendable {
    func start(_ onChange: @escaping @Sendable (_ status: NetworkPathStatus) -> Void)
    func cancel()
}

/// The system's path monitor.
public final class SystemNetworkPathMonitor: NetworkPathMonitor {
    private let monitor = NWPathMonitor()

    public init() {}

    public func start(_ onChange: @escaping @Sendable (_ status: NetworkPathStatus) -> Void) {
        monitor.pathUpdateHandler = { path in
            onChange(NetworkPathStatus(satisfied: path.status == .satisfied, isExpensive: path.isExpensive, isConstrained: path.isConstrained))
        }
        monitor.start(queue: DispatchQueue(label: "dev.happier.network-path"))
    }

    public func cancel() { monitor.cancel() }
}
