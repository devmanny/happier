import Foundation

/// Moving a session to another machine, conversation included, under the same session id
/// (`session.handoff`, the official app's "Hand off session"). The machine the session is on
/// coordinates it (`trackedSessionHandoffStart.ts`): the app asks once, under a request id of its
/// own, and then only looks at how that operation is going, so a phone that locks or loses the relay
/// changes nothing.
public enum SessionMove {
    static let startMethod = "daemon.sessionHandoff.start"
    static let listMethod = "actionOperation.list.v1"
    static let getMethod = "actionOperation.get.v1"
    static let cancelMethod = "actionOperation.cancel.v1"

    /// What the user chose.
    public struct Plan: Equatable, Sendable {
        /// The machine it goes to.
        public var machineId: String
        /// The folder to work in there; nil for the one it has now.
        public var folder: String?
        /// Takes the project's files too; otherwise only the conversation moves.
        public var copiesFiles: Bool
        /// With the files, the `.env` ones Git ignores.
        public var includesEnvFiles: Bool

        public init(machineId: String, folder: String? = nil, copiesFiles: Bool, includesEnvFiles: Bool = false) {
            self.machineId = machineId
            self.folder = folder
            self.copiesFiles = copiesFiles
            self.includesEnvFiles = includesEnvFiles
        }
    }

    /// Where a move is, as the daemon tells it.
    public enum Step: Equatable, Sendable {
        case preparing
        /// With how much is done (0...1), once it's known.
        case copyingFiles(Double?)
        case copyingConversation(Double?)
        /// The agent is starting on the other machine.
        case starting
        case finishing
        case cancelling
    }

    /// A move under way.
    public struct Progress: Equatable, Sendable {
        /// Where the session is going, and the machine that coordinates it.
        public let machineId: String
        let sourceMachineId: String
        public internal(set) var step: Step = .preparing
        public internal(set) var canCancel = false
        var operationId: String?
    }

    enum Outcome: Equatable {
        case moved, cancelled
        case failed(String)
        /// The daemon no longer knows the operation (it restarted).
        case forgotten
    }

    /// The agents whose conversation another machine can continue (`handoff.vendorStateTransfer`,
    /// `packages/agents/src/manifest.ts`). Codex is experimental there and isn't offered here.
    static let agents: Set<String> = ["claude", "opencode"]

    /// Whether the session can move at all (`resolveSessionHandoffEligibility.ts`): the user's own,
    /// on a known machine, with an agent that can be handed over and a conversation to hand.
    public static func canMove(_ session: Session) -> Bool {
        session.sharedAccessLevel == nil && session.machineId?.isEmpty == false && session.vendorSessionId != nil
            && session.agentId.map(agents.contains) == true
    }

    /// Whether the folder's files may be copied (`workspaceTransferSourcePathSafety.ts`): never a
    /// whole home folder or disk. The daemon refuses those moves outright.
    public static func canCopyFiles(from path: String?, home: String?) -> Bool {
        guard let path = trimmed(path), path != "~", path != "/" else { return false }
        return path != trimmed(home)
    }

    private static func trimmed(_ path: String?) -> String? {
        guard var path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        while path.count > 1, path.last == "/" { path.removeLast() }
        return path
    }

    /// Whether the relay turns moving on: `features.sessions.handoff`, from `GET /v1/features`;
    /// anything missing is off (`readServerEnabledBit`).
    static func enabled(features response: JSONValue) -> Bool {
        let sessions = response["features"]?["sessions"]
        return sessions?["enabled"]?.boolValue == true && sessions?["handoff"]?["enabled"]?.boolValue == true
    }

    /// What the session's folder is, which decides what copying its files takes along
    /// (`resolveGitWorkspaceTransferEntries.ts`).
    public enum ProjectKind: Equatable, Sendable {
        /// What Git tracks and what is new in it, with its history when it is the project's root.
        case git
        /// A linked worktree: its history lives in another folder, so its files arrive without it.
        case worktree
        /// No Git: everything in it, whatever it is.
        case plain
    }

    /// From `scm.backend.describe` and the folder's own listing.
    static func projectKind(describe: JSONValue, entries: [RemoteEntry]) -> ProjectKind? {
        guard describe["success"]?.boolValue == true, let isRepo = describe["isRepo"]?.boolValue else { return nil }
        guard isRepo else { return .plain }
        return entries.contains { $0.name == ".git" && !$0.isDirectory } ? .worktree : .git
    }

