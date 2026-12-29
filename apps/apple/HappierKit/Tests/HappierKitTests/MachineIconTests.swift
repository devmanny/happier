import Testing
@testable import HappierKit

/// An icon per computer next to a session's folder, kept in the synced account settings so every
/// device shows the one picked.
struct MachineIconTests {
    @Test func aComputerKeepsTheIconPickedForIt() {
        var settings = AccountSettings(values: ["other": "kept"])
        settings = settings.merging(settings.delta(machineIcon: .bolt, for: "studio"))
        settings = settings.merging(settings.delta(machineIcon: .house, for: "mini"))
        #expect(settings.machineIcon(for: "studio") == .bolt)
        #expect(settings.machineIcon(for: "mini") == .house)
        #expect(settings.machineIcon(for: "macbook") == nil)
        #expect(settings.values["other"] == "kept")
    }

    @Test func anIconFromANewerAppIsIgnored() {
        let settings = AccountSettings(values: [AccountSettings.machineIconsKey: ["mini": "some.new.symbol"]])
        #expect(settings.machineIcon(for: "mini") == nil)
    }

    /// Until one is picked, by the computer's own name; a mini and a Studio side by side tell apart.
    @Test(arguments: [
        ("Abundia-mini.local", MachineIcon.macMini), ("Abundia-studio.local", .desktop), ("abundia-pro-1", .laptop),
        ("Mannys-MacBook-Air.local", .laptop), ("devbox", .desktop), (nil, .desktop),
    ] as [(String?, MachineIcon)])
    func startsWithOneThatLooksLikeIt(host: String?, icon: MachineIcon) {
        #expect(MachineIcon(host: host) == icon)
    }
}
