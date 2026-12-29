import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import HappierKit
import IOKit.pwr_mgt
import os

/// `~/Library/Logs/Happier/screen-host.log` (rotated at 5 MB) plus the unified log. Never given
/// tokens or keys: callers log descriptions that redact them.
final class HostLog: @unchecked Sendable {
    static let shared = HostLog()

    static let maxBytes = 5 * 1024 * 1024
    let url: URL
    private let logger = Logger(subsystem: "dev.happier.apple", category: "screen-host")
    private let queue = DispatchQueue(label: "dev.happier.screen.log")
    private let formatter = ISO8601DateFormatter()

    private init() {
        url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/Happier/screen-host.log")
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func callAsFunction(_ message: String) {
        logger.log("\(message, privacy: .public)")
        let line = "\(formatter.string(from: Date())) [\(getpid())] \(message)\n"
        queue.async { [url] in
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > Self.maxBytes {
                let previous = url.appendingPathExtension("1")
                try? manager.removeItem(at: previous)
                try? manager.moveItem(at: url, to: previous)
            }
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Waits for the lines already logged to reach the file (before a short-lived instance exits).
    func flush() {
        queue.sync {}
    }
}

/// Screen Recording and Accessibility as this process has them. Neither call prompts.
enum HostPermissions {
    static func current() -> RemoteScreenPermissions {
        RemoteScreenPermissions(screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
    }
}

/// The relay's STUN and TURN for viewers on other networks, when the CLI's folder has them
/// (`RemoteScreenIceConfig`). Read each time: the file can appear or change while the helper runs.
enum HostIce {
    static func servers() -> [RemoteScreenIceServer] {
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".happier")
        guard let settings = try? Data(contentsOf: home.appending(path: "settings.json")),
              let active = try? RemoteScreenHostCredentials.activeServer(settings: settings),
              let data = try? Data(contentsOf: RemoteScreenIceConfig.path(home: home, serverId: active.serverId)) else { return [] }
        guard let config = try? JSONDecoder().decode(RemoteScreenIceConfig.self, from: data) else {
            HostLog.shared("\(RemoteScreenIceConfig.fileName) can't be read as STUN and TURN settings; viewers reach this Mac on the same network or Tailscale only")
            return []
        }
        return config.servers(label: "happier-screen")
    }
}

/// The Mac's displays, with no permission needed (Core Graphics, not ScreenCaptureKit).
enum HostDisplays {
    nonisolated(unsafe) private static var names: [CGDirectDisplayID: String] = [:]
    private static let lock = NSLock()

    static func all() -> [RemoteScreenDisplay] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let names = lock.withLock { Self.names }
        return ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = mode.map { bounds.width > 0 ? Double($0.pixelWidth) / bounds.width : 1 } ?? 1
            return RemoteScreenDisplay(id: id, name: names[id] ?? "Display \(id)", width: bounds.width, height: bounds.height,
                                       scale: scale, main: CGDisplayIsMain(id) != 0,
                                       sizes: Array(Set(modes(of: id).map(size))), original: lock.withLock { originals[id] }.map(size))
        }
    }

    // MARK: Sizes

    /// How each display was before a viewer changed it.
    nonisolated(unsafe) private static var originals: [CGDirectDisplayID: CGDisplayMode] = [:]

    private static func modes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        // Without the option, the sharp ("Retina") ones are left out.
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []).filter { $0.isUsableForDesktopGUI() }
    }

    private static func size(_ mode: CGDisplayMode) -> RemoteScreenSize {
        RemoteScreenSize(width: mode.width, height: mode.height, retina: mode.pixelWidth > mode.width)
    }

    /// Gives a display another of its sizes, or its own back (nil). For this process only: macOS undoes it by
    /// itself if Happier Screen quits or dies.
    static func resize(_ id: UInt32, to size: RemoteScreenSize?) -> Bool {
        guard let now = CGDisplayCopyDisplayMode(id) else { return false }
        let own = lock.withLock { originals[id] } ?? now
        let mode = if let size {
            // As fast as it is now when it can: a slower one makes the pointer drag.
            modes(of: id).filter { Self.size($0) == size }.min { abs($0.refreshRate - own.refreshRate) < abs($1.refreshRate - own.refreshRate) }
        } else {
            own
        }
        guard let mode else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, id, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else { return false }
        lock.withLock { originals[id] = size == nil ? nil : own }
        return true
    }

    static func bounds(_ id: UInt32) -> CGRect? {
        let bounds = CGDisplayBounds(id)
        return bounds.isEmpty ? nil : bounds
    }

    /// Display names come from AppKit, on the main thread: read at launch and when screens change.
    @MainActor
    static func refreshNames() {
        var fresh: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                fresh[number.uint32Value] = screen.localizedName
            }
        }
        lock.withLock { names = fresh }
    }
}

/// Keeps the display on while someone watches (and wakes it when they arrive).
final class DisplayAwake: @unchecked Sendable {
    private let lock = NSLock()
    private var assertion: IOPMAssertionID = 0

    /// Turns the displays on, as someone touching the keyboard would.
    static func wake(for viewer: String) {
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("Happier Screen: \(viewer) connected" as CFString, kIOPMUserActiveLocal, &activity)
    }

    func hold(for viewer: String) {
        lock.withLock {
            Self.wake(for: viewer)
            guard assertion == 0 else { return }
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Happier Screen: \(viewer) is viewing this Mac" as CFString, &assertion)
        }
    }

    func release() {
        lock.withLock {
            guard assertion != 0 else { return }
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }
}

/// `host-status.json` in the App Group, for the Mac app's settings (it's sandboxed and can't ask
/// macOS about this process's permissions).
final class HostStatusWriter: @unchecked Sendable {
    static let appGroup = "DPF7ZLTLN2.com.devmanny.happier"

    /// What the helper and the Mac app leave each other.
    static var folder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appending(path: RemoteScreenHostStatus.folder)
    }

    let url: URL?
    private let lock = NSLock()
    private var status: RemoteScreenHostStatus

    init(version: String) {
        url = Self.folder?.appending(path: RemoteScreenHostStatus.fileName)
        status = RemoteScreenHostStatus(pid: getpid(), hostVersion: version, updatedAt: Date(), permissions: HostPermissions.current(),
                                        relay: .connecting, viewer: nil, problem: nil, helperPath: Bundle.main.bundlePath)
    }

    func update(_ change: (inout RemoteScreenHostStatus) -> Void) {
        let snapshot = lock.withLock { () -> RemoteScreenHostStatus in
            change(&status)
            status.updatedAt = Date()
            return status
        }
        write(snapshot)
    }

    private func write(_ snapshot: RemoteScreenHostStatus) {
        guard let url, let data = try? snapshot.encoded() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// Text copied on the Mac goes to the viewer while a session lasts; text the viewer sends is put
/// on the Mac's pasteboard without bouncing back.
@MainActor
final class ClipboardBridge {
    private var timer: Timer?
    private var seen = NSPasteboard.general.changeCount
    private let send: @Sendable (String) -> Void

    init(send: @escaping @Sendable (String) -> Void) {
        self.send = send
    }

    func start() {
        seen = NSPasteboard.general.changeCount
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func set(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        seen = pasteboard.changeCount
    }

    private func poll() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != seen else { return }
        seen = pasteboard.changeCount
        // An agent's text on its way to a field, not something copied.
        guard pasteboard.types?.contains(PasteboardLoan.passing) != true else { return }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty,
              text.utf8.count <= RemoteScreenControlMessage.maxClipboard else { return }
        send(text)
    }
}
