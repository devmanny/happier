import Foundation
import Testing
@testable import HappierKit

/// The dictation keyboard types the app's live transcript into any text field: each update deletes
/// back only to where Whisper changed its mind and types the rest.
@Suite struct DictationKeyboardTests {
    private func apply(_ edit: KeyboardTextSync.Edit, to field: inout String) {
        field.removeLast(min(edit.delete, field.count))
        field += edit.insert
    }

    @Test func revisionsReplaceOnlyTheWordsThatChanged() {
        var sync = KeyboardTextSync()
        var field = ""
        apply(sync.edit(take: 1, text: "Hola como", before: field), to: &field)
        #expect(field == "Hola como")
        let edit = sync.edit(take: 1, text: "Hola, ¿cómo estás?", before: field)
        #expect(edit.delete == 5)
        apply(edit, to: &field)
        #expect(field == "Hola, ¿cómo estás?")
    }

    @Test func aTakeAfterAWordStartsWithASpaceButNotBeforePunctuation() {
        var sync = KeyboardTextSync()
        var field = "Te escribo"
        apply(sync.edit(take: 1, text: "mañana", before: field), to: &field)
        #expect(field == "Te escribo mañana")
        apply(sync.edit(take: 2, text: ", sin falta.", before: field), to: &field)
        #expect(field == "Te escribo mañana, sin falta.")
        var fresh = KeyboardTextSync()
        var line = "Listo "
        apply(fresh.edit(take: 3, text: "Gracias", before: line), to: &line)
        #expect(line == "Listo Gracias")
    }

    @Test func anOpeningMarkStartsAWordWithASpace() {
        var sync = KeyboardTextSync()
        var field = "Te escribo"
        apply(sync.edit(take: 1, text: "¿vienes?", before: field), to: &field)
        #expect(field == "Te escribo ¿vienes?")
        var other = KeyboardTextSync()
        var exclaim = "Listo"
        apply(other.edit(take: 2, text: "¡Qué bien!", before: exclaim), to: &exclaim)
        #expect(exclaim == "Listo ¡Qué bien!")
    }

    @Test func aNewTakeNeverDeletesThePreviousOne() {
        var sync = KeyboardTextSync()
        var field = ""
        apply(sync.edit(take: 1, text: "Primero.", before: field), to: &field)
        apply(sync.edit(take: 2, text: "Segundo", before: field), to: &field)
        #expect(field == "Primero. Segundo")
    }

    @Test func afterTheUserEditsItTypesNothingMore() {
        var sync = KeyboardTextSync()
        var field = ""
        apply(sync.edit(take: 1, text: "Hola mundo", before: field), to: &field)
        // The cursor moved or the user typed: what's before it no longer ends with what was typed.
        // The user is fixing the text; anything typed now would land in the middle of it.
        #expect(sync.edit(take: 1, text: "Hola mundo entero", before: "Hola A").isEmpty)
        #expect(sync.stopped)
        #expect(sync.edit(take: 1, text: "Hola mundo entero.", before: "Hola A mundo").isEmpty)
        // The next take types again.
        #expect(sync.edit(take: 2, text: "Sí", before: "Hola A mundo") == .init(delete: 0, insert: " Sí"))
    }

    @Test func afterSendingOnlyWhatIsSaidNextIsTyped() {
        // Dictating on while sending: the field empties, the take goes on. What was typed went
        // with the message; Whisper revising its last words must not type them again.
        var sync = KeyboardTextSync()
        var field = ""
        apply(sync.edit(take: 1, text: "Te mando el mensaje en el siguiente", before: field), to: &field)
        field = ""   // sent
        apply(sync.edit(take: 1, text: "Te mando el mensaje en el siguiente turno", before: field), to: &field)
        #expect(field == "turno")
        apply(sync.edit(take: 1, text: "Te mando el mensaje en el siguiente turno. Otra cosa, ya ves", before: field), to: &field)
        #expect(field == "turno. Otra cosa, ya ves")
    }

