import HappierKit
import os
import SwiftUI

/// What the transcribing Mac heard lately, from every device (`OidoLiveFeed`), read through the
/// daemon while someone looks: every 2 s while the Oído panel or picker shows, every 30 s while a
/// conversation is open (to know whether it listens). Also the sessions that listen to a device:
/// written to that Mac, whose `oido` server sends them what the device hears.
@MainActor
@Observable
final class OidoLive {
    private static let log = Logger(subsystem: "dev.happier.apple", category: "oido")

    private(set) var feed: OidoLiveFeed?
    private(set) var error: String?
    /// Written from here and not in the server's feed yet (it reads the bindings every few seconds).
    private var written: [String: (binding: OidoSessionBinding, at: Date)] = [:]

    private let store: HappierStore
    /// Where to read and write: Oído's transcribing Mac and inbox folder.
    @ObservationIgnored weak var controller: OidoController?
    @ObservationIgnored private var fastFollowers = 0
    @ObservationIgnored private var slowFollowers = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var reading = false

    init(store: HappierStore) {
        self.store = store
    }

    /// Keeps the feed fresh for as long as the calling task runs (a view's `.task`).
    func follow(fast: Bool) async {
        if fast { fastFollowers += 1 } else { slowFollowers += 1 }
        if loop == nil {
            loop = Task { [weak self] in await self?.run() }
        } else if fast {
            await refresh()
        }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        if fast { fastFollowers -= 1 } else { slowFollowers -= 1 }
    }

    private func run() async {
        while fastFollowers + slowFollowers > 0 {
            await refresh()
            let interval: TimeInterval = fastFollowers > 0 ? 2 : 30
            let until = Date().addingTimeInterval(interval)
            // In steps, so a panel opening meanwhile doesn't wait out a slow interval.
            while Date() < until, fastFollowers + slowFollowers > 0, interval == 2 || fastFollowers == 0 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        loop = nil
    }

    func refresh() async {
        let inbox = controller?.remoteDirectory ?? OidoController.defaultRemoteDirectory
        guard let machineId = controller?.machineId else {
            set(error: String(localized: "Choose the Mac that transcribes in Oído Settings."))
            return
        }
        guard !reading else { return }
        reading = true
        defer { reading = false }
        do {
            let answer = try await store.machineRPC(machineId, method: "readFile",
                                                    params: ["path": .string(OidoPaths(inbox: inbox).feed)],
                                                    timeout: .seconds(15))
            let next = try OidoLiveFeed(readFileAnswer: answer)
            if next != feed { feed = next }
            set(error: nil)
            settleWritten()
        } catch let unavailable as OidoLiveFeed.Unavailable {
            let missing = unavailable.message.localizedCaseInsensitiveContains("ENOENT")
                || unavailable.message.localizedCaseInsensitiveContains("no such file")
            set(error: missing ? String(localized: "That Mac's oido doesn't share a live transcript yet. Update it and it shows up here.")
                : unavailable.message)
        } catch {
            Self.log.error("oido live feed: \(String(describing: error), privacy: .public)")
            set(error: error.localizedDescription)
        }
    }

    private func set(error: String?) {
        if self.error != error { self.error = error }
    }

    // MARK: Sessions that listen

    /// The device whose speech this session gets, if it listens to one.
    func listeningDevice(for sessionId: String) -> String? {
        if let written = written[sessionId] { return written.binding.active ? written.binding.deviceId : nil }
        return feed?.binding(for: sessionId)?.deviceId
    }

    /// How sending to this session is going, as the server reports it.
    func binding(for sessionId: String) -> OidoLiveFeed.Binding? {
        guard written[sessionId] == nil else { return nil }
        return feed?.binding(for: sessionId)
    }

    func listen(sessionId: String, to deviceId: String, title: String?) async throws {
        try await write(OidoSessionBinding(sessionId: sessionId, deviceId: deviceId, active: true, since: Date(), title: title))
    }

    func stopListening(sessionId: String) async throws {
        guard let deviceId = listeningDevice(for: sessionId) else { return }
        try await write(OidoSessionBinding(sessionId: sessionId, deviceId: deviceId, active: false, since: Date()))
    }

    private func write(_ binding: OidoSessionBinding) async throws {
        let inbox = controller?.remoteDirectory ?? OidoController.defaultRemoteDirectory
        guard let machineId = controller?.machineId else { throw OidoLiveFeed.Unavailable(message: String(localized: "Choose the Mac that transcribes in Oído Settings.")) }
        let data = try binding.encoded()
        let transport = OidoRelayTransport { [store] method, params in
            try await store.machineRPC(machineId, method: method, params: params)
        }
        try await transport.put(data, at: OidoPaths(inbox: inbox).binding(sessionId: binding.sessionId), sha256: OidoHash.sha256(data))
        written[binding.sessionId] = (binding, Date())
        Task { await refresh() }
    }

    /// What the server's feed already shows (or two minutes without it) no longer needs the local copy.
    private func settleWritten() {
        guard !written.isEmpty else { return }
        for (sessionId, entry) in written {
            let server = feed?.bindings.first { $0.sessionId == sessionId }
            let shown = server.map { $0.active == entry.binding.active && $0.deviceId == entry.binding.deviceId } ?? !entry.binding.active
            if shown || Date().timeIntervalSince(entry.at) > 120 { written[sessionId] = nil }
        }
    }
}

/// How Oído names a device: its transcripts' `device_id`, written the way people say it.
enum OidoDeviceName {
    static func display(_ deviceId: String) -> String {
        let known = ["ipad": "iPad", "iphone": "iPhone", "mac": "Mac", "macbook": "MacBook", "imac": "iMac", "mini": "mini", "pro": "Pro", "air": "Air"]
        let words = deviceId.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." }).map(String.init)
        guard !words.isEmpty else { return deviceId }
        return words.enumerated().map { index, word in
            if let name = known[word] { return name }
            return index == 0 ? word.prefix(1).uppercased() + word.dropFirst() : word
        }.joined(separator: " ")
    }
}
