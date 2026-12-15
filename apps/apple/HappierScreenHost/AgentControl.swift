import Foundation
import HappierKit
import ServiceManagement

/// An instance the Mac app opened, not the one launchd runs: applies the app's request to turn
/// Happier Screen's LaunchAgent on or off, writes the answer for the app, and quits. The helper
/// registers its own agent because macOS refuses it from the sandboxed app (`RemoteScreenAgent`).
enum AgentControl {
    static func run() -> Int32 {
        let log = HostLog.shared
        defer { log.flush() }
        guard let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HostStatusWriter.appGroup)?
            .appending(path: RemoteScreenHostStatus.folder) else {
            log("agent control: no App Group container")
            return 1
        }
        let requestURL = folder.appending(path: RemoteScreenAgent.requestFileName)
        let request = (try? Data(contentsOf: requestURL)).flatMap { try? RemoteScreenAgent.decode(RemoteScreenAgent.Request.self, from: $0) }
        try? FileManager.default.removeItem(at: requestURL)
        let fresh = request.flatMap { $0.isFresh() ? $0 : nil }

        let service = SMAppService.agent(plistName: RemoteScreenAgent.plistName)
        var problem: String?
        if let fresh {
            let registered = service.status == .enabled || service.status == .requiresApproval
            do {
                switch fresh.action {
                case .enable where !registered: try service.register()
                case .disable where registered: try service.unregister()
                default: break
                }
            } catch {
                problem = error.localizedDescription
            }
        }

        let state = RemoteScreenAgent.State(status: .init(service.status), answering: fresh?.id, problem: problem)
        let asked = request.map { $0.action.rawValue + (fresh == nil ? " (stale, ignored)" : "") } ?? "no request"
        log("agent control: \(asked) → \(state.status.rawValue)\(problem.map { ", \($0)" } ?? "")")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try RemoteScreenAgent.encode(state).write(to: folder.appending(path: RemoteScreenAgent.stateFileName), options: .atomic)
        } catch {
            log("agent control: can't write the answer: \(error.localizedDescription)")
            return 1
        }
        return problem == nil ? 0 : 1
    }
}

private extension RemoteScreenAgent.State.Status {
    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        case .notRegistered: self = .notRegistered
        @unknown default: self = .notRegistered
        }
    }
}