    @Test func aRevisionOfTheSentWordsIsNotTypedAgain() {
        var sync = KeyboardTextSync()
        var field = ""
        apply(sync.edit(take: 1, text: "no sé cómo le llames", before: field), to: &field)
        field = ""
        // Whisper changed the sent words and closed the sentence: nothing new was said.
        #expect(sync.edit(take: 1, text: "No sé cómo le llamas.", before: field).isEmpty)
        // A word that grew ("turno" → "turnos") isn't typed half.
        apply(sync.edit(take: 1, text: "No sé cómo le llamas. Pasó de nuevo", before: field), to: &field)
        #expect(field == "Pasó de nuevo")
        // And a second message works the same.
        field = ""
        apply(sync.edit(take: 1, text: "No sé cómo le llamas. Pasó de nuevo, así que no es aislado", before: field), to: &field)
        #expect(field == "así que no es aislado")
        var grown = KeyboardTextSync()
        var other = ""
        apply(grown.edit(take: 2, text: "en el siguiente turno", before: other), to: &other)
        other = ""
        apply(grown.edit(take: 2, text: "en el siguiente turnos y más", before: other), to: &other)
        #expect(other == "y más")
    }

    @Test func aFieldThatReportsNothingIsNotTakenAsSent() {
        var sync = KeyboardTextSync()
        _ = sync.edit(take: 1, text: "hola", before: "")
        #expect(sync.edit(take: 1, text: "hola mundo", before: nil) == .init(delete: 0, insert: " mundo"))
    }

    @Test func aFieldThatShowsOnlyPartOfTheTextIsTrusted() {
        var sync = KeyboardTextSync()
        _ = sync.edit(take: 1, text: "una frase bastante larga", before: "")
        // Some fields report only the last few characters before the cursor.
        let edit = sync.edit(take: 1, text: "una frase bastante largo", before: "larga")
        #expect(edit == .init(delete: 1, insert: "o"))
        #expect(!sync.stopped)
        // And some report nothing at all.
        #expect(sync.edit(take: 1, text: "una frase bastante largo.", before: nil) == .init(delete: 0, insert: "."))
    }

    @Test func theMicrophoneCountsAsOnOnlyWhileTheAppIsAliveAndInStandby() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var status = DictationKeyboard.Status(phase: .ready, standbyUntil: now.addingTimeInterval(120), heartbeat: now.addingTimeInterval(-10))
        #expect(status.microphoneOn(at: now))
        // The app was killed: its heartbeat went stale.
        status.heartbeat = now.addingTimeInterval(-60)
        #expect(!status.microphoneOn(at: now))
        // The standby ran out.
        status.heartbeat = now
        status.standbyUntil = now.addingTimeInterval(-1)
        #expect(!status.microphoneOn(at: now))
        status = DictationKeyboard.Status(phase: .off, standbyUntil: now.addingTimeInterval(120), heartbeat: now)
        #expect(!status.microphoneOn(at: now))
    }

    @Test func aTakeCountsAsListeningOnlyWhileTheAppIsAlive() {
        // iOS killed Happier mid-take: the shared status still says recording. The keyboard showed
        // a red button that heard nothing until tapped off and on.
        let now = Date(timeIntervalSince1970: 1_000_000)
        var status = DictationKeyboard.Status(phase: .recording, take: 3, standbyUntil: now.addingTimeInterval(120), heartbeat: now.addingTimeInterval(-10))
        #expect(status.isListening(at: now))
        status.heartbeat = now.addingTimeInterval(-60)
        #expect(!status.isListening(at: now))
        status = DictationKeyboard.Status(phase: .ready, standbyUntil: now.addingTimeInterval(120), heartbeat: now)
        #expect(!status.isListening(at: now))
    }

    @Test func writingAMessageIsNotListeningAndNeedsALiveApp() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var status = DictationKeyboard.Status(phase: .writing, take: 3, kind: .ask, standbyUntil: now.addingTimeInterval(120), heartbeat: now)
        #expect(status.isWriting(at: now))
        #expect(!status.isListening(at: now))
        #expect(status.microphoneOn(at: now))
        // The app was killed meanwhile: the keys must not wait for it for ever.
        status.heartbeat = now.addingTimeInterval(-60)
        #expect(!status.isWriting(at: now))
    }

    @Test func aStatusLeftByAnEarlierVersionKeepsItsTakeCount() throws {
        // The app goes on counting from it after an update; starting over, the keyboard would take
        // every new take for one it already typed.
        let folder = FileManager.default.temporaryDirectory.appending(path: "keyboard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let channel = DictationKeyboard.Channel(directory: folder)
        let saved = #"{"phase":"ready","take":57,"text":"hola","final":true,"heartbeat":757382400}"#
        try Data(saved.utf8).write(to: folder.appending(path: "status.json"))
        #expect(channel.readStatus()?.take == 57)
        #expect(channel.readStatus()?.kind == nil)
    }

    @Test func statusAndCommandsCrossTheSharedFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "keyboard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DictationKeyboard.Channel(directory: folder)
        let keyboard = DictationKeyboard.Channel(directory: folder)
        let command = DictationKeyboard.Command(action: .start)
        keyboard.send(command)
        #expect(app.readCommand() == command)
        let status = DictationKeyboard.Status(phase: .recording, take: 3, text: "hola", heartbeat: .now, command: command.id)
        app.publish(status)
        #expect(keyboard.readStatus() == status)
        #expect(!DictationKeyboard.Command(action: .start, sent: .now.addingTimeInterval(-30)).isFresh())
        let change = DictationKeyboard.Command(action: .rewrite, draft: .init(text: "voy tarde", earlier: ["dile"]), change: "Shorter")
        keyboard.send(change)
        #expect(app.readCommand() == change)
        #expect(keyboard.readLevel() == nil)
        app.publish(level: 0.42)
        #expect(keyboard.readLevel() == 0.42)
    }
}

