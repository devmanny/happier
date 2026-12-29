import AppKit
import Foundation
import HappierKit
import HappierScreenKit

/// Happier Screen: the helper that lets Happier on another device see and control this Mac
/// (planes/pantalla-remota.md). Lives in `Happier.app/Contents/Helpers`, runs as the user's
/// LaunchAgent (which it registers itself when the Mac app's setting asks: `AgentControl`), shows
/// in the menu bar only while someone is watching or an agent is using the Mac (`ComputerController`). `--self-test` prints what it would use and
/// exits; it never prints a secret.
@main
enum HostMain {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            exit(SelfTest.run())
        }
        #if DEBUG
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--computer-harness"), arguments.indices.contains(flag + 1) {
            MainActor.assumeIsolated { ComputerHarness.run(in: URL(filePath: arguments[flag + 1])) }
        }
        #endif
        // Only the instance launchd runs as the agent serves the screen. One the Mac app opened
        // applies its request to turn the agent on or off and quits.
        if !RemoteScreenAgent.isAgentInstance(xpcServiceName: ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]) {
            exit(AgentControl.run())
        }
        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { HostAppDelegate() }
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

struct HostError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum HostInfo {
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    /// A connect without Screen Recording restarts the helper at most this often (macOS applies a
    /// grant only to a new process); the app's recheck, which the user causes, waits less.
    static let connectRestartSpacing: TimeInterval = 60
    static let recheckRestartSpacing: TimeInterval = 10
    /// An agent thinks between one thing and the next: the menu bar goes on saying who it is this long.
    static let agentLinger: TimeInterval = 30

    private let log = HostLog.shared
    private let awake = DisplayAwake()
    private let agentsAwake = DisplayAwake()
    private var status: HostStatusWriter!
    private var service: ScreenHostService!
    private var relay: HostRelay!
    private var clipboard: ClipboardBridge!
    private var statusItem: NSStatusItem?
    private var viewer: ScreenHostService.Viewer?
    /// The sessions using the Mac, and when each last did something.
    private var agents: [String: Date] = [:]
    private var heartbeat: Timer?
    private var permissions = HostPermissions.current()
    private let launchedAt = Date()
    /// Whether macOS vouched for this process when it started. If it didn't, the installed copy is
    /// the problem and a restart can't help.
    private let trustedAtLaunch = RemoteScreenHostProgram.isStillTrusted()
    private var restarting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        HostDisplays.refreshNames()
        status = HostStatusWriter(version: HostInfo.version)
        log("Happier Screen \(HostInfo.version) started from \(Bundle.main.bundlePath); screen recording \(permissions.screen ? "on" : "off"), accessibility \(permissions.accessibility ? "on" : "off")")
        log(HostIce.servers().isEmpty
            ? "no STUN or TURN set up for this Mac (\(RemoteScreenIceConfig.fileName)): viewers reach it on the same network or Tailscale"
            : "STUN and TURN set up: viewers can reach this Mac from other networks")
        if !trustedAtLaunch {
            log("macOS doesn't vouch for this copy of Happier Screen (its signature doesn't check out); it may ignore the input a viewer sends until the app is installed again")
        }

