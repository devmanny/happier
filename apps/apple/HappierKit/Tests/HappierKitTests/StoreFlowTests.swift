import Foundation
import Observation
import Testing
@testable import HappierKit

/// The window the conversations of these tests are shown in.
private let window = UUID()

/// `HappierStore` flows with the network simulated at its boundaries: HTTP to the relay through a
/// `URLProtocol`, the socket's acknowledged emits through a closure. Everything above stays real.
@MainActor @Suite(.serialized) struct StoreFlowTests {
    // MARK: startTaskNow

    @Test func startingATaskLinksAndNamesTheSessionBeforeOpeningIt() async throws {
        let relay = Relay()
        let store = relay.store()
        await relay.loadTaskAndAgent(into: store)
        observeOpenRequest(store, relay.log)

        let outcome = await store.startTaskNow(id: "t1", machineId: "m1", directory: "/tmp/radar")

        #expect(outcome == .created(sessionId: "s-new"))
        #expect(store.openRequest == "s-new")
        #expect(relay.log.values == ["spawn", "sessions", "send", "task", "title", "open"])
        let task = try #require(relay.writtenTask)
        #expect(task.status == .inProgress)
        #expect(task.threads.contains("s-new"))
        #expect(relay.writtenTitle == "Publicar build")

        // The caller opens it itself (after closing the task's screen).
        let callerOpens = Relay()
        let other = callerOpens.store()
        await callerOpens.loadTaskAndAgent(into: other)
        observeOpenRequest(other, callerOpens.log)
        #expect(await other.startTaskNow(id: "t1", machineId: "m1", directory: "/tmp/radar", opensSession: false) == .created(sessionId: "s-new"))
        #expect(other.openRequest == nil)
        #expect(callerOpens.log.values == ["spawn", "sessions", "send", "task", "title"])
    }

    // MARK: Notification taps

    @Test func tappingARoomNoticeOpensTheRoomAndAnAgentsChatAsItsCircleDoes() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        let mateo = AgentProfile(id: "a-mateo", name: "Mateo", providerId: "codex", account: .init(label: ""))
        store.rooms = [AgentRoom.direct(with: mateo, machineId: "m1", directory: "/p", userName: nil, now: 1)]