/// Which takes the keyboard types: every take from the first one it saw, each once, even when the
/// keyboard was reloaded in between (switching apps, the app opened to start the microphone).
@Suite struct KeyboardTypingTests {
    private func status(_ take: Int, _ text: String, final: Bool = false) -> DictationKeyboard.Status {
        DictationKeyboard.Status(phase: final ? .ready : .recording, take: take, text: text, final: final)
    }

    @Test func aTakeFinishedBeforeTheKeyboardFirstLookedIsNotTyped() {
        var typing = KeyboardTyping()
        #expect(typing.edit(for: status(4, "viejo", final: true), before: "") == nil)
        #expect(typing.edit(for: status(5, "nuevo"), before: "") == .init(delete: 0, insert: "nuevo"))
    }

    @Test func aTakeStillGoingWhenTheKeyboardCameBackIsTypedWhole() {
        var typing = KeyboardTyping()
        // Started from the app; the keyboard sees it on return, words already in.
        #expect(typing.edit(for: status(7, "ya llevo esto"), before: "") == .init(delete: 0, insert: "ya llevo esto"))
    }

    @Test func aTakeDoesNotEndWithThePeriodWhisperAdds() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(2, "x", final: true), before: "")
        // Stopping mid-sentence: Whisper closes it with a period, which the keyboard leaves out.
        #expect(typing.edit(for: status(3, "Estoy escribiendo una frase."), before: "") == .init(delete: 0, insert: "Estoy escribiendo una frase"))
        #expect(typing.edit(for: status(3, "Estoy escribiendo una frase y luego.", final: true), before: "Estoy escribiendo una frase")
            == .init(delete: 0, insert: " y luego"))
        // Questions, exclamations, ellipses and inner periods stay.
        #expect(typing.edit(for: status(4, "Hola. ¿Vienes?", final: true), before: "") == .init(delete: 0, insert: "Hola. ¿Vienes?"))
        #expect(typing.edit(for: status(5, "Pues...", final: true), before: "") == .init(delete: 0, insert: "Pues..."))
    }

    @Test func aTakeTheUserEditedIsLeftForGood() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "x", final: true), before: "")
        #expect(typing.edit(for: status(2, "Busca una Mac"), before: "") == .init(delete: 0, insert: "Busca una Mac"))
        #expect(typing.userTookOver == nil)
        // The user tapped into a word and typed: the take stops typing, for good.
        #expect(typing.edit(for: status(2, "Busca una Mac Studio"), before: "Busca una A") == nil)
        #expect(typing.userTookOver == 2)
        #expect(typing.edit(for: status(2, "Busca una Mac Studio.", final: true), before: "Busca una A") == nil)
        #expect(typing.edit(for: status(3, "Sí."), before: "Busca una A") == .init(delete: 0, insert: " Sí"))
    }

    @Test func aMessageSentMidTakeEndsItAndTheNextWordsStartClean() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "x", final: true), before: "")
        #expect(typing.edit(for: status(2, "Si necesitas que inicie sesión"), before: "") == .init(delete: 0, insert: "Si necesitas que inicie sesión"))
        // Sent: the field is empty. The take is done; the app starts take 3.
        let sent = typing.messageSent(take: 2)
        #expect(sent)
        let again = typing.messageSent(take: 2)
        #expect(!again)
        // Whisper revising the sent words, with the next ones after a pause, types nothing more of
        // take 2: not the sent words again, nor ". Es esa".
        #expect(typing.edit(for: status(2, "Si necesitas que inicies sesión. Es esa"), before: "") == nil)
        #expect(typing.edit(for: status(3, "Es esa"), before: "") == .init(delete: 0, insert: "Es esa"))
    }

    @Test func aTakeThatTypedNothingYetIsNotEndedByAnEmptyField() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "x", final: true), before: "")
        _ = typing.edit(for: status(2, ""), before: "")
        let sent = typing.messageSent(take: 2)
        #expect(!sent)
    }

    @Test func aTakeNeverOpensWithPunctuation() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "x", final: true), before: "")
        #expect(typing.edit(for: status(2, ". Es esa"), before: "") == .init(delete: 0, insert: "Es esa"))
        #expect(typing.edit(for: status(3, ", y luego."), before: "") == .init(delete: 0, insert: "y luego"))
    }

    @Test func itKnowsATakeItLeftIsNotOneItTypes() {
        // Back in the field with the app still recording a take the keyboard left: the red button
        // would listen and type nothing. The keyboard ends that take and starts a new one.
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "x", final: true), before: "")
        _ = typing.edit(for: status(2, "hola"), before: "")
        #expect(!typing.hasLeft(take: 2))
        typing.leave(take: 2)
        #expect(typing.hasLeft(take: 2))
        #expect(!typing.hasLeft(take: 3))
        #expect(!KeyboardTyping().hasLeft(take: 5))
    }

    @Test func aTakeLeftWhenTheKeyboardClosedIsNotTypedOnReturn() {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(8, "hola"), before: "")
        // Switched to another keyboard mid-take: what was heard after that isn't typed on return.
        typing.leave(take: 8)
        #expect(typing.edit(for: status(8, "hola y otras cosas", final: true), before: "hola") == nil)
        #expect(typing.edit(for: status(9, "nuevo"), before: "hola") == .init(delete: 0, insert: " nuevo"))
    }

    @Test func whatIsBeingHeardShowsItsLatestWholeWords() {
        #expect(KeyboardTyping.latestWords(of: "dile que voy tarde", limit: 40) == "dile que voy tarde")
        #expect(KeyboardTyping.latestWords(of: "dile que voy a llegar tarde y que pidan de comer", limit: 20) == "…y que pidan de comer")
    }

    private func said(_ take: Int, _ text: String, _ phase: DictationKeyboard.Status.Phase, asked: String? = nil,
                      kind: DictationKeyboard.TakeKind = .ask) -> DictationKeyboard.Status {
        DictationKeyboard.Status(phase: phase, take: take, kind: kind, text: text, asked: asked, final: phase == .ready)
    }

    /// A field with the keyboard typing in it, as an app has it.
    private struct Field {
        var typing = KeyboardTyping()
        var before = ""
        var after = ""

        init(_ before: String = "", after: String = "") {
            self.before = before
            self.after = after
            _ = typing.edit(for: .init(phase: .ready, take: 1, text: "x", final: true), before: before)
        }

        @discardableResult mutating func hear(_ status: DictationKeyboard.Status, returnTypesALine: Bool = true) -> Bool {
            apply(typing.edit(for: status, before: before, after: after, returnTypesALine: returnTypesALine))
        }

        @discardableResult mutating func undo() -> Bool { apply(typing.undo(before: before, after: after)) }

        var draft: DictationKeyboard.Draft? { typing.draftInField(before: before, after: after) }

        private mutating func apply(_ edit: KeyboardTextSync.Edit?) -> Bool {
            guard let edit else { return false }
            before += after.prefix(edit.forward)
            after.removeFirst(min(edit.forward, after.count))
            before.removeLast(min(edit.delete, before.count))
            before += edit.insert
            return true
        }
    }

    @Test func whatIsSaidToTheAIIsNeverTypedOnlyWhatItWrites() {
        var field = Field("Hola,")
        field.hear(said(2, "dile que voy", .recording))
        field.hear(said(2, "dile que voy tarde", .finishing))
        field.hear(said(2, "dile que voy tarde", .writing))
        #expect(field.before == "Hola,")
        field.hear(said(2, "voy a llegar tarde.", .ready, asked: "dile que voy tarde"))
        // As it was written: a closing period is part of it, not Whisper's guess.
        #expect(field.before == "Hola, voy a llegar tarde.")
        let again = field.hear(said(2, "voy a llegar tarde.", .ready))
        #expect(!again)
        #expect(field.draft == .init(text: "voy a llegar tarde.", earlier: ["dile que voy tarde"]))
        #expect(field.typing.draft?.isWritten == true)
        #expect(field.typing.draft?.canUndo == false)
    }

    @Test func dictatedWordsAreRewrittenInPlaceAsManyTimesAsAsked() {
        var field = Field("Hola", after: " Saludos")
        field.hear(status(2, "este que voy"))
        #expect(field.typing.draft == nil)
        field.hear(status(2, "este que voy tarde", final: true))
        #expect(field.before == "Hola este que voy tarde")
        #expect(field.draft == .init(text: "este que voy tarde"))
        #expect(field.typing.draft?.isWritten == false)

        field.hear(said(3, "voy a llegar tarde", .ready, kind: .rewrite))
        #expect(field.before == "Hola voy a llegar tarde")
        field.hear(said(4, "llego tarde", .ready, asked: "más simple"))
        #expect(field.before == "Hola llego tarde")
        #expect(field.after == " Saludos")
        #expect(field.draft == .init(text: "llego tarde", earlier: ["este que voy tarde", "voy a llegar tarde"]))

        field.undo()
        #expect(field.before == "Hola voy a llegar tarde")
        field.undo()
        // Back to the dictated words: there's nothing before them.
        #expect(field.before == "Hola este que voy tarde")
        #expect(field.typing.draft?.isWritten == false)
        let more = field.undo()
        #expect(!more)
    }

    @Test func editsMadeByHandAreWhatTheAIChangesAndComeBackWithUndo() {
        var field = Field()
        field.hear(said(2, "llego a las cuatro\nvayan pidiendo", .ready, asked: "dile"))
        // The user fixed the hour and left the cursor there.
        field.before = "llego a las cinco"
        field.after = "\nvayan pidiendo"
        #expect(field.draft?.text == "llego a las cinco\nvayan pidiendo")
        field.hear(said(3, "llego a las cinco", .ready))
        #expect(field.before == "llego a las cinco")
        #expect(field.after == "")
        field.undo()
        #expect(field.before == "llego a las cinco\nvayan pidiendo")
    }

    @Test func aFailedChangeLeavesTheTextAlone() {
        var field = Field()
        field.hear(status(2, "voy tarde", final: true))
        let typed = field.hear(said(3, "", .ready, asked: "más simple"))
        #expect(!typed)
        #expect(field.before == "voy tarde")
        #expect(field.draft?.text == "voy tarde")
    }

    @Test func theDraftIsOverOnceItIsSentDeletedOrTheFieldIsAnother() {
        func after(_ before: String, hasText: Bool) -> KeyboardDraft? {
            var field = Field("Hola")
            field.hear(status(2, "voy tarde", final: true))
            field.typing.checkDraft(before: before, after: "", hasText: hasText)
            return field.typing.draft
        }
        #expect(after("Hola voy tarde", hasText: true) != nil)
        #expect(after("Hola voy", hasText: true) != nil)
        #expect(after("", hasText: false) == nil)
        #expect(after("Hola", hasText: true) == nil)
        #expect(after("Otra cosa", hasText: true) == nil)
    }

    @Test func aDraftDoesNotFollowTheKeyboardIntoAnotherConversation() {
        var field = Field()
        field.hear(status(2, "voy tarde", final: true))
        let here = UUID(), there = UUID()
        field.typing.checkDraft(before: "voy tarde", after: "", hasText: true, field: here)
        field.typing.checkDraft(before: "voy muy tarde", after: "", hasText: true, field: here)
        #expect(field.typing.draft != nil)
        // The same words under another identity: the field was only come back to.
        field.typing.checkDraft(before: "voy tarde", after: "", hasText: true, field: there)
        #expect(field.typing.draft != nil)
        field.typing.checkDraft(before: "lo que dejé escrito aquí", after: "", hasText: true, field: here)
        #expect(field.typing.draft == nil)
    }

    @Test func aFieldThatDoesNotSayWhichOneItIsKeepsTheDraft() {
        var typing = KeyboardTyping()
        let field = UUID()
        _ = typing.edit(for: .init(phase: .off, take: 0, final: true), before: "")
        _ = typing.edit(for: .init(phase: .ready, take: 1, text: "Llego tarde", final: true), before: "")
        typing.checkDraft(before: "Llego tarde", after: "", hasText: true, field: field)
        // Edited by hand, and iPadOS says nothing about the field while Happier comes to the front.
        typing.checkDraft(before: "Llego muy tarde", after: "", hasText: true, field: nil)
        #expect(typing.draft != nil)
        // It's still that field's: another one with other words isn't it.
        typing.checkDraft(before: "Llego muy tarde", after: "", hasText: true, field: UUID())
        #expect(typing.draft == nil)
    }

    @Test func aLongTextTheFieldReportsCutIsChangedWhole() {
        let long = (1...60).map { "palabra\($0)" }.joined(separator: " ")
        var typing = Field().typing
        _ = typing.edit(for: said(2, long, .ready, asked: "dile"), before: "")
        let shown = String(long.suffix(200))
        #expect(typing.draftInField(before: shown, after: "")?.text == long)
        #expect(typing.edit(for: said(3, "corto", .ready), before: shown) == .init(delete: long.count, insert: "corto"))

        // Some fields report only the line the cursor is on.
        var lines = Field()
        lines.hear(said(2, "voy a llegar tarde\nvayan pidiendo", .ready, asked: "dile"))
        #expect(lines.typing.draftInField(before: "vayan pidiendo", after: "")?.text == "voy a llegar tarde\nvayan pidiendo")
        #expect(lines.typing.draftInField(before: "pidiendo", after: "")?.text == "pidiendo")
    }

    @Test func whereReturnSendsAMessageIsTypedOnOneLine() {
        var field = Field()
        // A line break typed there would send the first half.
        field.hear(said(2, "ya quedó\nte llegó?\n\nme avisas", .ready), returnTypesALine: false)
        #expect(field.before == "ya quedó, te llegó? me avisas")
    }

    @Test func aMessageLeftWhileItWasBeingWrittenIsNotTypedLater() {
        var field = Field()
        field.hear(said(2, "dile que sí", .writing))
        // The keyboard closed: on return it may be another conversation.
        field.typing.leave(take: 2)
        let typed = field.hear(said(2, "si, claro", .ready))
        #expect(!typed)
    }

    @Test func wordsTypedBeforeTheUserStoppedATakeCanBeChangedToo() {
        var field = Field()
        field.hear(status(2, "voy a llegar tarde hoy"))
        // Deleted a word mid-take: the take ends there.
        field.typing.leave(take: 2)
        field.before = "voy a llegar tarde"
        #expect(field.draft == .init(text: "voy a llegar tarde"))
    }

    @Test func eachTakeIsTypedOnceAcrossKeyboardReloads() throws {
        var typing = KeyboardTyping()
        _ = typing.edit(for: status(1, "hola"), before: "")
        // The keyboard is reloaded mid-take: it carries on from what it had typed.
        var reloaded = try JSONDecoder().decode(KeyboardTyping.self, from: JSONEncoder().encode(typing))
        #expect(reloaded.edit(for: status(1, "hola mundo", final: true), before: "hola") == .init(delete: 0, insert: " mundo"))
        // The same final status again (a second notification): nothing more.
        #expect(reloaded.edit(for: status(1, "hola mundo", final: true), before: "hola mundo") == nil)
    }
}