        let log = log
        let awake = awake
        nonisolated(unsafe) var bridge: ClipboardBridge?
        let input = InputInjector(clipboard: { text in
            DispatchQueue.main.async { MainActor.assumeIsolated { bridge?.set(text) } }
        })
        service = ScreenHostService(environment: .init(
            hostVersion: HostInfo.version,
            status: { (HostDisplays.all(), HostPermissions.current()) },
            bounds: { HostDisplays.bounds($0) },
            makeSource: { ScreenCapturer(log: { log($0) }) },
            input: input,
            wake: { DisplayAwake.wake(for: $0) },
            resize: { HostDisplays.resize($0, to: $1) },
            iceServers: { HostIce.servers() },
            viewerChanged: { [weak self] viewer in
                if let viewer { awake.hold(for: viewer.clientName) } else { awake.release() }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.viewerChanged(viewer) } }
            },
            screenPermissionMissing: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.restartForScreenRecording(reason: "a viewer asked to connect", spacing: Self.connectRestartSpacing) }
                }
            },
            log: { log($0) }))
        let service = service!
        clipboard = ClipboardBridge(send: { text in service.sendToViewer(.clipboard(text)) })
        bridge = clipboard

        let writer = status!
        let folder = HostStatusWriter.folder
        let computer = ComputerController(input: input, isAllowed: { ComputerControlSwitch.isOn(in: folder) }, used: { [weak self] session in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.agentUsedTheMac(session) } }
        }, log: { log($0) })
        relay = HostRelay(service: service, computer: computer, log: { log($0) }, stateChanged: { state in
            writer.update {
                switch state {
                case .connecting: $0.relay = .connecting
                case .registered: $0.relay = .registered; $0.problem = nil
                case .failed(let problem): $0.relay = .failed; $0.problem = problem
                }
            }
        })
        relay.start()

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(recheck),
                                                            name: Notification.Name(RemoteScreenHostStatus.recheckNotification), object: nil)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { HostDisplays.refreshNames() }
            service.displaysChanged()
        }
        heartbeat = Timer.scheduledTimer(withTimeInterval: RemoteScreenHostStatus.heartbeat, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func applicationWillTerminate(_ notification: Notification) {
        awake.release()
    }

    /// Permissions as they are now; Accessibility changes apply to the running session.
    private func tick() {
        // The program file changed under this process (an update, a cleaner thinning it): macOS
        // will drop the input it posts while still reporting Accessibility as granted
        // (`RemoteScreenHostProgram`). A viewer connected now would lose control without a word, so
        // this doesn't wait for it to leave.
        if trustedAtLaunch, !RemoteScreenHostProgram.isStillTrusted() {
            restart(because: "Happier Screen's program file changed on disk and macOS no longer vouches for this copy; restarting from the file that is there now")
            return
        }
        let now = HostPermissions.current()
        if now != permissions {
            log("permissions changed: screen recording \(now.screen ? "on" : "off"), accessibility \(now.accessibility ? "on" : "off")")
            permissions = now
            service.permissionsChanged(now)
        }
        status.update { $0.permissions = now }
    }

    /// The Mac app asks after the user may have changed a permission.
    @objc private func recheck() {
        tick()
        if !permissions.screen { restartForScreenRecording(reason: "the Happier app asked to check again", spacing: Self.recheckRestartSpacing) }
    }

    /// A Screen Recording grant reaches only a new process. Spaced out so a missing permission
    /// never turns into a restart loop.
    private func restartForScreenRecording(reason: String, spacing: TimeInterval) {
        guard Date().timeIntervalSince(launchedAt) >= spacing else {
            log("screen recording still missing (\(reason)); started \(Int(spacing)) s ago at most, not restarting yet")
            return
        }
        restart(because: "screen recording missing (\(reason)); restarting so a new grant takes effect")
    }

    /// Exits, and launchd starts a fresh helper (KeepAlive): what macOS grants a program, or
    /// stops granting it, only takes effect in a new process.
    private func restart(because reason: String) {
        guard !restarting else { return }
        restarting = true
        log(reason)
        relay.stop()
        Task { @MainActor in
            await service.stop(reason: "restarting")
            exit(0)
        }
    }

    private func viewerChanged(_ viewer: ScreenHostService.Viewer?) {
        status.update { $0.viewer = viewer?.clientName }
        self.viewer = viewer
        if viewer != nil { clipboard.start() } else { clipboard.stop() }
        showIndicator()
    }

    private func agentUsedTheMac(_ session: String) {
        agentsAwake.hold(for: session)
        let isNew = agents.updateValue(.now, forKey: session) == nil
        if isNew { showIndicator() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.agentLinger + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.forgetQuietAgents() }
        }
    }

    private func forgetQuietAgents() {
        let active = agents.filter { Date.now.timeIntervalSince($0.value) < Self.agentLinger }
        guard active.count < agents.count else { return }
        agents = active
        if agents.isEmpty { agentsAwake.release() }
        showIndicator()
    }

    /// While someone watches or an agent uses the Mac, the menu bar says who, with a way to end it from here.
    private func showIndicator() {
        guard viewer != nil || !agents.isEmpty else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        let menu = NSMenu()
        var who: [String] = []
        func section(_ lines: [String], _ title: String, _ action: Selector) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for line in lines {
                let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                row.isEnabled = false
                menu.addItem(row)
            }
            let end = NSMenuItem(title: title, action: action, keyEquivalent: "")
            end.target = self
            menu.addItem(end)
            who += lines
        }
        if !agents.isEmpty { section(agents.keys.sorted().map { "“\($0)” is using this Mac" }, "Stop Agents on This Mac", #selector(stopAgents)) }
        if let viewer { section(["\(viewer.clientName) is viewing this Mac"], "Disconnect", #selector(disconnectViewer)) }
        item.button?.image = NSImage(systemSymbolName: agents.isEmpty ? "rectangle.inset.filled.and.person.filled" : "cursorarrow.rays",
                                     accessibilityDescription: agents.isEmpty ? "Someone is viewing this Mac with Happier" : "An agent is using this Mac with Happier")
        item.button?.toolTip = who.joined(separator: "\n")
        item.menu = menu
    }

    /// Off until the user turns it on again in the Mac app's settings.
    @objc private func stopAgents() {
        do {
            guard let folder = HostStatusWriter.folder else { throw HostError("no App Group container") }
            try ComputerControlSwitch.set(false, in: folder)
            log("agents stopped from the menu bar")
        } catch {
            log("couldn't stop the agents: \(error)")
            return
        }
        agents = [:]
        agentsAwake.release()
        showIndicator()
    }

    @objc private func disconnectViewer() {
        let service = service!
        Task { await service.stop(reason: "closed on the Mac") }
    }
}

/// `--self-test`: what the helper would run with, without connecting or prompting. Prints ids and
/// states only; the token and keys are never printed.
enum SelfTest {
    static func run() -> Int32 {
        var ok = true
        func line(_ text: String) { print(text) }
        line("Happier Screen \(HostInfo.version)")
        line("bundle: \(Bundle.main.bundlePath)")
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".happier")
        do {
            let credentials = try HostRelay.readCredentials(home: home)
            line("credentials: ok, \(credentials)")
        } catch {
            ok = false
            line("credentials: \((error as? RemoteScreenHostCredentials.Failure)?.description ?? String(describing: error))")
        }
        let permissions = HostPermissions.current()
        line("screen recording: \(permissions.screen ? "granted" : "not granted")")
        line("accessibility: \(permissions.accessibility ? "granted" : "not granted")")
        line("signature: \(RemoteScreenHostProgram.isStillTrusted() ? "checks out" : "doesn't check out (macOS may ignore the input this copy posts)")")
        let displays = HostDisplays.all()
        for display in displays {
            line("display \(display.id)\(display.main ? " (main)" : ""): \(Int(display.width))×\(Int(display.height)) pt @\(display.scale)x")
        }
        if displays.isEmpty { line("displays: none") }
        let statusURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HostStatusWriter.appGroup)
        line("status file: \(statusURL.map { $0.appending(path: RemoteScreenHostStatus.folder).appending(path: RemoteScreenHostStatus.fileName).path } ?? "no App Group container")")
        line("log: \(HostLog.shared.url.path)")
        let codecs = ScreenSelfCheck.h264Levels()
        line("WebRTC H.264: \(codecs.isEmpty ? "missing" : codecs.joined(separator: ", "))")
        if codecs.isEmpty { ok = false }
        line(ok ? "self-test: ok" : "self-test: problems above")
        return ok ? 0 : 1
    }
}
