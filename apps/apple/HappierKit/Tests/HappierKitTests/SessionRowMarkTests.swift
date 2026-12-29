import Foundation
@testable import HappierKit
import Testing

struct SessionRowMarkTests {
    @Test func aRowCarriesOneMarkWhatYouTurnedOnFirst() {
        #expect(SessionRowMark.of(reading: true, walkie: true, archived: true, muted: true) == .reading)
        #expect(SessionRowMark.of(reading: false, walkie: true, archived: true, muted: true) == .walkie)
        #expect(SessionRowMark.of(reading: false, walkie: false, archived: true, muted: true) == .archived)
        #expect(SessionRowMark.of(reading: false, walkie: false, archived: false, muted: true) == .muted)
        #expect(SessionRowMark.of(reading: false, walkie: false, archived: false, muted: false) == nil)
    }

    private func machine(_ metadata: String) throws -> Machine {
        let plain = { (value: String) in Data(#"{"t":"plain","v":\#(value)}"#.utf8).base64EncodedString() }
        return try Machine(row: ["id": "m1", "active": true, "dataEncryptionKey": .string(plain("null")), "metadata": .string(plain(metadata))], keys: nil)
    }

    @Test func aSessionCanStartFromAComputerInItsHomeFolder() throws {
        let draft = try #require(NewSessionDraft(on: machine(#"{"host":"El perro corre por el campo","homeDir":"/Users/ana"}"#)))
        #expect(draft.machineId == "m1" && draft.directory == "/Users/ana" && draft.group == nil)
    }

    @Test func aComputerThatNeverSaidItsHomeFolderHasNoDraft() throws {
        #expect(try NewSessionDraft(on: machine(#"{"host":"devbox"}"#)) == nil)
    }
}