@Suite struct KeyboardReturnWhenDoneTests {
    private let field = UUID()

    private func status(_ phase: DictationKeyboard.Status.Phase, take: Int = 4, kind: DictationKeyboard.TakeKind? = .ask, text: String = "",
                        final: Bool = false, error: String? = nil) -> DictationKeyboard.Status {
        .init(phase: phase, take: take, kind: kind, text: text, final: final, heartbeat: .now, error: error)
    }

    private func tapped() -> KeyboardReturnWhenDone {
        var key = KeyboardReturnWhenDone()
        key.tapped(during: 4, field: field)
        return key
    }

    private func presses(_ key: inout KeyboardReturnWhenDone, _ status: DictationKeyboard.Status, field: UUID?) -> Bool {
        key.shouldPress(status, field: field)
    }

    @Test func itWaitsForTheMessageAndIsPressedOnce() {
        var key = tapped()
        for phase in [DictationKeyboard.Status.Phase.recording, .finishing, .writing] {
            #expect(!presses(&key, status(phase, text: "dile que llego tarde"), field: field))
            #expect(key.isWaiting)
        }
        let written = status(.ready, text: "voy a llegar tarde", final: true)
        #expect(presses(&key, written, field: field))
        #expect(!key.isWaiting)
        // The app says the same again with every heartbeat.
        #expect(!presses(&key, written, field: field))
    }

