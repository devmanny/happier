import Foundation
import Testing
@testable import HappierKit

/// Moving a session to another machine (`session.handoff`): what the app asks the daemon for, how it
/// follows the move there, and what it says when it ends.
@MainActor @Suite(.serialized)
struct SessionMoveTests {
    // MARK: What can move

    private static func session(_ metadata: String, active: Bool = true) throws -> Session {
        try Session(row: ["id": "s1", "seq": 3, "encryptionMode": "plain", "metadata": .string(metadata), "active": .bool(active)], keys: nil)
    }

    @Test func onlyAgentsWhoseConversationTravelsCanMove() throws {
        #expect(SessionMove.canMove(try Self.session(#"{"machineId":"m1","path":"/work","flavor":"claude","claudeSessionId":"t"}"#)))
        #expect(SessionMove.canMove(try Self.session(#"{"machineId":"m1","path":"/work","flavor":"opencode","opencodeSessionId":"t"}"#)))
        // Kimi's conversation can't be handed over, and Claude has none before its first turn.
        #expect(!SessionMove.canMove(try Self.session(#"{"machineId":"m1","path":"/work","flavor":"kimi","kimiSessionId":"t"}"#)))
        #expect(!SessionMove.canMove(try Self.session(#"{"machineId":"m1","path":"/work","flavor":"claude"}"#)))
        #expect(!SessionMove.canMove(try Self.session(#"{"path":"/work","flavor":"claude","claudeSessionId":"t"}"#)))
    }

    /// The daemon refuses to copy these (`workspaceTransferSourcePathSafety.ts`).
    @Test func theHomeFolderAndTheDiskAreNeverCopied() {
        #expect(SessionMove.canCopyFiles(from: "/Users/manny/Projects/radar", home: "/Users/manny"))
        #expect(!SessionMove.canCopyFiles(from: "/Users/manny", home: "/Users/manny"))
        #expect(!SessionMove.canCopyFiles(from: "/Users/manny/", home: "/Users/manny"))
        #expect(!SessionMove.canCopyFiles(from: "~", home: nil))
        #expect(!SessionMove.canCopyFiles(from: "/", home: "/Users/manny"))
        #expect(!SessionMove.canCopyFiles(from: nil, home: "/Users/manny"))
    }

    @Test func aWorktreeIsToldApartFromItsProjectAndFromAPlainFolder() {
        let folder = RemoteEntry(name: ".git", path: "/p/.git", isDirectory: true)
        let file = RemoteEntry(name: ".git", path: "/p/.git", isDirectory: false)
        #expect(SessionMove.projectKind(describe: ["success": true, "isRepo": true], entries: [folder]) == .git)
        #expect(SessionMove.projectKind(describe: ["success": true, "isRepo": true], entries: [file]) == .worktree)
        #expect(SessionMove.projectKind(describe: ["success": true, "isRepo": false], entries: []) == .plain)
        #expect(SessionMove.projectKind(describe: ["success": false, "error": "x"], entries: [folder]) == nil)
    }

    @Test func aFolderKeepsItsPlaceUnderTheOtherMachinesHome() {
        #expect(SessionMove.path("/Users/manny/Projects/radar", from: "/Users/manny", to: "/home/m") == "/home/m/Projects/radar")
        #expect(SessionMove.path("/Users/manny", from: "/Users/manny", to: "/home/m") == "/home/m")
        // Another user's folder that only starts the same.
        #expect(SessionMove.path("/Users/manny2/x", from: "/Users/manny", to: "/home/m") == "/Users/manny2/x")
        #expect(SessionMove.path("/opt/x", from: "/Users/manny", to: nil) == "/opt/x")
    }

    @Test func movingIsOfferedOnlyWhereTheRelayTurnsItOn() {
        #expect(SessionMove.enabled(features: ["features": ["sessions": ["enabled": true, "handoff": ["enabled": true]]]]))
        #expect(!SessionMove.enabled(features: ["features": ["sessions": ["enabled": true, "handoff": ["enabled": false]]]]))
        #expect(!SessionMove.enabled(features: ["features": ["sessions": ["enabled": true]]]))
        #expect(!SessionMove.enabled(features: [:]))
    }

    // MARK: How far it is

