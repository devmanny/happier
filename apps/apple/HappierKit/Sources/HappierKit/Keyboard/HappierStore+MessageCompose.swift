import Foundation

/// A message written by a Mac's daemon (`daemon.message.compose`), which knows how the user writes:
/// from what they dictated ("tell him I'll be late"), or changing one already written ("simpler").
/// Nothing is sent to anyone.
public enum ComposedMessage: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        /// This device can't reach the relay.
        case offline
        /// No Mac is online.
        case noMac
        /// The Macs online run a CLI from before this.
        case outdated
        /// A Mac tried and couldn't (its Claude is signed out, or failed).
        case failed
    }

    case written(String)
    case notWritten(Failure)
}

extension HappierStore {
    static let messageComposeMethod = "daemon.message.compose"
    /// A Mac writes one in a second or two. Someone waits with a keyboard open, and one that fell
    /// asleep a moment ago still counts as online: past this, the next Mac is asked.
    static let messageComposeTimeout: Duration = .seconds(15)

    /// Asks the online machines in turn until one writes it: one may run an older CLI, or have its
    /// Claude signed out.
    public func composeMessage(_ draft: DictationKeyboard.Draft, change: String? = nil) async -> ComposedMessage {
        var request: [String: JSONValue] = ["v": 1, "draft": .string(draft.text)]
        if let change {
            request["change"] = .string(change)
            request["earlier"] = .array(draft.earlier.map(JSONValue.string))
        }
        do {
            // Asked from the background, the connection may still be coming back.
            try await waitForRelay(timeout: .seconds(10))
        } catch {
            logBackground(error, "message compose, reaching the relay")
            return .notWritten(.offline)
        }
        var online = machines.filter { $0.isOnline(at: presenceDate()) }
        if online.isEmpty {
            await refreshMachines()
            online = machines.filter { $0.isOnline(at: presenceDate()) }
        }
        guard !online.isEmpty else { return .notWritten(.noMac) }

        var failure = ComposedMessage.Failure.outdated
        for machine in online {
            do {
                let answer = try await machineRPC(machine.id, method: Self.messageComposeMethod,
                                                  params: .object(request), timeout: Self.messageComposeTimeout)
                if answer["ok"]?.boolValue == true, let text = answer["text"]?.stringValue, !text.isEmpty { return .written(text) }
                logBackground(RPCError(message: answer["error"]?.stringValue ?? "unreadable answer", code: answer["errorCode"]?.stringValue),
                              "message compose on a machine")
                failure = .failed
            } catch let error as RPCError where error.code.map(RPCErrorCodes.unavailable.contains) == true {
                continue
            } catch {
                logBackground(error, "message compose on a machine")
                failure = .failed
            }
        }
        return .notWritten(failure)
    }
}
