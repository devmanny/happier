import Foundation
import Testing
@testable import HappierKit

/// The inbox's cards: one each time a session waits on you, kept after it's handled until it's
/// swiped away.
@MainActor
struct InboxTests {
    private func session(_ id: String, updated: Double = 1_000, unreadAt: Double? = nil,
                         request: (id: String, tool: String, kind: String)? = nil, parent: String? = nil) throws -> Session {
        let spawnedBy = parent.map { ",\"spawnedBySessionV1\":{\"v\":1,\"parentSessionId\":\"\($0)\"}" } ?? ""
        var session = try Session(row: ["id": .string(id), "seq": 0, "createdAt": 1, "updatedAt": .number(updated), "active": true,
                                        "activeAt": .number(updated), "encryptionMode": "plain",
                                        "metadata": .string("{\"flavor\":\"claude\",\"summary\":{\"text\":\"Title \(id)\",\"updatedAt\":1}\(spawnedBy)}"),
                                        "metadataVersion": 1, "agentStateVersion": 1], keys: nil)
        if let unreadAt { session.unreadSince = Date(timeIntervalSince1970: unreadAt / 1000) }
        if let request {
            session.agentState = ["requests": [request.id: ["tool": .string(request.tool), "kind": .string(request.kind),
                                                            "arguments": ["command": "git push"], "createdAt": .number(updated)]]]
        }
        return session
    }

    @Test func aCardAnsweredFromTheInboxKeepsItsAnswerAfterTheRequestIsGone() throws {
        var inbox = Inbox()
        inbox.update(sessions: [try session("s1", request: ("r1", "Bash", "permission"))])
        let card = try #require(inbox.pending.first)
        #expect(card.id == "s1/r1")
        #expect(card.wait == .permission(requestId: "r1", tool: "Bash", summary: "Bash: git push"))
        #expect(card.permissionTap(allow: true)?.permission == PushTap.Permission(allow: true, requestId: "r1", tool: "Bash"))

        // The session's change can come before the answer's reply.
        inbox.update(sessions: [try session("s1")])
        inbox.answer(card.id, with: .allowed)
        inbox.update(sessions: [try session("s1")])

        #expect(inbox.pending.isEmpty)
        #expect(inbox.handled.map(\.answer) == [.allowed])
    }

    /// Answered in the conversation or on another device: still there, as handled, until swiped.
    @Test func aWaitThatEndsElsewhereStaysAsHandled() throws {
        var inbox = Inbox()
        inbox.update(sessions: [try session("s1", unreadAt: 2_000)])
        inbox.update(sessions: [try session("s1")], now: Date(timeIntervalSince1970: 5))

        #expect(inbox.cards.count == 1)
        #expect(inbox.handled.first?.answer == .elsewhere)
        #expect(inbox.handled.first?.answeredAt == Date(timeIntervalSince1970: 5))
    }

    /// A sub-session waits on the session that started it, which answers it, not on you; with
    /// that session archived, it waits on you.
    @Test func aSubSessionWaitsOnItsParentNotOnYou() throws {
        var inbox = Inbox()
        inbox.update(sessions: [try session("child", unreadAt: 1_000)])
        #expect(inbox.pending.map(\.sessionId) == ["child"])

        let family = [try session("parent"), try session("child", unreadAt: 1_000, parent: "parent"),
                      try session("ask", request: ("r1", "Bash", "permission"), parent: "parent")]
        inbox.update(sessions: family)
        #expect(inbox.cards.isEmpty)
        #expect(Inbox.waitingOnYou(family).isEmpty)

        // Its parent archived (gone from the list): it's yours.
        let orphans = Array(family.dropFirst())
        inbox.update(sessions: orphans)
        #expect(Set(inbox.pending.map(\.sessionId)) == ["child", "ask"])
        #expect(Set(Inbox.waitingOnYou(orphans).map(\.id)) == ["child", "ask"])
    }

    @Test func eachTimeItWaitsIsItsOwnCard() throws {
        var inbox = Inbox()
        inbox.update(sessions: [try session("s1", unreadAt: 2_000)])
        // Unread since the same moment: the same card.
        inbox.update(sessions: [try session("s1", updated: 3_000, unreadAt: 2_000)])
        #expect(inbox.cards.count == 1)
        inbox.update(sessions: [try session("s1")])
        inbox.update(sessions: [try session("s1", unreadAt: 9_000)])
        #expect(inbox.pending.count == 1)
        #expect(inbox.handled.count == 1)
    }

    @Test func approvalsAndQuestionsComeBeforeRepliesThenTheHandled() throws {
        var inbox = Inbox()
        inbox.update(sessions: [
            try session("done", updated: 9_000, unreadAt: 9_000),
            try session("ask", updated: 1_000, request: ("q1", "AskUserQuestion", "user_action")),
            try session("old", updated: 500, unreadAt: 500),
        ])
        inbox.answer("old/unread/500", with: .replied("sí, sigue"))
        #expect(inbox.cards.map(\.sessionId) == ["ask", "done", "old"])
        #expect(inbox.cards[0].wait == .question(requestId: "q1", tool: "AskUserQuestion", summary: "Answer a question"))
        #expect(inbox.cards[0].permissionTap(allow: true) == nil)
    }

    @Test func onlyASwipeOrClearingTheHandledTakesCardsAway() throws {
        var inbox = Inbox()
        inbox.update(sessions: [try session("a", unreadAt: 1_000), try session("b", unreadAt: 1_000)])
        inbox.answer("a/unread/1000", with: .replied("ok"))
        inbox.removeHandled()
        #expect(inbox.cards.map(\.sessionId) == ["b"])
        inbox.remove("b/unread/1000")
        #expect(inbox.cards.isEmpty)
    }

    @Test func itsKeptAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "InboxTests-\(UUID().uuidString)"))
        var inbox = Inbox()
        inbox.update(sessions: [try session("s1", request: ("r1", "Bash", "permission"))])
        inbox.setWords("¿Hago el push?", for: "s1/r1")
        inbox.answer("s1/r1", with: .denied)
        inbox.save(to: defaults)
        #expect(Inbox.load(from: defaults) == inbox)
    }
}
