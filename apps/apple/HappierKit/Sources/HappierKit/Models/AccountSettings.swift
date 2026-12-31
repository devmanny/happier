import Foundation

/// The Account's synced settings document (`/v2/account/settings`), shared with the React Native
/// app and read by the CLI. Writes replace only the top-level keys this app owns and keep every
/// other key as it is, like `accountSettingsRawDeltaMerge.ts`.
public struct AccountSettings: Sendable, Equatable {
    public enum ForegroundBehavior: String, Sendable, CaseIterable { case full, silent, off }

    /// `notificationsSettingsV1` (`accountSettings.ts`): everything on unless turned off.
    public struct Notifications: Sendable, Equatable {
        public var pushEnabled = true
        public var ready = true
        public var readyIncludeMessageText = true
        public var requestIncludeMessageText = true
        public var permissionRequest = true
        public var userActionRequest = true
        /// Hold phone pushes while a computer running Happier is in use.
        public var mutePhoneWhenComputerFocused = false
        /// How a push looks while the app is open on this phone.
        public var foregroundBehavior = ForegroundBehavior.full

        public init() {}
    }

    public private(set) var values: [String: JSONValue]

    public init(values: [String: JSONValue]) {
        self.values = values
    }

    public func merging(_ delta: [String: JSONValue]) -> AccountSettings {
        AccountSettings(values: values.merging(delta) { $1 })
    }

    // MARK: Notifications

    private static let notificationsKey = "notificationsSettingsV1"
    private static let channelsKey = "notificationChannelsV1"
    private static let pushChannelId = "builtin:expo_push"

    public var notifications: Notifications {
        let stored = values[Self.notificationsKey]
        var result = Notifications()
        func flag(_ key: String) -> Bool { stored?[key]?.boolValue ?? true }
        result.pushEnabled = flag("pushEnabled")
        result.ready = flag("ready")
        result.readyIncludeMessageText = flag("readyIncludeMessageText")
        result.requestIncludeMessageText = flag("requestIncludeMessageText")
        result.permissionRequest = flag("permissionRequest")
        result.userActionRequest = flag("userActionRequest")
        result.mutePhoneWhenComputerFocused = stored?["mutePhoneWhenComputerFocused"]?.boolValue ?? false
        result.foregroundBehavior = stored?["foregroundBehavior"]?.stringValue.flatMap(ForegroundBehavior.init(rawValue:)) ?? .full
        return result
    }

    /// Both notification keys (`buildNotificationSettingsDelta`): the CLI delivers through
    /// `notificationChannelsV1` whenever it exists, so the phone-push channel is rebuilt from the
    /// toggles while webhook channels stay as they are.
    public func delta(notifications: Notifications) -> [String: JSONValue] {
        var stored = values[Self.notificationsKey]?.objectValue ?? [:]
        stored["v"] = 1
        stored["pushEnabled"] = .bool(notifications.pushEnabled)
        stored["ready"] = .bool(notifications.ready)
        stored["readyIncludeMessageText"] = .bool(notifications.readyIncludeMessageText)
        stored["requestIncludeMessageText"] = .bool(notifications.requestIncludeMessageText)
        stored["permissionRequest"] = .bool(notifications.permissionRequest)
        stored["userActionRequest"] = .bool(notifications.userActionRequest)
        stored["mutePhoneWhenComputerFocused"] = .bool(notifications.mutePhoneWhenComputerFocused)
        stored["foregroundBehavior"] = .string(notifications.foregroundBehavior.rawValue)
        func on(_ key: String) -> JSONValue { .bool(stored[key]?.boolValue != false) }
        let pushChannel: JSONValue = [
            "v": 1, "id": .string(Self.pushChannelId), "kind": "expo_push", "enabled": on("pushEnabled"),
            "topics": [
                "ready": on("ready"), "permissionRequest": on("permissionRequest"), "userActionRequest": on("userActionRequest"),
                "connectedServiceAccountSwitch": on("connectedServiceAccountSwitch"),
                "connectedServiceQuotaBlocked": on("connectedServiceQuotaBlocked"),
                "connectedServiceQuotaRecovered": on("connectedServiceQuotaRecovered"),
            ],
            "readyIncludeMessageText": on("readyIncludeMessageText"),
            "requestIncludeMessageText": on("requestIncludeMessageText"),
        ]
        let others = (values[Self.channelsKey]?.arrayValue ?? []).filter { $0["id"]?.stringValue != Self.pushChannelId }
        return [Self.notificationsKey: .object(stored), Self.channelsKey: .array([pushChannel] + others)]
    }