        #expect(await store.handle(PushTap(sessionId: nil, roomId: AgentRoom.directId(agentId: "a-mateo"), permission: nil)))
        #expect(store.openRequest == AgentProfile.selection(id: "a-mateo"))
        // A group room, or one not read yet on a cold start: the room, whose view shows an agent's chat once it is read.
        store.openRequest = nil
        #expect(await store.handle(PushTap(sessionId: nil, roomId: "r2", permission: nil)))
        #expect(store.openRequest == AgentRoom.selection(id: "r2"))
        // A session's notice still opens the session.
        store.openRequest = nil
        #expect(await store.handle(PushTap(sessionId: "s1", permission: nil)))
        #expect(store.openRequest == "s1")
    }

    // MARK: Connecting a computer (`happier auth login`)

    @Test func aComputerLinkOnTheCurrentRelayIsApprovedWithThisAccount() async throws {
        let relay = Relay()
        let store = relay.store(credentials: .legacy(token: "t", secret: Data(0..<32)))
        let text = "https://happier.nomada.cloud/terminal/connect#key=V9tLNZ8jrl4Ubk4lEgVnBHIlBjSMFQwUdT0Mkz0E1CE&server=https%3A%2F%2Frelay.invalid"

        #expect(!store.handleTerminalConnectLink("https://happier.nomada.cloud/terminal/connect"))
        #expect(store.lastError != nil && store.pendingTerminalConnect == nil)
        #expect(store.handleTerminalConnectLink(text))
        let link = try #require(store.pendingTerminalConnect)

        #expect(try await store.approveTerminalConnect(link, allowsLoopback: true) == .approved)
        #expect(relay.log.values == ["terminal status", "terminal approve"])
        #expect(store.server == URL(string: "https://relay.invalid"))
        // Sealed for the computer's key with this account's content key.
        let sealed = try #require(relay.terminalResponse?["response"]?.stringValue.flatMap(Base64.decode))
        #expect(HappierCrypto.openBoxBundle(sealed, secretKey: Data(repeating: 9, count: 32)) == Data([0]) + relay.keys.content.secretKey)
    }

    @Test func aComputerOnAnotherRelayWaitsForASignInThere() async throws {
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: "happier.server"), defaults.object(forKey: "happier.knownServers"))
        defer {
            defaults.set(saved.0, forKey: "happier.server")
            defaults.set(saved.1, forKey: "happier.knownServers")
        }
        let relay = Relay()
        let store = relay.store(credentials: .legacy(token: "t", secret: Data(0..<32)))
        let other = "https://terminal-\(UUID().uuidString.lowercased()).invalid"
        let link = try #require(TerminalConnectLink("happier://terminal?key=V9tLNZ8jrl4Ubk4lEgVnBHIlBjSMFQwUdT0Mkz0E1CE&server=\(other)"))

        #expect(try await store.approveTerminalConnect(link, allowsLoopback: false) == .needsSignIn(URL(string: other)!))
        #expect(store.server == URL(string: other) && store.phase == .signedOut)
        #expect(store.pendingTerminalConnect == link)
        #expect(relay.log.values.isEmpty)
        store.cancelTerminalConnect()
        #expect(store.pendingTerminalConnect == nil)
    }

    @Test func aComputerLinkWaitingForASignInSurvivesARelaunchAndFollowsTheRelayChosenInstead() async throws {
        let defaults = UserDefaults.standard
        let keys = ["happier.server", "happier.knownServers", "happier.pendingTerminalConnect"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        let relay = Relay()
        let store = relay.store(credentials: .legacy(token: "t", secret: Data(0..<32)))
        let other = URL(string: "https://terminal-\(UUID().uuidString.lowercased()).invalid")!
        let link = try #require(TerminalConnectLink("happier://terminal?key=V9tLNZ8jrl4Ubk4lEgVnBHIlBjSMFQwUdT0Mkz0E1CE&server=\(other.absoluteString)"))
        #expect(try await store.approveTerminalConnect(link, allowsLoopback: false) == .needsSignIn(other))

        // The app ends while the person signs in there: the link is still waiting at the next launch.
        #expect(HappierStore(server: other).pendingTerminalConnect == link)

        // They sign in on another relay instead (the web app's `retargetPendingTerminalConnectToServerUrl`):
        // the confirmation is for that relay, not a switch back to the sign-in screen.
        let chosen = URL(string: "https://chosen-\(UUID().uuidString.lowercased()).invalid")!
        store.switchServer(to: chosen)
        let waiting = try #require(store.pendingTerminalConnect)
        #expect(waiting.publicKey == link.publicKey && waiting.server == chosen)
        #expect(store.terminalConnectRelay(for: waiting, allowsLoopback: false) == chosen)
        #expect(HappierStore(server: chosen).pendingTerminalConnect == waiting)

        store.cancelTerminalConnect()
        #expect(HappierStore(server: chosen).pendingTerminalConnect == nil)
    }

    // MARK: The watch's walkie-talkie

    @Test func theWatchGetsWhatWasSaidInAConversationNotOpenHere() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 3)]
        await store.refreshSessions()
        relay.agentReply = Self.codexReply(Self.codexReplyText[...], state: "complete", updatedAtMs: 9_000)

        let words = try #require(await store.walkieWords("s1"))
        #expect(words.main?.text == String(Self.codexReplyText))
        #expect(words.lines.contains { $0.mine })
        // Reading it on the wrist doesn't open the conversation here.
        #expect(store.transcripts["s1"] == nil)

        // Going back: what's before it, until there's nothing older.
        #expect(words.olderFrom == 1)
        let last = try #require(await store.olderWalkieWords("s1", before: 3))
        #expect(last.lines.map(\.seq) == [1, 2] && last.olderFrom == nil)

        // What was said on the wrist has arrived once the relay has it, waiting its turn included.
        relay.pendingRows = [Relay.queuedPendingRow("r1")]
        let after = try #require(await store.walkieWords("s1", confirming: ["r1", "r2"]))
        #expect(after.arrived == ["r1"])
        #expect(after.asked?.text == "mensaje r1" && !after.isAnswered)
    }

    // MARK: A session's terminal

    @Test func aSessionsTerminalIsAShellOnItsMachineInItsFolder() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()

        let terminal = try #require(store.terminal(at: .session("s1")))
        var printed = ""
        terminal.onOutput = { printed += $0 }
        terminal.open(cols: 60, rows: 20)
        try await until { printed == "radar $ " }
        // The web app's key for the same shell (`SessionEmbeddedTerminalPane`), on the session's machine.
        #expect(relay.terminalLaunch == ["terminalKey": "session:s1:terminal", "cwd": "/tmp/radar", "cols": 60, "rows": 20])
        // The same one while the app runs: it knows the size its shell started with.
        #expect(store.terminal(at: .session("s1")) === terminal)
        terminal.close()
        #expect(store.terminal(at: .session("nope")) == nil)
    }

    /// Manny, Dec 2026: into a computer without looking for a session that runs there.
    @Test func aComputersOwnTerminalNeedsNoSession() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        let store = relay.store()
        await store.refreshMachines()
        #expect(store.sessionList.isEmpty)

        let terminal = try #require(store.terminal(at: .machine("m1")))
        var printed = ""
        terminal.onOutput = { printed += $0 }
        terminal.open(cols: 60, rows: 20)
        try await until { !printed.isEmpty }
        // One shell per computer, from any device, in its home folder.
        #expect(relay.terminalLaunch == ["terminalKey": "machine:m1:terminal", "cwd": "~", "cols": 60, "rows": 20])
        #expect(store.terminal(at: .machine("m1")) === terminal)
        terminal.close()
    }

    // MARK: The models a machine lists

    @Test func whatAMachineListedForAnAgentIsStillOfferedAfterARelaunchWhenItCantSay() async throws {
        let relay = Relay()
        let directory = FileManager.default.temporaryDirectory.appending(path: "store-flow-\(UUID().uuidString)")
        let store = relay.store(directory: directory)
        relay.machineModels = [["id": "default", "name": "Default"], ["id": "claude-opus-9", "name": "Opus 9"]]
        await store.refreshModels(agentId: "claude", on: "m1")
        #expect(store.offeredModels(agentId: "claude", machineId: "m1").map(\.id) == ["claude-opus-9"])

        // The app starts again while the machine can't list its models (its daemon's probe timed
        // out): the picker still offers what it listed last, not the app's built-in catalog.
        relay.machineModels = nil
        let relaunched = relay.store(directory: directory)
        await relaunched.refreshModels(agentId: "claude", on: "m1")
        #expect(relaunched.offeredModels(agentId: "claude", machineId: "m1").map(\.id) == ["claude-opus-9"])
        // A running session's own picker too, though its runtime reported its models before.
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "flavor": "claude",
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 1_000, "availableModels": [["id": "claude-opus-5-5", "name": "Opus 5.5"]]],
        ])]
        await relaunched.refreshSessions()
        #expect(relaunched.controls(for: "s1")?.models.map(\.id) == ["claude-opus-9"])
    }

    // MARK: Messages written from a dictation

    @Test func theFirstMacThatCanWritesTheMessage() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        let store = relay.store()
        await store.refreshMachines()

        // Alpha's CLI predates it: the next Mac writes it.
        relay.composeAnswers = ["m2": ["v": 1, "ok": true, "text": "voy a llegar tarde"]]
        #expect(await store.composeMessage(.init(text: "dile que voy tarde")) == .written("voy a llegar tarde"))
        #expect(relay.log.values == ["compose m1: dile que voy tarde", "compose m2: dile que voy tarde"])

        // Alpha answers, but its Claude is signed out.
        relay.composeAnswers["m1"] = ["v": 1, "ok": false, "errorCode": "compose_failed", "error": "Not logged in"]
        #expect(await store.composeMessage(.init(text: "dile que sí")) == .written("voy a llegar tarde"))
    }

    @Test func aChangeGoesWithTheMessageItIsAboutAndWhatItWasBefore() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        relay.composeAnswers = ["m1": ["v": 1, "ok": true, "text": "llego tarde"]]
        let store = relay.store()
        await store.refreshMachines()
        _ = await store.composeMessage(.init(text: "voy a llegar tarde", earlier: ["dile que voy tarde"]), change: "más simple")
        #expect(relay.composeRequests == [["v": 1, "draft": "voy a llegar tarde", "change": "más simple", "earlier": ["dile que voy tarde"]]])
    }

    @Test func aMessageNobodyCouldWriteSaysWhy() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        let store = relay.store()
        await store.refreshMachines()
        #expect(await store.composeMessage(.init(text: "dile que sí")) == .notWritten(.outdated))
        relay.composeAnswers["m1"] = ["v": 1, "ok": false, "errorCode": "compose_failed", "error": "Not logged in"]
        #expect(await store.composeMessage(.init(text: "dile que sí")) == .notWritten(.failed))

        let off = Relay()
        off.servesMachineList = true
        off.machinesOnline = false
        #expect(await off.store().composeMessage(.init(text: "dile que sí")) == .notWritten(.noMac))
    }

    // MARK: Message search

    @Test func messageSearchMergesEveryOnlineMachineWithSearchOn() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        relay.machinesWithSearchOn = ["m1", "m2"]
        let store = relay.store()
        await store.refreshMachines()

        guard case .results(let hits, let cursors, let backfilling) = await store.searchMessages(query: "relay") else {
            Issue.record("expected results"); return
        }
        // The message both machines found appears once; the better-ranked one leads.
        #expect(hits.map(\.id) == ["s9:7", "s1:2"])
        #expect(cursors == ["m2": "o:20"])
        #expect(backfilling.map(\.machineName) == ["Mac mini"])
        #expect(Set(relay.log.values) == ["search m1", "search m2"])

        _ = await store.searchMessages(query: "relay", cursors: cursors)
        #expect(relay.log.values.filter { $0 == "search m2" }.count == 2)
        #expect(relay.log.values.filter { $0 == "search m1" }.count == 1)
    }

    @Test func messageSearchOffersToTurnItOnAndOpensTheResultAtItsMessage() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        let store = relay.store()
        await store.refreshMachines()

        #expect(await store.searchMessages(query: "relay") == .off(machines: [.init(id: "m1", name: "Alpha"), .init(id: "m2", name: "Mac mini")]))
        let on = await store.setMessageSearch(machineId: "m1", enabled: true)
        #expect(on?.enabled == true && on?.state == .indexing)
        #expect(relay.switchRequests == [["v": 1, "enabled": true, "deleteIndex": false]])
        #expect(try await store.messageSearchStatus(machineId: "m1")?.enabled == true)
        guard case .results = await store.searchMessages(query: "relay") else { Issue.record("expected results once on"); return }

        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        await store.openMessage(sessionId: "s1", seq: 2)
        #expect(store.messageRequest == MessageRequest(sessionId: "s1", seq: 2))
        #expect(store.openRequest == "s1")

        let off = await store.setMessageSearch(machineId: "m1", enabled: false, deleteIndex: true)
        #expect(off == MessageSearch.Status(enabled: false, state: .off, coverage: nil, indexBytes: nil))
        #expect(relay.switchRequests.last == ["v": 1, "enabled": false, "deleteIndex": true])
    }

    @Test func messageSearchIsUnavailableWithNoMachineOnline() async throws {
        let relay = Relay()
        relay.servesMachineList = true
        relay.machinesOnline = false
        let store = relay.store()
        #expect(await store.searchMessages(query: "relay") == .unavailable)
    }

    // MARK: Light message updates

    @Test func anEditToAClosedSessionKeepsItsTranscriptAndIsReadWhenOpened() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        store.show("s1", in: window)
        try await until { store.transcripts["s1"]?.isLoaded == true && !store.loadingTranscripts.contains("s1") }
        #expect(userTexts(store, "s1") == ["hola", "adios"])
        store.show(nil, in: window)

        // Edited elsewhere; the lean relay only says so for a session not open here.
        relay.messageTexts["m1"] = "hola editado"
        await store.handleUpdate(["t": "message-updated", "sid": "s1", "message": ["id": "m1", "seq": 1, "contentOmitted": true]])
        #expect(userTexts(store, "s1") == ["hola", "adios"])

        relay.log.clear()
        store.show("s1", in: window)
        // Shown from the cache at once, not reloaded from empty.
        #expect(userTexts(store, "s1") == ["hola", "adios"])
        try await until { userTexts(store, "s1") == ["hola editado", "adios"] }
        try await until { !store.loadingTranscripts.contains("s1") }
        #expect(relay.log.values.filter { $0.hasPrefix("messages") } == ["messages after=2", "messages latest"])
    }

    /// Codex's replies reach the relay as one row written early and rewritten in place as the text
    /// streams (`happierStreamSegmentV1`, same seq). A phone that goes to the background mid-reply
    /// misses those rewrites; catching up from the newest seq never brings them back, so the reply
    /// stayed cut where the link dropped. A row still streaming when it was read is read again.
    @Test func aReplyStillStreamingWhenTheLinkDroppedIsReadWholeWhenTheConversationCatchesUp() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 3)]
        relay.agentReply = Self.codexReply(Self.codexReplyText.prefix(40), state: "streaming", updatedAtMs: 1_000)
        await store.refreshSessions()
        store.show("s1", in: window)
        try await until { store.transcripts["s1"]?.isLoaded == true && !store.loadingTranscripts.contains("s1") }
        #expect(agentTexts(store, "s1") == [String(Self.codexReplyText.prefix(40))])

        // The rest streamed while the link was down: no `message-updated` reached this device.
        relay.agentReply = Self.codexReply(Self.codexReplyText[...], state: "complete", updatedAtMs: 9_000)
        relay.log.clear()
        store.show(nil, in: window)
        store.show("s1", in: window)
        try await until { agentTexts(store, "s1") == [Self.codexReplyText] }
        try await until { !store.loadingTranscripts.contains("s1") }
        #expect(relay.log.values.filter { $0.hasPrefix("messages") } == ["messages after=3", "messages after=2 limit=1"])

        // Whole now: the next catch-up only reads what's new.
        relay.log.clear()
        store.show(nil, in: window)
        store.show("s1", in: window)
        try await until { relay.log.values.contains("messages after=3") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(relay.log.values.filter { $0.hasPrefix("messages") } == ["messages after=3"])
    }

    /// A reply the relay still holds as streaming (an agent that died mid-reply) is read again on
    /// every catch-up; a copy that changes nothing must not rewrite the transcript, which redraws
    /// the whole conversation.
    @Test func aStreamingReplyReadAgainUnchangedDoesNotRewriteTheTranscript() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 3)]
        relay.agentReply = Self.codexReply(Self.codexReplyText.prefix(40), state: "streaming", updatedAtMs: 1_000)
        await store.refreshSessions()
        store.show("s1", in: window)
        try await until { store.transcripts["s1"]?.isLoaded == true && !store.loadingTranscripts.contains("s1") }
        store.show(nil, in: window)
        try await Task.sleep(for: .milliseconds(100))

        let notified = Flag()
        withObservationTracking { _ = store.transcripts["s1"] } onChange: { notified.set() }
        relay.log.clear()
        store.show("s1", in: window)
        try await until { relay.log.values.contains("messages after=2 limit=1") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!notified.value, "an unchanged copy of the streaming reply rewrote the transcript")
        #expect(agentTexts(store, "s1") == [String(Self.codexReplyText.prefix(40))])
    }

    /// The shape of a long Codex reply (seq 418 of the reported session, 4,358 characters): a lead,
    /// a heading, a table with links in its cells, numbered questions and reply options. Synthetic text.
    static let codexReplyText = """
    En `main` (`1b66983`), **el caso ya está corregido y verificado**. Abajo, lo que falta revisar.

    ## Qué está implementado en `main`

    | Punto | Estado |
    |---|---|
    | 1. Banner de consentimiento | **Corregido.** Guarda el estado y avisa a `gtag`. [banner](/src/lib/consent.ts:12) |
    | 2. Texto de la banda | **Pendiente.** Falta el copy final. [score](/src/lib/scoring/score-band.ts:40) · [tests](/src/lib/scoring/score.test.ts:9) |

    ## Preguntas para la junta

    1. **Alcance.** ¿Qué cohortes entran en la primera versión?
    2. **Datos.** ¿Quién aprueba el uso de los resultados?

    Necesito **una respuesta de alcance** y **una de datos**. [Guía](https://example.com/guia) · [Acta](https://example.com/acta)

    <options>
    <option>Preparar un PR para consentimiento y copy</option>
    <option>Retomar las preguntas para la junta</option>
    </options>
    """

    static func codexReply(_ text: Substring, state: String, updatedAtMs: Double) -> JSONValue {
        ["role": "agent",
         "content": ["type": "acp", "provider": "codex", "data": ["type": "message", "message": .string(String(text))]],
         "meta": ["sentFrom": "cli", "source": "cli",
                  "happierStreamSegmentV1": ["v": 1, "segmentKind": "assistant", "segmentLocalId": "seg-418", "segmentState": .string(state),
                                             "startedAtMs": 950, "updatedAtMs": .number(updatedAtMs)]]]
    }

    /// The relay sends full messages only for the sessions it believes are open here. If it lost
    /// that list (a declaration that never arrived), a conversation on screen gets the bare notice:
    /// it must read the message itself rather than sit still until it's closed and reopened.
    @Test func aBareNoticeForAConversationOnScreenReadsTheNewMessage() async throws {
        let (relay, store) = try await openSession()
        relay.log.clear()
        await store.handleUpdate(["t": "new-message", "sid": "s1", "message": ["id": "m3", "seq": 3, "createdAt": 3000, "contentOmitted": true]])
        try await until { relay.log.values.contains("messages after=2") }

        // Not for a conversation that isn't on screen: it reads when opened.
        store.show(nil, in: window)
        relay.log.clear()
        await store.handleUpdate(["t": "new-message", "sid": "s1", "message": ["id": "m4", "seq": 4, "createdAt": 4000, "contentOmitted": true]])
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relay.log.values.contains { $0.hasPrefix("messages") })
    }

    /// An open conversation redraws only for changes it shows: an update bringing the same agent
    /// state must not rewrite its transcript.
    @Test func theSameAgentStateDoesNotRewriteTheTranscript() async throws {
        let (_, store) = try await openSession()
        let notified = Flag()
        withObservationTracking { _ = store.transcripts["s1"] } onChange: { notified.set() }
        await store.handleUpdate(["t": "update-session", "id": "s1", "agentState": .null])
        #expect(!notified.value, "the same agent state rewrote the transcript")
    }

    /// ...nor a pending queue read again with the same messages.
    @Test func theSamePendingQueueIsNotWrittenAgain() async throws {
        let (_, store) = try await openSession()
        let queueNotified = Flag()
        withObservationTracking { _ = store.pendingQueues["s1"] } onChange: { queueNotified.set() }
        store.refreshPending("s1")
        try await Task.sleep(for: .milliseconds(300))
        #expect(!queueNotified.value, "the same pending queue was written again")
    }

    // MARK: Switching the session's agent

    @Test func switchingTheAgentCarriesTheSessionWriteProofAndNotTheOldAgentsModel() async throws {
        let relay = Relay()
        let store = relay.store()
        // A Codex session running a model of its own.
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "modelOverrideV1": ["v": 1, "updatedAt": 5, "modelId": "gpt-6-astra"],
        ])]
        await store.refreshSessions()
        store.armAgent(.init(agentId: "claude", modelId: "claude-sonnet-5-5"), for: "s1")

        let sent = await store.send("bien", to: "s1")

        // The relay refuses a session write without the proof ("Forbidden").
        #expect(store.lastError == nil)
        #expect(sent)
        let call = try #require(relay.agentTransitionCall)
        #expect(call["authorization"] == ["kind": "session.write", "sessionId": "s1"])
        // Claude's first message doesn't ask for Codex's model.
        #expect(call["params"]?["selection"]?["modelId"] == "claude-sonnet-5-5")
        #expect(call["params"]?["input"]?["meta"]?["model"] == nil)
    }

    @Test func onAnOldDaemonTheSameBareProviderOnlyLeavesTheIdentity() async throws {
        let relay = Relay()
        let store = relay.store()
        // Mateo on Codex; the machine's Happier can't carry an identity in a switch.
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "agentIdentityV1": ["v": 1, "id": "a-mateo", "name": "Mateo"],
        ])]
        await store.refreshSessions()
        store.armAgent(.init(agentId: "codex"), for: "s1")
        #expect(store.armedAgents["s1"] != nil)

        #expect(await store.send("sigue", to: "s1"))

        // No switch (it would be refused as the same agent): the identity leaves the metadata and
        // the message goes as any other, without an error.
        #expect(!relay.log.values.contains("transition"))
        #expect(relay.writtenMetadata?["agentIdentityV1"] == nil && relay.writtenMetadata != nil)
        #expect(relay.log.values.contains("send"))
        #expect(store.lastError == nil)
        #expect(store.armedAgents["s1"] == nil)
    }

    @Test func switchingToABareProviderLeavesTheAgentIdentityBehind() async throws {
        let relay = Relay()
        let store = relay.store()
        // A session working as Mateo (Codex).
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "agentIdentityV1": ["v": 1, "id": "a-mateo", "name": "Mateo"],
        ])]
        await store.refreshSessions()
        store.armAgent(.init(agentId: "claude", modelId: "claude-opus-5-5"), for: "s1")

        #expect(await store.send("bien", to: "s1"))

        // The identity is gone from the metadata before the switch, so Claude isn't named Mateo.
        #expect(relay.log.values.firstIndex(of: "metadata") ?? .max < relay.log.values.firstIndex(of: "transition") ?? -1)
        let written = try #require(relay.writtenMetadata)
        #expect(written["agentIdentityV1"] == nil && written["flavor"] == "codex")
        // A daemon that can't take an identity in the switch gets the shape it knows.
        let selection = try #require(relay.agentTransitionCall?["params"]?["selection"])
        #expect(selection["agentIdentityV1"] == nil && selection["environmentVariables"] == nil)
    }

    // MARK: Switching to an agent profile

    private static let ludo = AgentProfile(id: "a-ludo", name: "Ludo", emoji: "🎙️", providerId: "claude", modelId: "claude-opus-5-5",
                                           effort: "high", account: .init(label: "Ludo", configDir: "~/.claude-ludo"))
    private static let mateo = AgentProfile(id: "a-mateo", name: "Mateo", providerId: "codex", account: .init(label: ""))

    @Test func pickingAnAgentOnADaemonThatTakesIdentitiesSwitchesTheWholeIdentity() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo), for: "s1")

        #expect(await store.send("hola", to: "s1"))

        let selection = try #require(relay.agentTransitionCall?["params"]?["selection"])
        #expect(selection["agentId"] == "claude" && selection["modelId"] == "claude-opus-5-5")
        #expect(selection["sessionConfigOptionOverrides"]?["overrides"]?["reasoning_effort"]?["value"] == "high")
        #expect(selection["agentIdentityV1"] == Self.ludo.identityJSON)
        #expect(selection["environmentVariables"] == ["CLAUDE_CONFIG_DIR": "~/.claude-ludo"])
        #expect(relay.writtenMetadata == nil)
    }

    @Test func pickingABareProviderOnADaemonThatTakesIdentitiesClearsItInTheSwitch() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "agentIdentityV1": ["v": 1, "id": "a-mateo", "name": "Mateo"],
        ])]
        await store.refreshSessions()
        store.armAgent(.init(agentId: "claude"), for: "s1")

        #expect(await store.send("bien", to: "s1"))

        let selection = try #require(relay.agentTransitionCall?["params"]?["selection"])
        #expect(selection["agentIdentityV1"] == .null)
        #expect(selection["environmentVariables"] == nil)
        // The daemon clears it as part of the switch: no separate metadata write first.
        #expect(relay.writtenMetadata == nil && !relay.log.values.contains("metadata"))
    }

    @Test func pickingAnAgentOnAnOlderDaemonIsRefusedBeforeAnythingChanges() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: [
            "agentIdentityV1": ["v": 1, "id": "a-mateo", "name": "Mateo"],
        ])]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo), for: "s1")

        #expect(await store.send("hola", to: "s1") == false)

        #expect(store.lastError != nil)
        #expect(relay.agentTransitionCall == nil && relay.writtenMetadata == nil)
        #expect(store.armedAgents["s1"]?.profile == Self.ludo)
        #expect(store.transcripts["s1"]?.isEmpty ?? true)
        // The composer was emptied on send: the message goes back to it, not into thin air.
        #expect(store.draftSeeds["s1"] == "hola")
    }

    @Test func aSwitchToTheAgentTheSessionAlreadyIsSendsTheMessageAsAnyOther() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        // The daemon finds the session already working as Ludo (the pick came from an older view,
        // or only the effort differs): nothing to switch.
        relay.transitionResult = ["type": "rejected", "code": "same_target", "sourceEffect": "none"]
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: ["flavor": "claude", "agentIdentityV1": Self.ludo.identityJSON])]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo, modelId: nil, effort: "max"), for: "s1")
        #expect(store.armedAgents["s1"] != nil)

        #expect(await store.send("mándale el resumen", to: "s1"))

        // The message is delivered to the agent it already runs, at the effort picked, and the
        // switch is no longer armed.
        #expect(store.lastError == nil)
        #expect(store.armedAgents["s1"] == nil)
        #expect(relay.log.values.contains("send"))
        #expect(relay.writtenMetadata.map { "\($0)".contains("max") } == true)
        #expect(store.draftSeeds["s1"] == nil)
    }

    @Test func aRefusedSwitchPutsTheMessageBackInTheComposer() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        relay.transitionResult = ["type": "rejected", "code": "source_not_idle", "sourceEffect": "none"]
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo), for: "s1")

        #expect(await store.send("hola", to: "s1") == false)

        // Nothing changed and nothing was sent: the switch stays armed and the text comes back.
        #expect(store.lastError != nil)
        #expect(!relay.log.values.contains("send"))
        #expect(store.armedAgents["s1"]?.profile == Self.ludo)
        #expect(store.draftSeeds["s1"] == "hola")
    }

    /// 15 Dec 2026: the daemon stopped the session and then couldn't read its conversation for the
    /// new agent (`source_stopped` / `context_unavailable`). Nothing was committed and the message
    /// wasn't taken, yet the app dropped it and told Manny to "send again".
    @Test func aSwitchThatOnlyStoppedTheSessionPutsTheMessageBackInTheComposer() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        relay.transitionResult = ["type": "partially_applied", "localId": "l1", "applied": "source_stopped", "code": "context_unavailable"]
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo), for: "s1")

        #expect(await store.send("hola", to: "s1") == false)

        #expect(store.lastError != nil)
        #expect(!relay.log.values.contains("send"))
        #expect(store.armedAgents["s1"]?.profile == Self.ludo)
        #expect(store.draftSeeds["s1"] == "hola")
    }

    /// Past the cutover the message may already be queued for the new agent (`target_start_failed`
    /// delivers it when the session resumes), so it must not come back to be sent twice.
    @Test func aSwitchThatCommittedTheNewAgentDoesNotHandTheMessageBack() async throws {
        let relay = Relay()
        relay.supportsAgentIdentity = true
        relay.transitionResult = ["type": "partially_applied", "localId": "l1", "applied": "current_view_committed", "code": "target_start_failed"]
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        await store.refreshSessions()
        store.armAgent(.init(profile: Self.ludo), for: "s1")

        #expect(await store.send("hola", to: "s1") == false)

        #expect(store.lastError != nil)
        #expect(store.draftSeeds["s1"] == nil)
    }

    @Test func pickingTheSessionsOwnAgentAgainCancelsTheSwitch() async throws {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [
            try relay.sessionRow(id: "s1", seq: 2, metadata: ["agentIdentityV1": ["v": 1, "id": "a-mateo", "name": "Mateo"]]),
            try relay.sessionRow(id: "s2", seq: 2),
        ]
        await store.refreshSessions()

        // Working as Mateo (Codex): Mateo again is no switch; bare Codex, or Mateo at another effort, is one.
        store.armAgent(.init(profile: Self.mateo), for: "s1")
        #expect(store.armedAgents["s1"] == nil)
        store.armAgent(.init(agentId: "codex"), for: "s1")
        #expect(store.armedAgents["s1"] == .init(agentId: "codex"))
        store.armAgent(.init(profile: Self.mateo), for: "s1")
        #expect(store.armedAgents["s1"] == nil)
        store.armAgent(.init(profile: Self.mateo, modelId: nil, effort: "high"), for: "s1")
        #expect(store.armedAgents["s1"]?.effort == "high")

        // A bare Codex session: Mateo is another agent on the same provider; bare Codex cancels.
        store.armAgent(.init(profile: Self.mateo), for: "s2")
        #expect(store.armedAgents["s2"]?.profile == Self.mateo)
        store.armAgent(.init(agentId: "codex"), for: "s2")
        #expect(store.armedAgents["s2"] == nil)
    }

    @Test func afterSwitchingTheAgentTheUsageShownIsTheNewProvidersNotTheOldOnes() async throws {
        let relay = Relay()
        let store = relay.store()
        // The session points at both providers' readings; Codex's is the newer one.
        let refs: [String: JSONValue] = ["providerAccountUsageRefsV1": ["recordIds": ["r-claude", "r-codex"]]]
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: refs)]
        await store.refreshSessions()
        await store.refreshProviderUsage("s1")
        #expect(store.usage(for: "s1")?.providerId == "codex")

        // Now it's Claude's session: Codex's reading, still cached, isn't shown for it.
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 3, metadata: refs.merging(["flavor": "claude"]) { $1 }, metadataVersion: 4)]
        await store.refreshSessions()
        #expect(store.usage(for: "s1")?.providerId != "codex")
        await store.refreshProviderUsage("s1")
        #expect(store.usage(for: "s1")?.providerId == "claude")
    }

    @Test func aSessionMovedToAnotherAccountShowsTheAccountItRunsOnNowNotTheOneReadLast() async throws {
        let relay = Relay()
        let store = relay.store()
        // It ran on Julián's account, then moved to Tomás's (published last); Julián's other
        // sessions keep his record fresher, but that's not this session's account any more.
        let refs: [String: JSONValue] = ["flavor": "claude", "providerAccountUsageRefsV1": ["recordIds": ["r-julian", "r-tomas"]]]
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: refs)]
        await store.refreshSessions()
        await store.refreshProviderUsage("s1")
        #expect(store.usage(for: "s1")?.recordId == "r-tomas")
    }

    @Test func aReadingTheSessionNoLongerPointsAtIsNotItsUsage() async throws {
        let relay = Relay()
        let store = relay.store()
        // The session ran on another account; that account's reading is cached here.
        let claude: [String: JSONValue] = ["flavor": "claude"]
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2, metadata: claude.merging(["providerAccountUsageRefsV1": ["recordIds": ["r-claude"]]]) { $1 })]
        await store.refreshSessions()
        await store.refreshProviderUsage("s1")
        #expect(store.usage(for: "s1")?.providerId == "claude")

        // Its reading is dropped (it now runs on its own account): the old account's numbers go too.
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 3, metadata: claude.merging(["providerAccountUsageRefsV1": ["recordIds": []]]) { $1 }, metadataVersion: 4)]
        await store.refreshSessions()
        #expect(store.usage(for: "s1") == nil)
    }

    // MARK: This device cut off from the relay

    @Test func cutOffFromTheRelayWhatTheRelayReportedIsJudgedWhenTheLinkWasLost() throws {
        let store = Relay().store()
        let lost = Date(timeIntervalSince1970: 1_000_000)
        store.relayLinkChanged(to: .online, at: lost.addingTimeInterval(-60))
        store.relayLinkChanged(to: .offline, at: lost)
        let later = lost.addingTimeInterval(600)
        #expect(!store.reachesRelay)
        #expect(store.presenceDate(later) == lost)
        // A machine last heard from just before isn't "offline" ten minutes into the outage.
        let plain = Data(#"{"t":"plain"}"#.utf8).base64EncodedString()
        let machine = try Machine(row: ["id": "m1", "active": true, "activeAt": .number((lost.timeIntervalSince1970 - 30) * 1000),
                                        "dataEncryptionKey": .string(plain)], keys: nil)
        #expect(machine.isOnline(at: store.presenceDate(later)))
        // Retrying keeps the time the link was lost; back online, time runs again.
        store.relayLinkChanged(to: .offline, at: lost.addingTimeInterval(30))
        #expect(store.presenceDate(later) == lost)
        store.relayLinkChanged(to: .online, at: later)
        #expect(store.reachesRelay && store.presenceDate(later) == later)
    }

    @Test func theOfflineNoticeSaysWhetherThisDeviceHasNoNetworkOrTheServerDoesntAnswer() async throws {
        let path = SimulatedNetworkPath()
        let store = Relay().store(networkPath: path)
        store.relayLinkChanged(to: .online)
        #expect(store.offlineNotice == nil)
        store.relayLinkChanged(to: .offline)
        #expect(store.offlineNotice == .serverNotResponding)
        path.send(satisfied: false)
        try await until { store.offlineNotice == .noNetwork }
        // A reconnect attempt in progress after the loss still shows it; connecting clears it.
        path.send(satisfied: true)
        try await until { store.offlineNotice == .serverNotResponding }
        store.relayLinkChanged(to: .online)
        #expect(store.offlineNotice == nil)
    }

    @Test func losingTheNetworkPathLosesTheRelayLinkAtOnce() async throws {
        let path = SimulatedNetworkPath()
        let store = Relay().store(networkPath: path)
        store.relayLinkChanged(to: .online)
        // No network path: the relay can't be reached, without waiting for the socket to time out.
        path.send(satisfied: false)
        try await until { !store.reachesRelay }
        #expect(store.connection == .offline && store.linkLostAt != nil)
        #expect(store.offlineNotice == .noNetwork)
    }

    /// The network as the system tells it. A phone's hotspot joins as Wi-Fi: only its cost gives it away.
    enum Joined: CaseIterable {
        case wifi, hotspotOrCellular, lowDataMode, wifiInLowPowerMode, notKnownYet
        var status: NetworkPathStatus? {
            switch self {
            case .wifi, .wifiInLowPowerMode: NetworkPathStatus(satisfied: true)
            case .hotspotOrCellular: NetworkPathStatus(satisfied: true, isExpensive: true)
            case .lowDataMode: NetworkPathStatus(satisfied: true, isConstrained: true)
            case .notKnownYet: nil
            }
        }
    }

    @Test(arguments: Joined.allCases) func aSentVideoComesDownByItselfOnlyOnWiFiThatCostsNothing(joined: Joined) async throws {
        let relay = Relay(), path = SimulatedNetworkPath()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        let store = relay.store(networkPath: path)
        store.isLowPowerMode = { joined == .wifiInLowPowerMode }
        await store.refreshSessions()
        if let status = joined.status {
            path.send(status)
            try await until { store.networkPath == status }
        }
        func file(_ name: String) -> MessageAttachment {
            MessageAttachment(name: name, path: "/s/" + name, sizeBytes: 4_008_828, revision: UUID().uuidString)
        }
        relay.log.clear()

        _ = await store.attachmentThumbnail(file("propuestas.mp4"), in: "s1")
        #expect(relay.log.values.contains("download s1") == (joined == .wifi))
        #expect(store.downloadsVideosByItself == (joined == .wifi))

        // Images still come down anywhere, and what the user taps too.
        for ask in [{ _ = await store.attachmentThumbnail(file("foto.png"), in: "s1") },
                    { _ = try? await store.attachmentFile(file("propuestas.mp4"), in: "s1") }] as [@MainActor () async -> Void] {
            relay.log.clear()
            await ask()
            #expect(relay.log.values.contains("download s1"))
        }
    }

    @Test func leavingAHotspotForWiFiLetsVideosComeDown() async throws {
        let path = SimulatedNetworkPath()
        let store = Relay().store(networkPath: path)
        store.isLowPowerMode = { false }
        path.send(NetworkPathStatus(satisfied: true, isExpensive: true))
        try await until { store.networkPath?.isExpensive == true }
        #expect(!store.downloadsVideosByItself)
        path.send(NetworkPathStatus(satisfied: true))
        try await until { store.downloadsVideosByItself }
        path.send(NetworkPathStatus(satisfied: false))
        try await until { !store.downloadsVideosByItself }
    }

    @Test func automaticMachineRefreshesDontRaiseAlerts() async {
        // The relay doesn't answer `/v1/machines` here: a failure.
        let store = Relay().store()
        await store.refreshMachines()
        #expect(store.lastError == nil)
        await store.refreshMachines(reportErrors: true)
        #expect(store.lastError != nil)
    }

    // MARK: A delivery the agent may already have

    /// The relay refuses ordinary changes to a message the agent may already have (`pendingMessageService.ts`):
    /// sending it again and removing it go through its delivery resolutions, as in RN.
    @Test func aMessageTheAgentMayHaveIsSentAgainOrRemovedThroughItsDeliveryResolutions() async throws {
        let (relay, store) = try await openSession(pending: [Relay.uncertainPendingRow("p1"), Relay.uncertainPendingRow("p2")])
        #expect(store.pendingQueues["s1"]?.map(\.state) == [.uncertain(reason: "delivery_outcome_uncertain"),
                                                            .uncertain(reason: "delivery_outcome_uncertain")])

        await store.sendPendingAgain("p1", in: "s1")
        await store.removePending("p2", in: "s1")
        let copy = PendingMessage.sentAsNewLocalId(sessionId: "s1", localId: "p1")
        try await until { store.pendingQueues["s1"]?.map(\.localId) == [copy, "p2"] }

        #expect(store.lastError == nil)
        #expect(relay.log.values.filter { $0.hasPrefix("pending ") } == ["pending send-as-new p1", "pending dismiss p2"])
        // The copy waits in line as a new message; the original is hidden and the removed one kept as discarded.
        #expect(store.pendingQueues["s1"]?.map(\.state) == [.queued, .discarded])
    }

    /// A message sent from here that the relay sends again as new (from a tap here or elsewhere, or
    /// the runner's own recovery) or that is removed from the line leaves no "Queued" bubble behind.
    @Test func aMessageSentFromHereThatIsReplacedOrRemovedLeavesNoBubbleBehind() async throws {
        let (relay, store) = try await openSession()
        let ownBubbles = {
            store.transcripts["s1"]?.items.compactMap { item -> String? in
                if case .userText(let user) = item, user.isPending { user.localId } else { nil }
            } ?? []
        }
        #expect(await store.send("hola", to: "s1"))
        #expect(await store.send("sigue", to: "s1"))
        let sent = ownBubbles()
        try #require(sent.count == 2)
        relay.pendingRows = [Relay.uncertainPendingRow(sent[0]), Relay.queuedPendingRow(sent[1])]
        store.refreshPending("s1")
        try await until { store.pendingQueues["s1"]?.count == 2 }

        await store.sendPendingAgain(sent[0], in: "s1")
        await store.removePending(sent[1], in: "s1")
        let copy = PendingMessage.sentAsNewLocalId(sessionId: "s1", localId: sent[0])
        try await until { store.pendingQueues["s1"]?.map(\.localId) == [copy] }

        #expect(store.lastError == nil)
        // Only the copy is left, in line; neither original keeps a bubble of its own.
        #expect(ownBubbles() == [])
    }

    /// A message sent from here that left the line without reaching the conversation (the runner
    /// stopped while taking it) says so, and can be deleted or sent again, instead of showing
    /// "Queued" with no way to act on it until the app is closed.
    @Test func aMessageSentFromHereThatLeftTheLineWithoutReachingTheConversationIsNotDelivered() async throws {
        let (relay, store) = try await openSession()
        let ownBubbles = {
            store.transcripts["s1"]?.items.compactMap { item -> String? in
                if case .userText(let user) = item, user.isPending { user.localId } else { nil }
            } ?? []
        }
        #expect(await store.send("Pregúntale a Cristóbal", to: "s1"))
        #expect(await store.send("y a Danny", to: "s1"))
        let sent = ownBubbles()
        try #require(sent.count == 2)
        try await until { store.pendingQueues["s1"]?.count == 2 }
        // Waiting in line is not "not delivered".
        #expect(store.undeliveredSends.isEmpty)

        // Both leave the line; neither reached the conversation.
        relay.pendingRows = []
        store.refreshPending("s1")
        try await until { store.undeliveredSends == Set(sent) }

        store.discardUndeliveredSend(sent[1], in: "s1")
        #expect(await store.sendUndeliveredAgain(sent[0], in: "s1"))

        #expect(store.lastError == nil)
        // One bubble is left: the copy just sent, waiting in line again.
        let left = ownBubbles()
        #expect(left.count == 1 && !sent.contains(left[0]))
        #expect(store.undeliveredSends.isEmpty)
        #expect(relay.log.values.filter { $0 == "send" }.count == 3)
        #expect(store.transcripts["s1"]?.items.contains { item in
            if case .userText(let user) = item { user.isPending && user.text == "Pregúntale a Cristóbal" } else { false }
        } == true)
    }

    /// A window says what it shows from its selection and may say it again. That must not hold the
    /// conversation open twice: once the window leaves it, it is closed (nothing read for it, and
    /// nothing marked read behind the list).
    @Test func aConversationAWindowShowedTwiceClosesWhenThatWindowLeavesIt() async throws {
        let (relay, store) = try await openSession()
        store.show("s1", in: window)
        store.show(nil, in: window)
        relay.log.clear()
        await store.handleUpdate(["t": "new-message", "sid": "s1", "message": ["id": "m3", "seq": 3, "createdAt": 3000, "contentOmitted": true]])
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relay.log.values.contains { $0.hasPrefix("messages") })
    }

    /// The same conversation in two windows (Mac, iPad): one leaving it doesn't stop the other's.
    @Test func aConversationInTwoWindowsStaysLiveUntilBothLeaveIt() async throws {
        let (relay, store) = try await openSession()
        let second = UUID()
        store.show("s1", in: second)
        store.show(nil, in: window)
        relay.log.clear()
        await store.handleUpdate(["t": "new-message", "sid": "s1", "message": ["id": "m3", "seq": 3, "createdAt": 3000, "contentOmitted": true]])
        try await until { relay.log.values.contains("messages after=2") }
    }

    @MainActor private func openSession(pending: [JSONValue] = []) async throws -> (Relay, HappierStore) {
        let relay = Relay()
        let store = relay.store()
        relay.sessionRows = [try relay.sessionRow(id: "s1", seq: 2)]
        relay.pendingRows = pending
        await store.refreshSessions()
        store.show("s1", in: window)
        try await until { store.transcripts["s1"]?.isLoaded == true && !store.loadingTranscripts.contains("s1") }
        try await until { store.pendingQueues["s1"]?.count == pending.count && !store.loadingTranscripts.contains("s1") }
        try await Task.sleep(for: .milliseconds(200))
        return (relay, store)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}

