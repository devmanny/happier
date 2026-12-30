import Foundation
import Testing
@testable import HappierKit

/// The computer at the top of a conversation: where it runs, whether that one is on, and where it could go.
struct SessionComputerTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func session(_ metadata: String) throws -> Session {
        try Session(row: ["id": "s1", "seq": 3, "encryptionMode": "plain", "metadata": .string(metadata), "active": true], keys: nil)
    }

    /// `ago`: seconds since its last heartbeat.
    private func machine(_ id: String, _ host: String, ago: Double) throws -> Machine {
        let plain = { (value: String) in JSONValue.string(Data(#"{"t":"plain","v":\#(value)}"#.utf8).base64EncodedString()) }
        return try Machine(row: ["id": .string(id), "active": true, "activeAt": .number((now.timeIntervalSince1970 - ago) * 1000),
                                 "dataEncryptionKey": plain("null"), "metadata": plain(#"{"host":"\#(host)"}"#)], keys: nil)
    }

    @Test func saysWhereItRunsAndWhereItCouldGo() throws {
        let machines = [try machine("mini", "Mini", ago: 5), try machine("studio", "Studio", ago: 5), try machine("pro", "Pro", ago: 3_600)]
        let computer = SessionComputer(of: try session(#"{"machineId":"mini","host":"x"}"#), among: machines, movable: true, at: now)
        #expect(computer?.name == "Mini")
        #expect(computer?.isOnline == true)
        #expect(computer?.destinations == [.init(id: "studio", name: "Studio", host: "Studio", isOnline: true),
                                           .init(id: "pro", name: "Pro", host: "Pro", isOnline: false)])
    }

    /// Being on is a heartbeat within the last minute: it goes off with time alone.
    @Test func goesOffWhenItsComputerStopsReporting() throws {
        let machines = [try machine("mini", "Mini", ago: 5)]
        let session = try session(#"{"machineId":"mini"}"#)
        #expect(SessionComputer(of: session, among: machines, movable: true, at: now)?.isOnline == true)
        #expect(SessionComputer(of: session, among: machines, movable: true, at: now.addingTimeInterval(120))?.isOnline == false)
    }

    /// Before the machines arrive, or once it's no longer among them, nothing is said about it being on.
    @Test func aComputerItKnowsNothingAboutIsNeitherOnNorOff() throws {
        let computer = SessionComputer(of: try session(#"{"machineId":"gone","host":"old-mac"}"#), among: [], movable: true, at: now)
        #expect(computer?.name == "old-mac")
        #expect(computer != nil && computer?.isOnline == nil)
    }

    @Test func aSessionThatCannotMoveOffersNowhereToGo() throws {
        let machines = [try machine("mini", "Mini", ago: 5), try machine("studio", "Studio", ago: 5)]
        #expect(SessionComputer(of: try session(#"{"machineId":"mini"}"#), among: machines, movable: false, at: now)?.destinations == [])
    }

    @Test func aSessionThatNamesNoComputerHasNone() throws {
        #expect(SessionComputer(of: try session(#"{"path":"/p"}"#), among: [], movable: true, at: now) == nil)
    }
}