    @Test func aDictationIsSentOnceItsLastWordsAreTyped() {
        var key = tapped()
        #expect(!presses(&key, status(.finishing, kind: nil, text: "ya voy"), field: field))
        #expect(presses(&key, status(.ready, kind: nil, text: "ya voy para allá", final: true), field: field))
    }

    @Test func nothingIsSentWhenTheMessageWasNotWritten() {
        // What was in the field before would go out instead of what was asked for.
        var failed = tapped()
        #expect(!presses(&failed, status(.ready, final: true, error: "No connection"), field: field))
        #expect(!failed.isWaiting)
        var unheard = tapped()
        #expect(!presses(&unheard, status(.ready, final: true), field: field))
        #expect(!unheard.isWaiting)
        // The microphone was taken halfway: part of what was said isn't there.
        var cut = tapped()
        #expect(!presses(&cut, status(.ready, kind: nil, text: "ya voy", final: true, error: "The microphone was taken"), field: field))
    }

    @Test func nothingIsSentInAnotherField() {
        var key = tapped()
        #expect(!presses(&key, status(.ready, text: "voy a llegar tarde", final: true), field: UUID()))
        #expect(!key.isWaiting)
        // A field that doesn't say which one it is can't be told from the one it was tapped in.
        var unnamed = tapped()
        #expect(presses(&unnamed, status(.ready, text: "voy a llegar tarde", final: true), field: nil))
    }