// MARK: - Harness

@MainActor private func observeOpenRequest(_ store: HappierStore, _ log: EventLog) {
    withObservationTracking { _ = store.openRequest } onChange: { log.add("open") }
}

@MainActor private func userTexts(_ store: HappierStore, _ id: String) -> [String] {
    (store.transcripts[id]?.items ?? []).compactMap { if case .userText(let text) = $0 { text.text } else { nil } }
}

@MainActor private func agentTexts(_ store: HappierStore, _ id: String) -> [String] {
    (store.transcripts[id]?.items ?? []).compactMap { if case .agentText(let text) = $0 { text.text } else { nil } }
}

@MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

/// The system's network path monitor, driven by the test.
final class SimulatedNetworkPath: NetworkPathMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable (NetworkPathStatus) -> Void)?
    func start(_ onChange: @escaping @Sendable (NetworkPathStatus) -> Void) { lock.withLock { self.onChange = onChange } }
    func cancel() { lock.withLock { onChange = nil } }
    func send(_ status: NetworkPathStatus) { lock.withLock { onChange }?(status) }
    func send(satisfied: Bool) { send(NetworkPathStatus(satisfied: satisfied)) }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ event: String) { lock.withLock { items.append(event) } }
    func clear() { lock.withLock { items.removeAll() } }
    var values: [String] { lock.withLock { items } }
}