    // MARK: Default permission mode for new sessions

    private static let permissionModesKey = "sessionDefaultPermissionModeByTargetKey"

    /// The mode new sessions with this agent start in, when the user chose one
    /// (`sessionDefaultPermissionModeByTargetKey["agent:<id>"]`).
    public func defaultPermissionMode(for agentId: String) -> PermissionMode? {
        values[Self.permissionModesKey]?["agent:\(agentId)"]?.stringValue.map(PermissionMode.init(stored:))
    }

    public func delta(defaultPermissionMode mode: PermissionMode?, for agentId: String) -> [String: JSONValue] {
        var map = values[Self.permissionModesKey]?.objectValue ?? [:]
        map["agent:\(agentId)"] = mode.map { .string($0.rawValue) }
        return [Self.permissionModesKey: .object(map)]
    }

    // MARK: Composer status line

    /// Where the conversation's status line (agent and state) sits above the composer: left, where
    /// "Online" always was, or right, above the mic. Native app only; other apps keep the key.
    public enum StatusPosition: String, CaseIterable, Sendable { case left, right }

    static let statusPositionKey = "nativeComposerStatusPositionV1"

    public var statusPosition: StatusPosition {
        values[Self.statusPositionKey]?.stringValue.flatMap(StatusPosition.init(rawValue:)) ?? .left
    }

    public func delta(statusPosition position: StatusPosition) -> [String: JSONValue] {
        [Self.statusPositionKey: .string(position.rawValue)]
    }

    // MARK: Thinking

    /// How the agents' thinking shows in every conversation: whole, a line each that opens, or put away with the
    /// steps around it. Native app only; other apps keep the key.
    public enum ThinkingDisplay: String, CaseIterable, Sendable { case open, collapsed, hidden }

    static let thinkingDisplayKey = "nativeThinkingDisplayV1"

    public var thinkingDisplay: ThinkingDisplay {
        values[Self.thinkingDisplayKey]?.stringValue.flatMap(ThinkingDisplay.init(rawValue:)) ?? .open
    }

    public func delta(thinkingDisplay display: ThinkingDisplay) -> [String: JSONValue] {
        [Self.thinkingDisplayKey: .string(display.rawValue)]
    }

    // MARK: Agent files

    static let agentFilesSyncKey = "agentFilesSyncEnabled"

    /// Whether the account's computers keep their agents' memory and instruction files the same
    /// (`apps/cli/src/daemon/agentFiles`). Off unless turned on: it sends those files, sealed, to the relay.
    public var agentFilesSyncEnabled: Bool { values[Self.agentFilesSyncKey]?.boolValue ?? false }

    public func delta(agentFilesSyncEnabled enabled: Bool) -> [String: JSONValue] {
        [Self.agentFilesSyncKey: .bool(enabled)]
    }

    // MARK: Walkie-talkie

    /// The conversation that receives what's said with the walkie-talkie, whatever device it's said
    /// on or picked from (native app only; other apps keep the key as it is).
    static let walkieSessionKey = "nativeWalkieSessionV1"