    @Test func anotherTakeOrAnEditLetsGoOfIt() {
        var key = tapped()
        #expect(!presses(&key, status(.ready, take: 5, text: "otra cosa", final: true), field: field))
        #expect(!key.isWaiting)
        var cancelled = tapped()
        cancelled.cancel()
        #expect(!presses(&cancelled, status(.ready, text: "voy a llegar tarde", final: true), field: field))
    }
}

/// Tapping the microphone with it off opens Happier to turn it on; back in the app you were typing
/// in, the take starts by itself: the tap already asked for it.
@Suite struct KeyboardAutoStartTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    private func starts(_ start: inout KeyboardAutoStart, after seconds: TimeInterval, on: Bool = true, listening: Bool = false) -> Bool {
        start.shouldStart(at: now.addingTimeInterval(seconds), microphoneOn: on, listening: listening)
    }

    @Test func theTakeStartsOnceTheMicrophoneIsOnWhenYouComeBack() {
        var start = KeyboardAutoStart()
        start.opened(at: now)
        let turningOn = starts(&start, after: 3, on: false)
        let on = starts(&start, after: 8)
        let again = starts(&start, after: 9)
        #expect(!turningOn)
        #expect(on)
        #expect(!again)
    }

    @Test func aTapLongAgoStartsNothing() {
        var start = KeyboardAutoStart()
        start.opened(at: now)
        let late = starts(&start, after: 180)
        #expect(!late)
        #expect(start.requested == nil)
    }

    @Test func aTakeAlreadyListeningOrAStopCancelsIt() {
        var listening = KeyboardAutoStart()
        listening.opened(at: now)
        let whileListening = starts(&listening, after: 5, listening: true)
        #expect(!whileListening)
        #expect(listening.requested == nil)
        var cancelled = KeyboardAutoStart()
        cancelled.opened(at: now)
        cancelled.cancel()
        let afterCancel = starts(&cancelled, after: 5)
        #expect(!afterCancel)
    }

    @Test func aLeftTakeIsWaitedOutThenANewOneStarts() {
        var start = KeyboardAutoStart()
        start.opened(at: now, waitingOut: 7)
        // Take 7 is finishing: wait.
        let finishing = start.shouldStart(at: now.addingTimeInterval(1), microphoneOn: true, listening: true, take: 7)
        #expect(!finishing)
        #expect(start.requested != nil)
        let done = start.shouldStart(at: now.addingTimeInterval(2), microphoneOn: true, listening: false, take: 7)
        #expect(done)
        // Another take listening (the user tapped) settles it.
        var tapped = KeyboardAutoStart()
        tapped.opened(at: now, waitingOut: 7)
        let other = tapped.shouldStart(at: now.addingTimeInterval(1), microphoneOn: true, listening: true, take: 8)
        #expect(!other)
        #expect(tapped.requested == nil)
    }

    @Test func itStartsWhatWasTapped() throws {
        var start = KeyboardAutoStart()
        start.opened(at: now, for: .rewrite, change: "Shorter")
        var reloaded = try JSONDecoder().decode(KeyboardAutoStart.self, from: JSONEncoder().encode(start))
        let started = starts(&reloaded, after: 8)
        #expect(started)
        #expect(reloaded.action == .rewrite)
        #expect(reloaded.change == "Shorter")
        // The next tap says its own.
        reloaded.opened(at: now)
        #expect(reloaded.action == .start)
        #expect(reloaded.change == nil)
    }

    @Test func itSurvivesTheKeyboardBeingReloaded() throws {
        var start = KeyboardAutoStart()
        start.opened(at: now)
        var reloaded = try JSONDecoder().decode(KeyboardAutoStart.self, from: JSONEncoder().encode(start))
        let started = starts(&reloaded, after: 5)
        #expect(started)
    }
}

/// UIKit promises a document always has an identity, and iPadOS gives none while the field is let go
/// of (Happier opening beside it). Reading it as promised closes the keyboard (31 Dec 2026).
@Suite struct KeyboardFieldTests {
    private final class Document: NSObject {
        @objc let documentIdentifier: NSUUID?
        init(_ identifier: UUID?) { documentIdentifier = identifier.map { $0 as NSUUID } }
    }

    @Test func aDocumentWithoutAnIdentityHasNone() {
        #expect(KeyboardField.identifier(of: Document(nil)) == nil)
    }

    @Test func aDocumentSaysWhichFieldItIs() {
        let field = UUID()
        #expect(KeyboardField.identifier(of: Document(field)) == field)
    }

    @Test func somethingThatIsNoDocumentHasNone() {
        #expect(KeyboardField.identifier(of: NSObject()) == nil)
    }
}