/// The relay and the machine behind it, as the store sees them.
private final class Relay: @unchecked Sendable {
    let keys = try! AccountKeys(masterSecret: Data(0..<32))
    let log = EventLog()
    private let dataKey = Data(repeating: 9, count: 32)
    private let lock = NSLock()
    private var state = (sessionRows: [JSONValue](), messageTexts: ["m1": "hola", "m2": "adios"],
                         writtenTask: AgentTask?.none, writtenTitle: String?.none, agentTransitionCall: JSONValue?.none,
                         writtenMetadata: JSONValue?.none, supportsAgentIdentity: false, pendingRows: [JSONValue](),
                         machinesWithSearchOn: Set<String>(), machinesOnline: true, switchRequests: [JSONValue](),
                         servesMachineList: false, terminalResponse: JSONValue?.none, agentReply: JSONValue?.none,
                         transitionResult: ["type": "accepted"] as JSONValue, machineModels: JSONValue?.none, composeAnswers: [String: JSONValue](), composeRequests: [JSONValue](),
                         terminalLaunch: JSONValue?.none)

    var sessionRows: [JSONValue] {
        get { lock.withLock { state.sessionRows } }
        set { lock.withLock { state.sessionRows = newValue } }
    }
    var messageTexts: [String: String] {
        get { lock.withLock { state.messageTexts } }
        set { lock.withLock { state.messageTexts = newValue } }
    }
    /// The session's server pending queue (`GET /v2/sessions/s1/pending`).
    var pendingRows: [JSONValue] {
        get { lock.withLock { state.pendingRows } }
        set { lock.withLock { state.pendingRows = newValue } }
    }
    /// Machines whose daemon has message search on (the others answer that it's off).
    var machinesWithSearchOn: Set<String> {
        get { lock.withLock { state.machinesWithSearchOn } }
        set { lock.withLock { state.machinesWithSearchOn = newValue } }
    }
    /// Whether `/v1/machines` answers (otherwise the listing fails, as some tests need).
    var servesMachineList: Bool {
        get { lock.withLock { state.servesMachineList } }
        set { lock.withLock { state.servesMachineList = newValue } }
    }
    var machinesOnline: Bool {
        get { lock.withLock { state.machinesOnline } }
        set { lock.withLock { state.machinesOnline = newValue } }
    }
    /// The agent's reply after "hola" / "adios", as the relay holds it now (row `m3`, seq 3).
    var agentReply: JSONValue? {
        get { lock.withLock { state.agentReply } }
        set { lock.withLock { state.agentReply = newValue } }
    }
    /// The models m1's daemon lists for an agent (`capabilities.invoke` → `probeModels`); nil: its
    /// probe timed out, as when it can't reach the provider.
    var composeRequests: [JSONValue] { lock.withLock { state.composeRequests } }
    /// What each machine answers to `daemon.message.compose`; the others' CLIs predate it.
    var composeAnswers: [String: JSONValue] {
        get { lock.withLock { state.composeAnswers } }
        set { lock.withLock { state.composeAnswers = newValue } }
    }
    var machineModels: JSONValue? {
        get { lock.withLock { state.machineModels } }
        set { lock.withLock { state.machineModels = newValue } }
    }
    /// What `daemon.terminal.ensure` was asked on `m1`.
    var terminalLaunch: JSONValue? { lock.withLock { state.terminalLaunch } }
    var switchRequests: [JSONValue] { lock.withLock { state.switchRequests } }
    /// The body of the last `POST /v1/auth/response`.
    var terminalResponse: JSONValue? { lock.withLock { state.terminalResponse } }
    var writtenTask: AgentTask? { lock.withLock { state.writtenTask } }
    var writtenTitle: String? { lock.withLock { state.writtenTitle } }
    var agentTransitionCall: JSONValue? { lock.withLock { state.agentTransitionCall } }
    var writtenMetadata: JSONValue? { lock.withLock { state.writtenMetadata } }
    /// What the daemon answers a switch (`SessionAgentTransitionResultV1`).
    var transitionResult: JSONValue {
        get { lock.withLock { state.transitionResult } }
        set { lock.withLock { state.transitionResult = newValue } }
    }
    /// Whether the machine's daemon takes an agent identity in a switch; false is an older daemon.
    var supportsAgentIdentity: Bool {
        get { lock.withLock { state.supportsAgentIdentity } }
        set { lock.withLock { state.supportsAgentIdentity = newValue } }
    }
    private var machineKey: Data { keys.content.secretKey }
    private var cipher: ContentCipher { .aesGCM(key: dataKey) }

