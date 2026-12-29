import Foundation
import HappierKit
import HappierScreenKit

/// The helper on the relay (plan §3): the CLI's credentials, read again on each connection, a
/// user-scoped socket registering `<machineId>:device.screen.v1.{status,connect,disconnect}` and
/// `<machineId>:device.computer.v1` (agents using this Mac, `ComputerController`), sealed with the
/// machine key like the daemon's own RPC. Reconnects with backoff; a bad or reshaped `access.key` is
/// logged plainly and retried slowly (a CLI update or sign-in fixes it).
final class HostRelay: @unchecked Sendable {
    enum State: Equatable {
        case connecting
        case registered
        case failed(String)
    }

    static let maxBackoff: Duration = .seconds(30)
    static let credentialRetry: Duration = .seconds(60)
    static let registrationTimeout: Duration = .seconds(10)

    private let home: URL
    private let service: ScreenHostService
    private let computer: ComputerController
    private let log: @Sendable (String) -> Void
    private let stateChanged: @Sendable (State) -> Void
    private var task: Task<Void, Never>?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".happier"), service: ScreenHostService,
         computer: ComputerController, log: @escaping @Sendable (String) -> Void, stateChanged: @escaping @Sendable (State) -> Void) {
        self.home = home
        self.service = service
        self.computer = computer
        self.log = log
        self.stateChanged = stateChanged
    }

    /// The credentials as the helper would use them (for `--self-test` and the log; redacted).
    static func readCredentials(home: URL) throws -> RemoteScreenHostCredentials {
        guard let settings = try? Data(contentsOf: home.appending(path: "settings.json")) else {
            throw RemoteScreenHostCredentials.Failure.settingsUnreadable
        }
        let active = try RemoteScreenHostCredentials.activeServer(settings: settings)
        let keyURL = RemoteScreenHostCredentials.accessKeyPath(home: home, serverId: active.serverId)
        guard let accessKey = try? Data(contentsOf: keyURL) else {
            throw RemoteScreenHostCredentials.Failure.accessKeyFormatChanged("no access.key for server \(active.serverId); sign in with `happier auth login`")
        }
        return try RemoteScreenHostCredentials(settings: settings, accessKey: accessKey)
    }

    func start() {
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
    }

    private func run() async {
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            stateChanged(.connecting)
            let credentials: RemoteScreenHostCredentials
            do {
                credentials = try Self.readCredentials(home: home)
            } catch {
                let message = (error as? RemoteScreenHostCredentials.Failure)?.description ?? String(describing: error)
                log("credentials: \(message)")
                stateChanged(.failed(message))
                try? await Task.sleep(for: Self.credentialRetry)
                continue
            }
            do {
                try await serve(credentials)
                backoff = .seconds(1)
            } catch let error as SocketIOClient.ConnectError where error.message.contains("invalid-token") {
                log("relay rejected the CLI's token (\(credentials)); waiting for a new sign-in")
                stateChanged(.failed("The relay rejected this Mac's sign-in; run `happier auth login`."))
                try? await Task.sleep(for: Self.credentialRetry)
                continue
            } catch {
                log("relay: \(error)")
                stateChanged(.failed("Can't reach the relay: \(error)"))
            }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, Self.maxBackoff)
        }
    }

    /// One connection, until it drops.
    private func serve(_ credentials: RemoteScreenHostCredentials) async throws {
        let client = SocketIOClient(serverURL: credentials.serverURL, path: "/v1/updates",
                                    auth: ["token": .string(credentials.token), "clientType": "user-scoped", "clientPurpose": "screen-host"])
        let service = service
        let computer = computer
        let log = log
        let machineId = credentials.machineId
        let cipher = credentials.cipher
        await client.setRequestHandler { name, args in
            guard name == "rpc-request", let payload = args.first, let full = payload["method"]?.stringValue else { return nil }
            let screen = RemoteScreenRPC.parse(method: full)
            guard (screen?.machineId ?? ComputerControlRPC.machineId(of: full)) == machineId else { return nil }
            do {
                let params: JSONValue
                if let sealed = payload["params"]?.stringValue {
                    params = try cipher.decryptBase64(sealed)
                } else {
                    params = [:]
                }
                let result = if let screen { await service.handle(screen.method, params: params) } else { await computer.handle(params) }
                return .string(try cipher.encryptBase64(result))
            } catch {
                log("couldn't open a \(screen?.method.rawValue ?? "computer") request: \(error)")
                return try? .string(cipher.encryptBase64(RemoteScreenRPC.failure(RemoteScreenError(.invalidRequest, "The request couldn't be opened."))))
            }
        }
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let methods = RemoteScreenRPC.registrations(machineId: machineId) + [ComputerControlRPC.registration(machineId: machineId)]
        let replies = Task { () -> (registered: Int, failures: [String]) in
            var failures: [String] = []
            var registered = 0
            for await event in client.events {
                guard case .event(let name, let args) = event else { break }
                if name == "rpc-registered" { registered += 1 }
                if name == "rpc-error" { failures.append(args.first.map { String(describing: $0) } ?? "rpc-error") }
                if registered + failures.count == methods.count { break }
            }
            return (registered, failures)
        }
        for method in methods {
            try await client.emit("rpc-register", ["method": .string(method)])
        }
        let outcome = try await withThrowingTaskGroup(of: (registered: Int, failures: [String]).self) { group in
            group.addTask { await replies.value }
            group.addTask {
                try await Task.sleep(for: Self.registrationTimeout)
                throw RegistrationTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? (0, [])
        }
        guard outcome.failures.isEmpty, outcome.registered == methods.count else {
            throw RegistrationFailed(detail: outcome.failures.isEmpty ? "connection closed" : outcome.failures.joined(separator: "; "))
        }
        log("registered on the relay as \(credentials)")
        stateChanged(.registered)

        for await event in client.events {
            if case .disconnected(let reason) = event {
                log("relay connection dropped: \(reason)")
                break
            }
        }
        stateChanged(.connecting)
    }

    struct RegistrationTimeout: Error, CustomStringConvertible {
        var description: String { "the relay didn't confirm the registration in time" }
    }

    struct RegistrationFailed: Error, CustomStringConvertible {
        let detail: String
        var description: String { "the relay refused the registration: \(detail)" }
    }
}
