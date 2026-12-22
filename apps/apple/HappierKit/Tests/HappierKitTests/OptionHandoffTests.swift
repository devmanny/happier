import Foundation
import Testing
@testable import HappierKit

/// A reply suggestion taken elsewhere from its long press: to a subagent of the session
/// (`execution.run.start`) or to a new session nested under it. Neither sees the conversation, so
/// each starts from the option with the reply that offered it.
@MainActor @Suite(.serialized)
struct OptionHandoffTests {
    static let reply = """
    Two ways to fix the login:

    - refresh the token
    - rewrite the store

    <options>
    <option>Patch the token refresh</option>
    <option>Rewrite the session store</option>
    </options>
    """

    @Test func theHandoffStartsWithTheOptionAndQuotesTheReplyWithoutItsOptions() {
        let prompt = OptionHandoff.prompt(option: "Patch the token refresh", reply: Self.reply, sessionTitle: "Login")
        #expect(prompt.hasPrefix("Patch the token refresh\n\n"))
        #expect(prompt.contains("“Login”"))
        #expect(prompt.contains("> Two ways to fix the login:\n>\n> - refresh the token"))
        #expect(!prompt.contains("<option"))
        #expect(!prompt.contains("Rewrite the session store"))
    }

    @Test func aReplyThatIsOnlyOptionsHandsOffJustTheOption() {
        let reply = "<options>\n<option>Sí</option>\n<option>No</option>\n</options>"
        #expect(OptionHandoff.prompt(option: "Sí", reply: reply, sessionTitle: "X") == "Sí")
    }

    @Test func aSubagentRunsTheOptionOnTheSessionsAgentWithoutMorePermissionThanIt() async throws {
        let relay = HandoffRelay(metadata: ["permissionMode": "acceptEdits", "modelOverrideV1": ["v": 1, "modelId": "opus"]])
        let store = try relay.store()

        let started = await store.delegateOption("Patch the token refresh", reply: Self.reply, in: "p")

        #expect(started)
        #expect(store.lastError == nil)
        let params = try #require(relay.params(of: "p:execution.run.start"))
        #expect(params["intent"] == "delegate")
        #expect(params["backendTarget"] == ["kind": "builtInAgent", "agentId": "claude"])
        #expect(params["instructions"]?.stringValue == OptionHandoff.prompt(option: "Patch the token refresh", reply: Self.reply, sessionTitle: "Login"))
        // The session accepts edits on its own: the subagent may write in the folder, no more.
        #expect(params["permissionMode"] == "workspace_write")
        #expect(params["modelId"] == "opus")
        #expect(params["retentionPolicy"] == "ephemeral")
        #expect(params["runClass"] == "bounded")
        #expect(params["ioMode"] == "request_response")
        // Subagents & Tasks lists it by the option.
        #expect(params["display"]?["title"] == "Patch the token refresh")
        // One key per tap, so the runtime folds a resent start into the same run.
        #expect(params["startRequestId"]?.stringValue?.isEmpty == false)
        // The panel has it right away.
        #expect(store.delegatedRuns["p"]?.map(\.id) == ["r1"])
    }

    @Test func aSubagentThatDidntStartSaysWhy() async throws {
        let relay = HandoffRelay(runStart: ["ok": false, "error": "Execution runs are off", "errorCode": "execution_runs_disabled"])
        let store = try relay.store()

        let started = await store.delegateOption("Patch the token refresh", reply: Self.reply, in: "p")

        #expect(!started)
        #expect(store.lastError?.contains("Execution runs are off") == true)
    }

    @Test func aReadOnlySessionsSubagentOnlyReads() throws {
        let session = try HandoffRelay.session(["permissionMode": "plan"])
        let params = try #require(OptionHandoff.runStart(option: "Look", instructions: "Look", session: session, requestId: "k"))
        #expect(params["permissionMode"] == "read_only")
        // Without a model of its own the agent's default is used.
        #expect(params["modelId"] == nil)
    }

    @Test func aNewSessionStartsLikeThisOne() throws {
        let session = try HandoffRelay.session([
            "permissionMode": "bypassPermissions",
            "modelOverrideV1": ["v": 1, "modelId": "opus"],
            "sessionConfigOptionOverridesV1": ["v": 1, "updatedAt": 1, "overrides": ["reasoning_effort": ["updatedAt": 1, "value": "max"]]],
            "agentIdentityV1": ["v": 1, "id": "a-tomas", "name": "Tomás"],
        ])
        let plan = try #require(OptionHandoff.NewSession(like: session))
        #expect(plan == OptionHandoff.NewSession(machineId: "m1", directory: "/work", agentId: "claude", permissionMode: .yolo,
                                                 modelId: "opus", effort: "max", agentProfileId: "a-tomas"))
    }

    @Test func aSessionWithoutAFolderOnAMachineCantStartAnother() throws {
        #expect(OptionHandoff.NewSession(like: try HandoffRelay.session(["path": .null])) == nil)
    }
}

private final class HandoffRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let metadata: [String: JSONValue]
    private let runStart: JSONValue
    private var calls: [(method: String, params: JSONValue)] = []

    init(metadata: [String: JSONValue] = [:],
         runStart: JSONValue = ["ok": true, "result": ["runId": "r1", "callId": "c1", "sidechainId": "s1"]]) {
        self.metadata = metadata
        self.runStart = runStart
    }

    static func session(_ extra: [String: JSONValue]) throws -> Session {
        var metadata: [String: JSONValue] = ["machineId": "m1", "path": "/work", "flavor": "claude", "name": "Login"]
        metadata.merge(extra) { $1 }
        let encoded = String(decoding: try JSONValue.object(metadata).encoded(), as: UTF8.self)
        return try Session(row: ["id": "p", "seq": 4, "encryptionMode": "plain", "active": true, "metadata": .string(encoded)], keys: nil)
    }

    func params(of method: String) -> JSONValue? { lock.withLock { calls.first { $0.method == method }?.params } }

    @MainActor func store() throws -> HappierStore {
        let api = HappierAPI(server: URL(string: "https://relay.invalid")!, token: "t")
        let store = HappierStore(server: URL(string: "https://relay.invalid")!)
        store.installForTesting(api: api, keys: try AccountKeys(masterSecret: Data(0..<32)),
                                snapshotDirectory: FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID().uuidString)")) { [self] _, payload in
            ack(payload)
        }
        store.sessions["p"] = try Self.session(metadata)
        return store
    }

    private func ack(_ payload: JSONValue) -> [JSONValue] {
        let method = payload["method"]?.stringValue ?? ""
        lock.withLock { calls.append((method, payload["params"] ?? .null)) }
        switch method {
        case "p:execution.run.start":
            return [runStart]
        case "p:execution.run.list":
            return [["ok": true, "result": ["runs": [[
                "runId": "r1", "status": "running", "startedAtMs": 1_790_000_000_000, "intent": "delegate",
                "backendTarget": ["kind": "builtInAgent", "agentId": "claude"], "display": ["title": "Patch the token refresh"],
            ]]]]]
        default:
            return [["ok": false, "error": "unexpected"]]
        }
    }
}