    /// `directory`: the device's cache folder, to start the app again on what an earlier store kept.
    @MainActor func store(networkPath: NetworkPathMonitor? = nil, credentials: Credentials? = nil, directory: URL? = nil) -> HappierStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RelayURLProtocol.self]
        RelayURLProtocol.relay = self
        let api = HappierAPI(server: URL(string: "https://relay.invalid")!, token: "t", session: URLSession(configuration: configuration))
        let store = HappierStore(server: URL(string: "https://relay.invalid")!)
        let directory = directory ?? FileManager.default.temporaryDirectory.appending(path: "store-flow-\(UUID().uuidString)")
        store.installForTesting(api: api, keys: keys, snapshotDirectory: directory, networkPath: networkPath,
                                credentials: credentials) { [self] event, payload in
            try socketAck(event, payload)
        }
        return store
    }

    @MainActor func loadTaskAndAgent(into store: HappierStore) async {
        await store.refreshTasks()
        await store.refreshAgentProfiles()
        #expect(store.task(id: "t1") != nil && store.agentProfile(id: "a-mateo") != nil)
    }

    func sessionRow(id: String, seq: Int, metadata extra: [String: JSONValue] = [:], metadataVersion: Int = 3) throws -> JSONValue {
        let envelope = try HappierCrypto.sealDataKeyEnvelope(dataKey, recipientPublicKey: keys.content.publicKey)
        let metadata: [String: JSONValue] = ["path": "/tmp/radar", "machineId": "m1", "flavor": "codex"]
        return [
            "id": .string(id), "seq": .number(Double(seq)), "createdAt": 1, "updatedAt": 2, "active": true, "activeAt": 1,
            "encryptionMode": "e2ee", "dataEncryptionKey": .string(envelope.base64EncodedString()),
            "metadata": .string(try cipher.encryptBase64(.object(metadata.merging(extra) { $1 }))),
            "metadataVersion": .number(Double(metadataVersion)), "agentState": .null, "agentStateVersion": 1,
        ]
    }

    private func messageRow(id: String, seq: Int, record: JSONValue? = nil, localId: String? = nil) throws -> JSONValue {
        let record = record ?? ["role": "user", "content": ["type": "text", "text": .string(messageTexts[id] ?? "")]]
        return ["id": .string(id), "seq": .number(Double(seq)), "createdAt": .number(Double(seq * 1000)),
                "localId": localId.map(JSONValue.string) ?? .null,
                "content": ["t": "encrypted", "c": .string(try cipher.encryptBase64(record))]]
    }

    // MARK: Socket

    private func socketAck(_ event: String, _ payload: JSONValue) throws -> [JSONValue] {
        if event == "rpc-call", let method = payload["method"]?.stringValue, let separator = method.firstIndex(of: ":") {
            let machine = String(method[..<separator])
            switch method[method.index(after: separator)...] {
            case "daemon.message.compose":
                log.add("compose \(machine): \(payload["params"]?["draft"]?.stringValue ?? "-")")
                lock.withLock { state.composeRequests.append(payload["params"] ?? .null) }
                guard let answer = lock.withLock({ state.composeAnswers[machine] }) else {
                    return [["ok": false, "error": "RPC method not available", "errorCode": "RPC_METHOD_NOT_AVAILABLE"]]
                }
                return [["ok": true, "result": answer]]
            case "daemon.memory.search":
                log.add("search \(machine)")
                guard lock.withLock({ state.machinesWithSearchOn.contains(machine) }) else {
                    return [["ok": true, "result": ["v": 2, "ok": false, "errorCode": "memory_disabled", "error": "memory_disabled"]]]
                }
                let shared: JSONValue = ["sessionId": "s1", "seq": 2, "createdAtMs": 2000, "role": "user", "score": 1,
                                         "snippet": [["text": "the relay", "match": true]], "session": ["title": "Radar", "agent": "codex"]]
                let only: JSONValue = ["sessionId": "s9", "seq": 7, "createdAtMs": 9000, "role": "assistant", "score": 2,
                                       "snippet": [["text": "relay notes", "match": true]], "session": ["title": .null, "agent": .null]]
                let mini = machine == "m2"
                return [["ok": true, "result": [
                    "v": 2, "ok": true, "nextCursor": mini ? "o:20" : .null,
                    "coverage": ["messageCount": 2, "sessionCount": 1, "knownSessionCount": 4, "pendingSessionCount": mini ? 1 : 0,
                                 "backfillComplete": .bool(!mini)],
                    "hits": mini ? [shared, only] : [shared],
                ]]]
            case "daemon.memory.messageSearch.status":
                let on = lock.withLock { state.machinesWithSearchOn.contains(machine) }
                return [["ok": true, "result": ["v": 1, "enabled": .bool(on), "state": on ? "indexing" : "off", "coverage": .null, "indexBytes": on ? 4096 : .null]]]
            case "daemon.memory.messageSearch.set":
                let params = payload["params"] ?? .null
                let on = params["enabled"]?.boolValue == true
                lock.withLock {
                    state.switchRequests.append(params)
                    if on { state.machinesWithSearchOn.insert(machine) } else { state.machinesWithSearchOn.remove(machine) }
                }
                return [["ok": true, "result": ["v": 1, "enabled": .bool(on), "state": on ? "indexing" : "off", "coverage": .null,
                                                 "indexBytes": on ? 4096 : .null]]]
            default: break
            }
        }
        switch event {
        case "rpc-call" where payload["method"]?.stringValue?.hasSuffix(":daemon.bulkTransfer.download.init") == true:
            log.add("download " + (payload["method"]?.stringValue?.split(separator: ":").first.map(String.init) ?? ""))
            return [["ok": true, "result": ["success": false, "error": "not here"]]]
        case "rpc-call" where payload["method"]?.stringValue?.hasPrefix("m1:spawn-happy-session") == true:
            log.add("spawn")
            sessionRows = [try sessionRow(id: "s-new", seq: 0)]
            return [["ok": true, "result": ["type": "success", "sessionId": "s-new"]]]
        case "rpc-call" where payload["method"]?.stringValue == "m1:capabilities.detect":
            // `capabilities.ts`: an older daemon reports only the permission-intent support.
            var data: [String: JSONValue] = ["supportsInputPermissionIntent": true]
            if supportsAgentIdentity { data["supportsAgentIdentity"] = true }
            return [["ok": true, "result": ["protocolVersion": 1, "results": [
                "tool.sessionAgentTransition": ["ok": true, "checkedAt": 1, "data": .object(data)],
            ]]]]
        case "rpc-call" where payload["method"]?.stringValue == "m1:capabilities.invoke":
            // `capabilities.ts` (`invokeCliProbeMethod`): the list, or the probe's failure.
            guard let models = machineModels else {
                return [["ok": true, "result": ["ok": false, "error": ["code": "preflight-catalog-unavailable", "message": "Native catalog probe timed out"]]]]
            }
            return [["ok": true, "result": ["ok": true, "result": ["source": "dynamic", "availableModels": models]]]]
        case "rpc-call" where payload["method"]?.stringValue == "m1:daemon.terminal.ensure":
            // `rpcHandlers.terminal.ts`: a shell under the key, here one that only prints its prompt.
            lock.withLock { state.terminalLaunch = payload["params"] }
            return [["ok": true, "result": ["ok": true, "terminalId": "t1", "reused": false]]]
        case "rpc-call" where payload["method"]?.stringValue == "m1:daemon.terminal.stream.read":
            let unread = payload["params"]?["cursor"]?.intValue == 0
            return [["ok": true, "result": ["ok": true, "terminalId": "t1", "events": unread ? [["t": "data", "data": "radar $ "]] : [],
                                             "nextCursor": 1, "done": false]]]
        case "rpc-call" where payload["method"]?.stringValue == "m1:session.agentTransition":
            // The relay's check (`rpcHandler.ts`): a session write without its proof is refused.
            log.add("transition")
            lock.withLock { state.agentTransitionCall = payload }
            guard payload["authorization"]?["kind"] == "session.write" else { return [["ok": false, "error": "Forbidden", "errorCode": "RPC_FORBIDDEN"]] }
            return [["ok": true, "result": transitionResult]]
        case "update-metadata":
            let ciphertext = payload["metadata"]?.stringValue ?? ""
            let written = try? cipher.decryptBase64(ciphertext)
            log.add(written?["summary"] != nil ? "title" : "metadata")
            lock.withLock {
                state.writtenTitle = written?["summary"]?["text"]?.stringValue
                state.writtenMetadata = written
            }
            return [["result": "success", "version": 4, "metadata": .string(ciphertext)]]
        default:
            return [["ok": false, "error": "not simulated"]]
        }
    }

    // MARK: HTTP

    func respond(_ request: URLRequest, body: Data) throws -> (Int, JSONValue) {
        let path = request.url!.path
        let query = Dictionary((URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { $1 })
        switch (request.httpMethod ?? "GET", path) {
        case ("GET", "/v1/kv") where query["prefix"] == AgentTask.kvPrefix:
            let task = TaskScheduledStartTests.task()
            return (200, ["items": [["key": "task/t1", "value": .string(try task.sealed(machineKey: machineKey)), "version": 1]]])
        case ("GET", "/v1/kv") where query["prefix"] == AgentProfile.kvPrefix:
            let agent = AgentProfile(id: "a-mateo", name: "Mateo", providerId: "codex", account: .init(label: ""))
            return (200, ["items": [["key": "agentprofile/a-mateo", "value": .string(try agent.sealed(machineKey: machineKey)), "version": 1]]])
        case ("GET", "/v1/kv"):
            return (200, ["items": []])
        case ("POST", "/v1/kv"):
            log.add("task")
            let mutation = try JSONValue.parse(body)["mutations"]?[0]
            if let value = mutation?["value"]?.stringValue {
                lock.withLock { state.writtenTask = AgentTask.open(value, machineKey: machineKey) }
            }
            return (200, ["success": true, "results": [["key": mutation?["key"] ?? .null, "version": 2]]])
        case ("GET", "/v1/machines") where servesMachineList:
            let plain = Data(#"{"t":"plain"}"#.utf8).base64EncodedString()
            let now = Date().timeIntervalSince1970 * 1000
            let row = { (id: String, name: String) -> JSONValue in
                ["id": .string(id), "active": .bool(self.machinesOnline), "activeAt": .number(self.machinesOnline ? now : 1),
                 "dataEncryptionKey": .string(plain),
                 "metadata": .string(Data(#"{"t":"plain","v":{"displayName":"\#(name)"}}"#.utf8).base64EncodedString())]
            }
            return (200, [row("m1", "Alpha"), row("m2", "Mac mini")])
        case ("GET", "/v1/machines/m1"):
            let plain = Data(#"{"t":"plain"}"#.utf8).base64EncodedString()
            return (200, ["machine": ["id": "m1", "active": true, "dataEncryptionKey": .string(plain)]])
        case ("GET", let path) where path.hasPrefix("/v3/connect/provider-account-usage/"):
            // `r-codex` is Codex's account; any other record is a Claude account (`r-julian` read last).
            let provider = path.hasSuffix("r-codex") ? "codex" : "claude"
            let fetchedAtMs = path.hasSuffix("r-julian") ? 3_000 : provider == "codex" ? 2_000 : 1_000
            let snapshot: JSONValue = ["v": 1, "providerId": .string(provider), "fetchedAtMs": .number(Double(fetchedAtMs)),
                                       "staleAfterMs": 300_000, "meters": [["meterId": "session", "utilizationPct": 40]]]
            return (200, ["content": ["t": "plain", "v": snapshot]])
        case ("GET", "/v2/changes"):
            // The cursor is gone: the list is read again in full.
            return (410, ["error": "cursor-expired"])
        case ("GET", "/v2/cursor"):
            return (200, ["cursor": 1])
        case ("GET", "/v2/sessions"):
            log.add("sessions")
            return (200, ["sessions": .array(sessionRows)])
        case ("POST", let path) where path.hasPrefix("/v2/sessions/") && path.hasSuffix("/pending"):
            log.add("send")
            // The relay keeps what it accepted in line until the agent takes it.
            if let localId = (try? JSONDecoder().decode(JSONValue.self, from: body))?["localId"]?.stringValue,
               !pendingRows.contains(where: { $0["localId"]?.stringValue == localId }) {
                pendingRows.append(Self.queuedPendingRow(localId))
            }
            return (200, ["ok": true])
        case ("GET", let path) where path.hasSuffix("/pending"):
            return (200, ["pending": .array(pendingRows)])
        case (let method, let path) where path.hasPrefix("/v2/sessions/s1/pending/"):
            return pendingMutation(method, String(path.dropFirst("/v2/sessions/s1/pending/".count)))
        case ("GET", "/v1/sessions/s1/messages"):
            var rows = [try messageRow(id: "m1", seq: 1), try messageRow(id: "m2", seq: 2)]
            if let reply = agentReply { rows.append(try messageRow(id: "m3", seq: 3, record: reply, localId: reply["meta"]?["happierStreamSegmentV1"]?["segmentLocalId"]?.stringValue)) }
            if let after = query["afterSeq"].flatMap(Int.init) {
                log.add("messages after=\(after)" + (query["limit"].map { " limit=\($0)" } ?? ""))
                let newer = rows.filter { ($0["seq"]?.intValue ?? 0) > after }
                return (200, ["messages": .array(Array(newer.prefix(query["limit"].flatMap(Int.init) ?? newer.count))), "hasMore": false])
            }
            if let before = query["beforeSeq"].flatMap(Int.init) {
                log.add("messages before=\(before)")
                return (200, ["messages": .array(rows.filter { ($0["seq"]?.intValue ?? 0) < before }.reversed()), "hasMore": false])
            }
            log.add("messages latest")
            return (200, ["messages": .array(rows.reversed()), "hasMore": false])
        case ("GET", "/v1/account/encryption"):
            return (200, ["mode": "plain"])
        case ("GET", "/v1/auth/request/status"):
            log.add("terminal status")
            return (200, ["status": "pending", "supportsV2": true, "supportsTokenOnly": true])
        case ("POST", "/v1/auth/response"):
            log.add("terminal approve")
            lock.withLock { state.terminalResponse = try? JSONValue.parse(body) }
            return (200, ["success": true])
        default:
            return (404, ["error": "not simulated"])
        }
    }

    // MARK: Pending queue

    static func queuedPendingRow(_ localId: String) -> JSONValue {
        let record: JSONValue = ["role": "user", "content": ["type": "text", "text": .string("mensaje \(localId)")]]
        return ["localId": .string(localId), "content": ["t": "plain", "v": record], "status": "queued", "position": 2,
                "createdAt": 1, "updatedAt": 1, "deliveryStatus": ["status": "queued"]]
    }

    static func uncertainPendingRow(_ localId: String) -> JSONValue {
        let record: JSONValue = ["role": "user", "content": ["type": "text", "text": .string("mensaje \(localId)")]]
        return ["localId": .string(localId), "content": ["t": "plain", "v": record], "status": "queued", "position": 1,
                "createdAt": 1, "updatedAt": 1, "deliveryState": "blocked", "deliveryBlockedReason": "delivery_outcome_uncertain",
                "deliveryStatus": ["status": "blocked", "reason": "delivery_outcome_uncertain"]]
    }

    /// `pendingMessageService.ts`: once the agent may have a message, only its delivery resolutions
    /// apply (`delivery/send-as-new`, `delivery/dismiss`); an ordinary change or delete is refused.
    private func pendingMutation(_ method: String, _ rest: String) -> (Int, JSONValue) {
        let parts = rest.split(separator: "/").map(String.init)
        guard let localId = parts.first, let index = pendingRows.firstIndex(where: { $0["localId"]?.stringValue == localId }) else {
            return (404, ["error": "not-found"])
        }
        let row = pendingRows[index]
        let mayHaveArrived = row["status"] == "queued" && row["deliveryStatus"]?["status"] == "blocked"
            && ["delivery_outcome_uncertain", "ambiguous_terminal_delivery", "unknown"].contains(row["deliveryStatus"]?["reason"]?.stringValue ?? "")
        func discarded(_ reason: String) -> JSONValue {
            var object = row.objectValue ?? [:]
            object["status"] = "discarded"
            object["deliveryState"] = .null
            object["deliveryBlockedReason"] = .null
            object["discardedAt"] = 2
            object["discardedReason"] = .string(reason)
            object["deliveryStatus"] = ["status": "discarded", "reason": .string(reason)]
            return .object(object)
        }
        switch (method, Array(parts.dropFirst())) {
        case ("POST", ["delivery", "send-as-new"]) where mayHaveArrived:
            log.add("pending send-as-new \(localId)")
            var copy = row.objectValue ?? [:]
            copy["localId"] = .string(PendingMessage.sentAsNewLocalId(sessionId: "s1", localId: localId))
            copy["position"] = 9
            copy["deliveryState"] = .null
            copy["deliveryBlockedReason"] = .null
            copy["deliveryStatus"] = ["status": "queued"]
            pendingRows[index] = discarded("resent_as_new")
            pendingRows.insert(.object(copy), at: 0)
            return (200, ["ok": true, "didWrite": true])
        case ("POST", ["delivery", "dismiss"]) where mayHaveArrived:
            log.add("pending dismiss \(localId)")
            pendingRows[index] = discarded("dismissed_uncertain")
            return (200, ["ok": true, "didDismiss": true])
        case ("POST", let tail) where tail.first == "delivery":
            return (409, ["error": "delivery-settlement-conflict"])
        case ("DELETE", []) where mayHaveArrived:
            log.add("pending delete \(localId)")
            return (409, ["error": "delivery-settlement-conflict"])
        case ("DELETE", []):
            log.add("pending delete \(localId)")
            pendingRows.remove(at: index)
            return (200, ["ok": true])
        case ("PATCH", ["action"]) where mayHaveArrived:
            log.add("pending action \(localId)")
            return (409, ["error": "action-conflict"])
        default:
            return (404, ["error": "not simulated"])
        }
    }
}

/// HTTP is the simulated boundary; request building and response parsing stay real.
private final class RelayURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var relay: Relay?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
        }
        let (status, json) = (try? Self.relay?.respond(request, body: body)) ?? (500, ["error": "relay failed"])
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? json.encoded()) ?? Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
