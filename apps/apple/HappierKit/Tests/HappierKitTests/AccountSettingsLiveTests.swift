import Foundation
import Testing
@testable import HappierKit

/// Settings changed on another device (here, the conversation the watch talks to) show on a screen
/// that stays in front: the relay says each change, and nobody opens the app again to see it.
@MainActor @Suite(.serialized)
struct AccountSettingsLiveTests {
    private static func change(to sessionId: String, version: Int) -> JSONValue {
        ["t": "update-account", "id": "account", "settingsV2": ["version": .number(Double(version)), "content": SettingsRelay.content(sessionId)]]
    }

    @Test func aChangeOnAnotherDeviceShowsAtOnce() async throws {
        let relay = SettingsRelay(walkie: "s1")
        let store = try relay.store()
        await store.refreshAccountSettings()
        #expect(store.accountSettings?.walkieSessionId == "s1")

        await store.handleUpdate(Self.change(to: "s2", version: 6))
        #expect(store.accountSettings?.walkieSessionId == "s2")
        #expect(relay.reads == 1, "what changed came with the notice")

        // Late, from before: what's shown stays.
        await store.handleUpdate(Self.change(to: "s1", version: 5))
        #expect(store.accountSettings?.walkieSessionId == "s2")
        // About the account, not its settings.
        await store.handleUpdate(["t": "update-account", "id": "account", "firstName": "M"])
        #expect(store.accountSettings?.walkieSessionId == "s2")
    }

    /// An older app writes them the old way, and the notice brings them in the old shape.
    @Test func aChangeInAShapeItCannotReadIsReadAgain() async throws {
        let relay = SettingsRelay(walkie: "s1")
        let store = try relay.store()
        await store.refreshAccountSettings()
        relay.write("s3", version: 6)
        await store.handleUpdate(["t": "update-account", "id": "account", "settings": ["value": "sealed", "version": 6]])
        #expect(store.accountSettings?.walkieSessionId == "s3")
    }

    /// The crown goes past a conversation and stays on the next: the notice of the first, arriving
    /// while the second is being saved, would send the watch's card back to it.
    @Test func aNoticeDuringAChangeOfItsOwnDoesNotUndoIt() async throws {
        let relay = SettingsRelay(walkie: "s1")
        let store = try relay.store()
        await store.refreshAccountSettings()
        relay.onWrite = { await store.handleUpdate(Self.change(to: "s2", version: 6)) ; return store.accountSettings?.walkieSessionId }
        #expect(await store.setWalkieSession("s3"))
        #expect(relay.shownWhileWriting == "s3")
        #expect(store.accountSettings?.walkieSessionId == "s3")
        #expect(relay.reads == 1, "its own change, told back to it, isn't news")
    }

    /// Another device's change that came in meanwhile isn't lost: it's read once this one is saved.
    @Test func aNewerNoticeDuringAChangeOfItsOwnIsReadAfter() async throws {
        let relay = SettingsRelay(walkie: "s1")
        let store = try relay.store()
        await store.refreshAccountSettings()
        relay.onWrite = {
            await store.handleUpdate(Self.change(to: "s4", version: 7))
            return store.accountSettings?.walkieSessionId
        }
        relay.afterWrite = { relay.write("s4", version: 7) }
        _ = await store.setWalkieSession("s3")
        #expect(relay.shownWhileWriting == "s3")
        #expect(store.accountSettings?.walkieSessionId == "s4")
    }
}

/// The relay's copy of the account settings, unencrypted.
private final class SettingsRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var walkie: String
    private var version = 5
    private var readCount = 0
    private var shown: String?
    /// What happens on the device while its own change is on its way, and what it shows then.
    var onWrite: (@MainActor @Sendable () async -> String?)?
    var afterWrite: (@Sendable () -> Void)?

    init(walkie: String) { self.walkie = walkie }

    var reads: Int { lock.withLock { readCount } }
    var shownWhileWriting: String? { lock.withLock { shown } }
    func write(_ sessionId: String, version: Int) { lock.withLock { walkie = sessionId; self.version = version } }

    static func content(_ sessionId: String) -> JSONValue { ["t": "plain", "v": ["nativeWalkieSessionV1": .string(sessionId)]] }

    @MainActor func store() throws -> HappierStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsURLProtocol.self]
        SettingsURLProtocol.relay = self
        let server = URL(string: "https://relay.invalid")!
        let store = HappierStore(server: server)
        store.installForTesting(api: HappierAPI(server: server, token: "t", session: URLSession(configuration: configuration)),
                                keys: try AccountKeys(masterSecret: Data(0..<32)),
                                snapshotDirectory: FileManager.default.temporaryDirectory.appending(path: "settings-\(UUID().uuidString)")) { _, _ in [] }
        return store
    }

    func respond(_ request: URLRequest, body: JSONValue?) async -> (Int, JSONValue) {
        guard request.url?.path == "/v2/account/settings" else { return (404, ["error": "not found"]) }
        if request.httpMethod == "GET" {
            return lock.withLock { readCount += 1; return (200, ["content": Self.content(walkie), "version": .number(Double(version))]) }
        }
        if let onWrite {
            let now = await onWrite()
            lock.withLock { shown = now }
        }
        let saved: JSONValue = lock.withLock {
            walkie = body?["content"]?["v"]?["nativeWalkieSessionV1"]?.stringValue ?? walkie
            version += 1
            return .number(Double(version))
        }
        afterWrite?()
        return (200, ["success": true, "version": saved])
    }
}

private final class SettingsURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var relay: SettingsRelay?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let body = try? JSONDecoder().decode(JSONValue.self, from: data), request = request
        // Answered from the task, once: nothing else touches the request meanwhile.
        nonisolated(unsafe) let this = self
        Task { @Sendable in
            let (status, json) = await Self.relay?.respond(request, body: body) ?? (500, ["error": "no relay"])
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            this.client?.urlProtocol(this, didReceive: response, cacheStoragePolicy: .notAllowed)
            this.client?.urlProtocol(this, didLoad: (try? json.encoded()) ?? Data("{}".utf8))
            this.client?.urlProtocolDidFinishLoading(this)
        }
    }
}
