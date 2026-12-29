import Foundation

extension HappierStore {
    /// Moves a session to another machine and follows it to the end; false (with the reason in
    /// `lastError`, unless it was cancelled) when it stays where it was.
    @discardableResult
    public func moveSession(_ id: String, _ plan: SessionMove.Plan) async -> Bool {
        guard sessionMoves[id] == nil, let session = sessions[id], SessionMove.canMove(session),
              let source = session.machineId, source != plan.machineId else { return false }
        sessionMoves[id] = SessionMove.Progress(machineId: plan.machineId, sourceMachineId: source)
        defer { sessionMoves[id] = nil }
        let requestId = UUID().uuidString.lowercased()
        var outcome = await followMove(of: id, from: source, requestId: requestId,
                                       params: SessionMove.startParams(session, from: source, plan: plan, requestId: requestId))
        await refreshSessions()
        if outcome == .forgotten, sessions[id]?.machineId == plan.machineId { outcome = .moved }
        switch outcome {
        case .moved:
            // Its shell was on the machine it left.
            terminals[.session(id)] = nil
            return true
        case .cancelled:
            return false
        case .failed(let reason):
            lastError = String(localized: "The session wasn't moved: \(reason). It's still on \(machineName(source)); if it stopped, your next message starts it again.")
            return false
        case .forgotten:
            lastError = String(localized: "\(machineName(source)) lost track of the move. Check which machine the session is on (Session Info) before you go on.")
            return false
        }
    }

    /// Asks the machine it is leaving to stop the move; it goes on there. Too late once the other
    /// machine has taken the session.
    public func cancelMove(_ id: String) async {
        guard let move = sessionMoves[id], move.canCancel, let operationId = move.operationId else { return }
        sessionMoves[id]?.canCancel = false
        sessionMoves[id]?.step = .cancelling
        do {
            _ = try await machineRPC(move.sourceMachineId, method: SessionMove.cancelMethod, params: ["operationId": .string(operationId)])
        } catch {
            // The next look at the operation says whether it can still be cancelled.
            lastError = UserFacingError.message(for: error)
        }
    }

    /// What copying `path` takes along; nil when the machine can't say.
    public func projectKind(of path: String, on machineId: String) async -> SessionMove.ProjectKind? {
        guard let describe = try? await machineRPC(machineId, method: "scm.backend.describe", params: ["cwd": .string(path)]),
              let entries = try? await entries(in: path, on: machineId) else { return nil }
        return SessionMove.projectKind(describe: describe, entries: entries)
    }

    /// Whether the machine already has that folder; nil when it can't say.
    public func hasFolder(_ path: String, on machineId: String) async -> Bool? {
        do {
            _ = try await folders(in: path, on: machineId)
            return true
        } catch is RemoteFolder.ListingError {
            return false
        } catch {
            return nil
        }
    }

    /// The answer to the start, which may take as long as reading the project's files, and may never
    /// arrive.
    @MainActor private final class Admission {
        var answer: Result<JSONValue, any Error>?
    }

    private func followMove(of id: String, from source: String, requestId: String, params: JSONValue) async -> SessionMove.Outcome {
        let admission = Admission()
        // The official app's budget for the start (`sessionHandoffRuntimeConfig.ts`).
        let start = Task {
            do { admission.answer = .success(try await machineRPC(source, method: SessionMove.startMethod, params: params, timeout: .seconds(1800))) } catch {
                admission.answer = .failure(error)
            }
        }
        defer { start.cancel() }
        var operationId: String?
        var looksWithoutMachine = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: movePollInterval)
            // Read before looking: an operation the start answered for is already listed.
            let answer = admission.answer
            if case .success(let response) = answer, let refusal = SessionMove.refusal(response) { return .failed(refusal) }
            do {
                let operation: JSONValue?
                if let operationId {
                    operation = try await machineRPC(source, method: SessionMove.getMethod, params: ["operationId": .string(operationId)])["operation"]
                } else {
                    operation = SessionMove.operation(requestId, in: try await machineRPC(source, method: SessionMove.listMethod,
                                                                                         params: ["sessionId": .string(id)]))
                }
                looksWithoutMachine = 0
                guard let operation else {
                    // Known before and gone now, or answered and never listed: the daemon restarted.
                    if operationId != nil { return .forgotten }
                    switch answer {
                    case .success: return .forgotten
                    // It never got there: nothing was asked of the machine.
                    case .failure(let error): return .failed(UserFacingError.message(for: error))
                    case nil: continue
                    }
                }
                operationId = operation["operationId"]?.stringValue
                if let outcome = SessionMove.outcome(of: operation) { return outcome }
                sessionMoves[id]?.operationId = operationId
                if let step = SessionMove.step(of: operation), sessionMoves[id]?.step != step { sessionMoves[id]?.step = step }
                let canCancel = operation["cancellation"]?.stringValue == "supported" && operationId != nil
                if sessionMoves[id]?.canCancel != canCancel { sessionMoves[id]?.canCancel = canCancel }
            } catch let error as RPCError where RPCErrorCodes.unavailable.contains(error.code ?? "") {
                // The relay answers, and the machine isn't there. The operation lives in its daemon's
                // memory, so once it's really gone there is nothing left to follow; a relay link that
                // drops for a moment comes back well before this.
                looksWithoutMachine += 1
                if looksWithoutMachine >= 30 { return .forgotten }
            } catch {
                // This device is offline, or the answer got lost: the move goes on without it.
            }
        }
        return .forgotten
    }

    private func machineName(_ id: String) -> String {
        machines.first { $0.id == id }?.name ?? String(localized: "its machine")
    }
}