    @Test func eachStageReadsAsAStepTheUserKnows() {
        let phase = { (phase: String) in SessionMove.step(of: ["progress": ["kind": "phase", "phase": .string(phase), "label": "x"]]) }
        #expect(phase("workspace_scan_source") == .preparing)
        #expect(phase("workspace_apply") == .copyingFiles(nil))
        #expect(phase("workspace_import_session") == .copyingConversation(nil))
        #expect(phase("resuming_target") == .starting)
        #expect(phase("cleaning_source") == .finishing)
        // One from a newer daemon leaves the last step showing.
        #expect(phase("something_new") == nil)
        let measured = { (label: String) in
            SessionMove.step(of: ["progress": ["kind": "determinate", "current": 1, "total": 4, "label": .string(label)]])
        }
        #expect(measured("Transferring workspace · src/a.ts") == .copyingFiles(0.25))
        // Still on the machine it is leaving; the files are read right after, without a word.
        #expect(measured("Packaging session state") == .preparing)
        #expect(measured("Transferring session data") == .copyingConversation(0.25))
    }

    // MARK: Moving

    @Test func asksTheMachineTheSessionIsOnAndFollowsTheMoveToItsEnd() async throws {
        let relay = MovingRelay(script: [
            .running(["kind": "phase", "phase": "workspace_scan_source", "label": "Scanning source workspace"]),
            .running(["kind": "determinate", "current": 25, "total": 100, "label": "Transferring workspace · a.txt"]),
            .succeeded,
        ])
        let store = try relay.store()
        let moved = await store.moveSession("s1", .init(machineId: "m2", copiesFiles: true, includesEnvFiles: true))

        #expect(moved)
        #expect(store.lastError == nil)
        #expect(store.sessionMoves.isEmpty)
        #expect(store.sessions["s1"]?.machineId == "m2")
        let request = try #require(relay.startRequest)
        #expect(request["sessionId"] == "s1" && request["sourceMachineId"] == "m1" && request["targetMachineId"] == "m2")
        #expect(request["sessionStorageMode"] == "persisted" && request["targetSessionStorageMode"] == "persisted")
        #expect(request["preferredTransportStrategies"] == ["direct_peer", "server_routed_stream"])
        // The same folder: the daemon works out where it is there.
        #expect(request["targetPath"] == nil)
        // A copy never touches a folder that is already there.
        #expect(request["workspaceTransfer"] == [
            "enabled": true, "strategy": "transfer_snapshot", "conflictPolicy": "create_sibling_copy",
            "includeIgnoredMode": "include_selected", "ignoredIncludeGlobs": [".env*", "*/.env*"],
        ])
    }

    @Test func movingWithoutTheFilesAsksForNoCopy() async throws {
        let relay = MovingRelay(script: [.succeeded])
        let store = try relay.store()
        #expect(await store.moveSession("s1", .init(machineId: "m2", folder: "/Users/manny/radar", copiesFiles: false, includesEnvFiles: true)))
        #expect(relay.startRequest?["workspaceTransfer"] == nil)
        #expect(relay.startRequest?["targetPath"] == "/Users/manny/radar")
    }

    @Test func saysHowFarItIsWhileItMoves() async throws {
        let relay = MovingRelay(script: [
            .running(["kind": "determinate", "current": 25, "total": 100, "label": "Transferring workspace · a.txt"]),
        ], endsWhenTold: true)
        let store = try relay.store()
        let move = Task { await store.moveSession("s1", .init(machineId: "m2", copiesFiles: true)) }
        try await until { store.sessionMoves["s1"]?.step == .copyingFiles(0.25) }
        #expect(store.sessionMoves["s1"]?.machineId == "m2")
        #expect(store.sessionMoves["s1"]?.canCancel == true)

        // A message now would wake the session on the machine it is leaving: it stays in the box.
        #expect(await store.send("sigue", to: "s1") == false)
        #expect(store.draftSeeds["s1"] == "sigue")
        #expect(store.lastError != nil)

        relay.finish(.succeeded)
        #expect(await move.value)
    }

    @Test func aMoveThatFailsSaysWhyAndLeavesTheSessionWhereItWas() async throws {
        let relay = MovingRelay(script: [.failed("Target workspace diverged since last baseline (5 paths)")])
        let store = try relay.store()
        #expect(await store.moveSession("s1", .init(machineId: "m2", copiesFiles: true)) == false)
        #expect(store.lastError?.contains("Target workspace diverged since last baseline (5 paths)") == true)
        #expect(store.sessions["s1"]?.machineId == "m1")
        #expect(store.sessionMoves.isEmpty)
    }

    @Test func aDaemonThatRefusesTheMoveSaysWhy() async throws {
        let relay = MovingRelay(script: [], admission: ["ok": false, "errorCode": "handoff_failed", "error": "Target daemon does not support safe atomic session handoff v2"])
        let store = try relay.store()
        #expect(await store.moveSession("s1", .init(machineId: "m2", copiesFiles: false)) == false)
        #expect(store.lastError?.contains("Target daemon does not support") == true)
        #expect(store.sessionMoves.isEmpty)
    }

    /// The iPhone loses the relay when it is locked: the start's answer never comes and the next
    /// looks fail, but the machines go on by themselves.
    @Test func losingTheConnectionDoesNotLoseTheMove() async throws {
        let relay = MovingRelay(script: [
            .running(["kind": "phase", "phase": "resuming_target", "label": "Resuming target session"]), .offline, .offline, .succeeded,
        ], losesStartAnswer: true)
        let store = try relay.store()
        #expect(await store.moveSession("s1", .init(machineId: "m2", copiesFiles: false)))
        #expect(store.lastError == nil)
        #expect(store.sessions["s1"]?.machineId == "m2")
        #expect(relay.starts == 1, "a move must never be asked for twice")
    }

    @Test func cancellingAsksTheDaemonAndIsNotAnError() async throws {
        let relay = MovingRelay(script: [
            .running(["kind": "phase", "phase": "workspace_scan_source", "label": "Scanning source workspace"]),
        ], endsWhenTold: true)
        let store = try relay.store()
        let move = Task { await store.moveSession("s1", .init(machineId: "m2", copiesFiles: true)) }
        try await until { store.sessionMoves["s1"]?.canCancel == true }
        await store.cancelMove("s1")
        #expect(relay.cancelled == ["op1"])
        #expect(await move.value == false)
        #expect(store.lastError == nil)
        #expect(store.sessions["s1"]?.machineId == "m1")
    }

    /// The daemon restarted: it no longer knows the operation. Where the session is now says the rest.
    @Test func aForgottenMoveIsJudgedByWhereTheSessionEndedUp() async throws {
        let arrived = MovingRelay(script: [.running(["kind": "phase", "phase": "cleaning_source", "label": "x"]), .forgotten], landsAnyway: true)
        #expect(try await arrived.store().moveSession("s1", .init(machineId: "m2", copiesFiles: false)))

        let lost = MovingRelay(script: [.running(["kind": "phase", "phase": "preparing_target", "label": "x"]), .forgotten])
        let store = try lost.store()
        #expect(await store.moveSession("s1", .init(machineId: "m2", copiesFiles: false)) == false)
        #expect(store.lastError != nil)
    }

    /// The session's shell was opened on the machine it left.
    @Test func theTerminalOfAMovedSessionOpensOnItsNewMachine() async throws {
        let relay = MovingRelay(script: [.succeeded])
        let store = try relay.store()
        let before = try #require(store.terminal(at: .session("s1")))
        #expect(await store.moveSession("s1", .init(machineId: "m2", copiesFiles: false)))
        #expect(store.terminal(at: .session("s1")) !== before)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "timed out")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A relay with one Claude session on `m1`, whose daemon moves it to `m2` following a script.
private final class MovingRelay: @unchecked Sendable {
    enum Look {
        case running(JSONValue), succeeded, failed(String), cancelled, forgotten, offline
    }

    private let lock = NSLock()
    private let admission: JSONValue
    private let losesStartAnswer: Bool
    private let landsAnyway: Bool
    private let endsWhenTold: Bool
    private var script: [Look]
    private var machineId = "m1"
    private var request: JSONValue?
    private var startCount = 0
    private var cancelRequests: [String] = []

    init(script: [Look], admission: JSONValue = ["handoffId": "h1", "status": ["handoffId": "h1", "status": "pending"]],
         losesStartAnswer: Bool = false, landsAnyway: Bool = false, endsWhenTold: Bool = false) {
        self.script = script
        self.admission = admission
        self.losesStartAnswer = losesStartAnswer
        self.landsAnyway = landsAnyway
        self.endsWhenTold = endsWhenTold
    }

    var startRequest: JSONValue? { lock.withLock { request } }
    var starts: Int { lock.withLock { startCount } }
    var cancelled: [String] { lock.withLock { cancelRequests } }
    func finish(_ look: Look) { lock.withLock { script = [look] } }

    @MainActor func store() throws -> HappierStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MovingURLProtocol.self]
        MovingURLProtocol.relay = self
        let api = HappierAPI(server: URL(string: "https://relay.invalid")!, token: "t", session: URLSession(configuration: configuration))
        let store = HappierStore(server: URL(string: "https://relay.invalid")!)
        store.movePollInterval = .milliseconds(5)
        store.installForTesting(api: api, keys: try AccountKeys(masterSecret: Data(0..<32)),
                                snapshotDirectory: FileManager.default.temporaryDirectory.appending(path: "moving-\(UUID().uuidString)")) { [self] _, payload in
            try socketAck(payload)
        }
        store.sessions["s1"] = try Session(row: sessionRow(), keys: nil)
        return store
    }

    private func sessionRow() -> JSONValue {
        lock.withLock {
            let metadata = #"{"machineId":"\#(machineId)","path":"/Users/manny/Projects/radar","homeDir":"/Users/manny","flavor":"claude","claudeSessionId":"thread"}"#
            return ["id": "s1", "seq": 3, "createdAt": 1, "updatedAt": 2, "encryptionMode": "plain", "metadata": .string(metadata),
                    "metadataVersion": machineId == "m1" ? 1 : 2, "active": true, "activeAt": .number(Date.now.timeIntervalSince1970 * 1000)]
        }
    }

    private func operation(_ look: Look) -> JSONValue {
        var snapshot: [String: JSONValue] = ["version": 1, "operationId": "op1", "requestId": request?["requestId"] ?? .null,
                                             "actionId": "session.handoff", "state": "running", "cancellation": "supported"]
        switch look {
        case .running(let progress): snapshot["progress"] = progress
        case .succeeded:
            machineId = "m2"
            snapshot["state"] = "succeeded"
            snapshot["result"] = ["handoffId": "h1"]
        case .failed(let message):
            snapshot["state"] = "failed"
            snapshot["error"] = ["errorCode": "awaiting_recovery", "error": .string(message)]
        case .cancelled: snapshot["state"] = "cancelled"
        case .forgotten, .offline: break
        }
        return .object(snapshot)
    }

    private func socketAck(_ payload: JSONValue) throws -> [JSONValue] {
        try lock.withLock {
            let method = payload["method"]?.stringValue ?? ""
            switch method {
            case "m1:daemon.sessionHandoff.start":
                startCount += 1
                request = payload["params"]
                if losesStartAnswer { throw URLError(.networkConnectionLost) }
                return [["ok": true, "result": admission]]
            case "m1:actionOperation.list.v1", "m1:actionOperation.get.v1":
                let listing = method.hasSuffix("list.v1")
                guard request != nil, let look = script.first else {
                    return [["ok": true, "result": listing ? ["items": [], "nextCursor": .null] : ["kind": "not_found"]]]
                }
                if script.count > 1 || !endsWhenTold && !isEnd(look) { script.removeFirst() }
                if case .offline = look { throw URLError(.notConnectedToInternet) }
                if case .forgotten = look {
                    if landsAnyway { machineId = "m2" }
                    return [["ok": true, "result": listing ? ["items": [], "nextCursor": .null] : ["kind": "not_found"]]]
                }
                let operation = operation(look)
                return [["ok": true, "result": listing ? ["items": [operation], "nextCursor": .null] : ["kind": "found", "operation": operation]]]
            case "m1:actionOperation.cancel.v1":
                cancelRequests.append(payload["params"]?["operationId"]?.stringValue ?? "")
                script = [.cancelled]
                return [["ok": true, "result": ["kind": "requested"]]]
            default:
                return [["ok": false, "error": "unexpected"]]
            }
        }
    }

    private func isEnd(_ look: Look) -> Bool {
        switch look {
        case .running, .offline: false
        default: true
        }
    }

    func respond(_ request: URLRequest) -> (Int, JSONValue) {
        switch (request.httpMethod ?? "GET", request.url?.path ?? "") {
        case ("GET", "/v1/machines/m1"), ("GET", "/v1/machines/m2"):
            let plain = Data(#"{"t":"plain"}"#.utf8).base64EncodedString()
            return (200, ["machine": ["id": .string(request.url!.lastPathComponent), "active": true, "dataEncryptionKey": .string(plain)]])
        case ("GET", "/v2/sessions/s1"):
            return (200, ["session": sessionRow()])
        case ("GET", "/v2/sessions"):
            return (200, ["sessions": [sessionRow()], "nextCursor": .null, "hasNext": false])
        default:
            return (404, ["error": "not found"])
        }
    }
}

private final class MovingURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var relay: MovingRelay?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, json) = Self.relay?.respond(request) ?? (500, ["error": "no relay"])
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? json.encoded()) ?? Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
