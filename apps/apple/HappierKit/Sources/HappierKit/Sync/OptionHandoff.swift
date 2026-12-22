import Foundation

/// A reply suggestion (`<options>`) taken somewhere other than its conversation, from its long
/// press: to a subagent of the session (`execution.run.start`, as `/delegate` does in the web
/// app), or to a new session like it, nested under it. Neither sees the conversation, so each
/// starts from the option with the reply that offered it.
public enum OptionHandoff {
    /// The option, then the reply it was chosen from (its own options left out), quoted.
    public static func prompt(option: String, reply: String, sessionTitle: String) -> String {
        let context = replyWithoutOptions(reply)
        guard !context.isEmpty else { return option }
        let quoted = context.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
        return "\(option)\n\nContext — it was chosen from this reply in “\(sessionTitle)”:\n\n\(quoted)"
    }

    /// The reply without its `<options>` block or loose `<option>` lines (`MarkdownSegments`).
    static func replyWithoutOptions(_ reply: String) -> String {
        var kept: [Substring] = []
        var inBlock = false
        for line in reply.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inBlock {
                if trimmed == "</options>" { inBlock = false }
                continue
            }
            if trimmed.hasPrefix("<options>") {
                inBlock = !trimmed.hasSuffix("</options>")
                continue
            }
            if trimmed.hasPrefix("<option>"), trimmed.hasSuffix("</option>") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A run's permission mode (`EXECUTION_RUN_ACTION_PERMISSION_MODES`) for the session's own:
    /// the subagent never gets more than the session has.
    static func runPermissionMode(_ mode: PermissionMode) -> String {
        switch mode {
        case .readOnly: "read_only"
        case .default: "default"
        case .safeYolo: "workspace_write"
        case .yolo: "yolo"
        }
    }

    /// `execution.run.start` (`ExecutionRunStartRequestSchema`) delegating the option to the
    /// session's agent, on its model; nil when the session runs no built-in agent.
    static func runStart(option: String, instructions: String, session: Session, requestId: String) -> JSONValue? {
        guard let agentId = session.agentId else { return nil }
        let controls = SessionControls(metadata: session.metadata, agentId: agentId)
        var params: [String: JSONValue] = [
            "startRequestId": .string(requestId),
            "intent": "delegate",
            "backendTarget": ["kind": "builtInAgent", "agentId": .string(agentId)],
            "instructions": .string(instructions),
            "display": ["title": .string(String(option.prefix(200)))],
            "permissionMode": .string(runPermissionMode(controls.permissionMode)),
            "retentionPolicy": "ephemeral",
            "runClass": "bounded",
            "ioMode": "request_response",
        ]
        if controls.selectedModelId != "default" { params["modelId"] = .string(controls.selectedModelId) }
        return .object(params)
    }

    /// A session started like another: same machine, folder, agent (and who it works as), model,
    /// effort and permissions.
    public struct NewSession: Equatable, Sendable {
        public let machineId: String
        public let directory: String
        public let agentId: String
        public let permissionMode: PermissionMode
        public let modelId: String?
        public let effort: String?
        public let agentProfileId: String?

        public init(machineId: String, directory: String, agentId: String, permissionMode: PermissionMode,
                    modelId: String?, effort: String?, agentProfileId: String?) {
            self.machineId = machineId
            self.directory = directory
            self.agentId = agentId
            self.permissionMode = permissionMode
            self.modelId = modelId
            self.effort = effort
            self.agentProfileId = agentProfileId
        }

        public init?(like session: Session) {
            guard let location = NewSessionDraft(inFolderOf: session), let agentId = session.agentId else { return nil }
            let controls = SessionControls(metadata: session.metadata, agentId: agentId)
            self.init(machineId: location.machineId, directory: location.directory, agentId: agentId,
                      permissionMode: controls.permissionMode,
                      modelId: controls.selectedModelId == "default" ? nil : controls.selectedModelId,
                      effort: controls.effort, agentProfileId: session.agentIdentity?.id)
        }
    }
}

extension HappierStore {
    /// Delegate to Subagent: the session's agent takes the option as a Happier delegation, listed
    /// under Subagents & Tasks while the conversation goes on. Whether it started.
    @discardableResult
    public func delegateOption(_ option: String, reply: String, in sessionId: String) async -> Bool {
        guard let session = sessions[sessionId],
              let params = OptionHandoff.runStart(option: option, instructions: OptionHandoff.prompt(option: option, reply: reply, sessionTitle: session.title),
                                                  session: session, requestId: UUID().uuidString) else {
            lastError = String(localized: "This session's agent can't take a subagent.")
            return false
        }
        do {
            _ = try await sessionRPC(sessionId, method: "execution.run.start", params: params)
        } catch {
            if !UserFacingError.isSilent(error) {
                let reason = UserFacingError.message(for: error, hasNetworkPath: hasNetworkPath)
                lastError = String(localized: "The subagent didn't start: \(reason)")
            }
            // A lost answer may still have started it: the panel shows it if so.
            await refreshDelegatedRuns(sessionId)
            return false
        }
        await refreshDelegatedRuns(sessionId)
        return true
    }

    /// Delegate to New Session: a session like this one starts on the option, nested under it,
    /// and works on its own while you stay here; open it from the list (or Subagents & Tasks) to
    /// carry on there. Whether it started.
    @discardableResult
    public func delegateOptionToNewSession(_ option: String, reply: String, from sessionId: String) async -> Bool {
        guard let session = sessions[sessionId], let plan = OptionHandoff.NewSession(like: session) else {
            lastError = String(localized: "This session isn't in a folder on a machine, so another can't start like it.")
            return false
        }
        let outcome = await createSession(machineId: plan.machineId, directory: plan.directory, agentId: plan.agentId,
                                          permissionMode: plan.permissionMode, modelId: plan.modelId, effort: plan.effort,
                                          agent: agentProfile(id: plan.agentProfileId),
                                          firstMessage: OptionHandoff.prompt(option: option, reply: reply, sessionTitle: session.title),
                                          opensSession: false)
        switch outcome {
        case .created(let childId):
            await nest(childId, under: sessionId)
            return true
        case .needsDirectoryApproval:
            lastError = String(localized: "This session's folder is gone, so the new session couldn't start there.")
            return false
        case .failed(let reason):
            lastError = String(localized: "The new session didn't start: \(reason)")
            return false
        }
    }

    /// The sessions nested under this one, newest first.
    public func nestedSessions(_ sessionId: String) -> [Session] {
        sessions.values.filter { $0.parentSessionId == sessionId && $0.id != sessionId && $0.isUserFacing }
            .sorted { $0.sortDate > $1.sortDate }
    }
}