    public var walkieSessionId: String? {
        values[Self.walkieSessionKey]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Empty rather than absent when off: writes only add or replace keys.
    public func delta(walkieSessionId id: String?) -> [String: JSONValue] {
        [Self.walkieSessionKey: .string(id ?? "")]
    }

    // MARK: Agent order

    /// The order of the agents atop the session list, as profile ids, the same on every device
    /// (native app only; other apps keep the key as it is).
    static let agentOrderKey = "nativeAgentOrderV1"

    public var agentOrder: [String] {
        (values[Self.agentOrderKey]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
    }

    public func delta(agentOrder order: [String]) -> [String: JSONValue] {
        [Self.agentOrderKey: .array(order.map(JSONValue.string))]
    }

    // MARK: Folder colors

    /// A project folder's color, so each window shows which project it's in (native app only;
    /// other apps keep the key as it is).
    public enum FolderColor: String, CaseIterable, Sendable {
        // In hue order, as the picker lists them. Stored by name, so the order can change freely.
        case red, crimson, coral, orange, brown, yellow, lime, green, mint, teal, sky, blue, navy, indigo, purple, plum, magenta, pink, gray

        /// The color as a fill under white text (your bubbles, the avatar's disc): saturated,
        /// and no lighter than white text can be read on.
        public var vivid: RGB {
            switch self {
            case .red: RGB(0xF0293E)
            case .crimson: RGB(0xB8002E)
            case .coral: RGB(0xE8503A)
            case .orange: RGB(0xE65C00)
            case .brown: RGB(0xA0522D)
            case .yellow: RGB(0xC28500)
            case .lime: RGB(0x5A9A00)
            case .green: RGB(0x16A04A)
            case .mint: RGB(0x009C80)
            case .teal: RGB(0x008C99)
            case .sky: RGB(0x0A84E0)
            case .blue: RGB(0x1A6DFF)
            case .navy: RGB(0x2F4BC8)
            case .indigo: RGB(0x5E4FF0)
            case .purple: RGB(0xA63DF0)
            case .plum: RGB(0x9C2B8C)
            case .magenta: RGB(0xC81EC8)
            case .pink: RGB(0xF02D7D)
            case .gray: RGB(0x6E7480)
            }
        }
    }

    /// A color as sRGB components, 0...1.
    public struct RGB: Equatable, Sendable {
        public let red: Double, green: Double, blue: Double

        init(_ hex: UInt32) {
            red = Double((hex >> 16) & 0xFF) / 255
            green = Double((hex >> 8) & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
        }

        /// WCAG contrast ratio of white text on this color.
        public var contrastWithWhite: Double {
            func linear(_ value: Double) -> Double {
                value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 1.05 / (0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue) + 0.05)
        }
    }

    static let folderColorsKey = "nativeFolderColorsV1"

    public func folderColor(for path: String) -> FolderColor? {
        values[Self.folderColorsKey]?[Self.folderKey(path)]?.stringValue.flatMap(FolderColor.init(rawValue:))
    }

    public func delta(folderColor color: FolderColor?, for path: String) -> [String: JSONValue] {
        var map = values[Self.folderColorsKey]?.objectValue ?? [:]
        map[Self.folderKey(path)] = color.map { .string($0.rawValue) }
        return [Self.folderColorsKey: .object(map)]
    }

    // MARK: Machine icons

    static let machineIconsKey = "nativeMachineIconsV1"

    /// The icon picked for a computer (native app only; other apps keep the key as it is).
    public func machineIcon(for machineId: String) -> MachineIcon? {
        values[Self.machineIconsKey]?[machineId]?.stringValue.flatMap(MachineIcon.init(rawValue:))
    }

    public func delta(machineIcon icon: MachineIcon, for machineId: String) -> [String: JSONValue] {
        var map = values[Self.machineIconsKey]?.objectValue ?? [:]
        map[machineId] = .string(icon.rawValue)
        return [Self.machineIconsKey: .object(map)]
    }

    /// A folder's path as one key: the same folder written with a trailing separator is the same.
    static func folderKey(_ path: String) -> String {
        var key = path.trimmingCharacters(in: .whitespaces)
        while key.count > 1, key.hasSuffix("/") || key.hasSuffix("\\") { key.removeLast() }
        return key
    }
}

/// The settings document as the relay stores it: `{t:'encrypted', c}` sealed for the account's
/// devices (kind `account_settings`), or `{t:'plain', v}` on plain accounts.
public enum AccountSettingsContent {
    /// The document, `[:]` when there is none yet, nil when this device can't read it.
    public static func open(_ content: JSONValue?, keys: AccountKeys?) -> [String: JSONValue]? {
        guard let content, !content.isNull else { return [:] }
        switch content["t"]?.stringValue {
        case "plain":
            return content["v"]?.objectValue ?? (content["v"]?.isNull == true ? [:] : nil)
        case "encrypted":
            guard let keys, let ciphertext = content["c"]?.stringValue else { return nil }
            let opened = AccountScopedBlob.open(ciphertext, kind: .accountSettings, machineKey: keys.content.secretKey)
                ?? AccountScopedBlob.openHeaderless(ciphertext, keys: [keys.content.secretKey] + (keys.masterSecret.map { [$0] } ?? []))
            return opened?.objectValue
        default:
            return nil
        }
    }

    public static func seal(_ values: [String: JSONValue], keys: AccountKeys?, plain: Bool) throws -> JSONValue {
        if plain { return ["t": "plain", "v": .object(values)] }
        guard let keys else { throw HappierCrypto.Failure.invalidLength }
        return ["t": "encrypted", "c": .string(try AccountScopedBlob.seal(.object(values), kind: .accountSettings, machineKey: keys.content.secretKey))]
    }
}