    /// The same folder as the other machine names it: under its own home when it is under this one's
    /// (`sessionHandoffPathNormalization.ts`).
    public static func path(_ path: String, from home: String?, to otherHome: String?) -> String {
        guard let home = trimmed(home), let otherHome = trimmed(otherHome), let path = trimmed(path) else { return path }
        if path == home { return otherHome }
        return path.hasPrefix(home + "/") ? otherHome + path.dropFirst(home.count) : path
    }

    /// `SessionHandoffStartRequestSchema`.
    static func startParams(_ session: Session, from machineId: String, plan: Plan, requestId: String) -> JSONValue {
        // A session that follows the agent's own files keeps doing so there.
        let storage: JSONValue = session.metadata["directSessionV1"]?["v"]?.intValue == 1 ? "direct" : "persisted"
        var params: [String: JSONValue] = [
            "requestId": .string(requestId), "sessionId": .string(session.id),
            "sourceMachineId": .string(machineId), "targetMachineId": .string(plan.machineId),
            "sessionStorageMode": storage, "targetSessionStorageMode": storage,
            "preferredTransportStrategies": ["direct_peer", "server_routed_stream"],
        ]
        if let folder = plan.folder { params["targetPath"] = .string(folder) }
        if plan.copiesFiles {
            params["workspaceTransfer"] = [
                // A folder that is already there is left alone: the copy goes beside it.
                "enabled": true, "strategy": "transfer_snapshot", "conflictPolicy": "create_sibling_copy",
                "includeIgnoredMode": plan.includesEnvFiles ? "include_selected" : "exclude",
                "ignoredIncludeGlobs": plan.includesEnvFiles ? [".env*", "*/.env*"] : [],
            ]
        }
        return .object(params)
    }

    /// Why the daemon didn't take the move, from its answer to the start.
    static func refusal(_ answer: JSONValue) -> String? {
        guard answer["ok"]?.boolValue == false || answer["error"]?.stringValue != nil else { return nil }
        return answer["error"]?.stringValue ?? answer["errorCode"]?.stringValue ?? String(localized: "The machine refused the move.")
    }

    /// The move's own operation in a listing (`ActionOperationListV1Response`).
    static func operation(_ requestId: String, in listing: JSONValue) -> JSONValue? {
        listing["items"]?.arrayValue?.first {
            $0["actionId"]?.stringValue == "session.handoff" && $0["requestId"]?.stringValue == requestId
        }
    }

    /// How an operation ended (`ActionOperationSnapshotV1`); nil while it goes on.
    static func outcome(of operation: JSONValue) -> Outcome? {
        switch operation["state"]?.stringValue {
        case "succeeded": .moved
        case "cancelled": .cancelled
        case "failed": .failed(operation["error"]?["error"]?.stringValue ?? operation["error"]?["errorCode"]?.stringValue ?? "failed")
        default: nil
        }
    }

    /// The step an operation is at (`sessionHandoffCoordinator.ts` names them); nil when it says
    /// none this version knows.
    static func step(of operation: JSONValue) -> Step? {
        let progress = operation["progress"]
        if progress?["kind"]?.stringValue == "determinate" {
            guard let current = progress?["current"]?.doubleValue, let total = progress?["total"]?.doubleValue, total > 0 else { return nil }
            let done = min(max(current / total, 0), 1)
            let label = progress?["label"]?.stringValue ?? ""
            if label.hasPrefix("Transferring workspace") { return .copyingFiles(done) }
            if label.hasPrefix("Transferring session data") { return .copyingConversation(done) }
            // Packed on the machine it is leaving: nothing is on its way yet.
            return .preparing
        }
        return switch progress?["phase"]?.stringValue {
        case "starting_source", "preparing_target", "workspace_scan_source", "workspace_plan": .preparing
        case "workspace_transfer_blobs", "workspace_stage_target", "workspace_apply": .copyingFiles(nil)
        case "workspace_import_session": .copyingConversation(nil)
        case "workspace_finalize", "resuming_target", "confirming_target": .starting
        case "binding_target", "committing_target", "cleaning_source", "finalizing_target": .finishing
        case "cancelling": .cancelling
        default: nil
        }
    }
}
