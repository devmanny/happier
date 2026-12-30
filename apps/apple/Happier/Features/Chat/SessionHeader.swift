import HappierKit
import SwiftUI

/// What a conversation is headed with: its title and, beneath, whose sub-session it is or where it works.
struct SessionHeading: Equatable {
    var title = ""
    var path = ""
    /// The session it's listed under, while that one is in the list.
    var parent: Parent?

    struct Parent: Equatable {
        var id: String
        var title: String
        /// What opens it.
        var openTitle: String { "Open \u{201C}\(title)\u{201D}" }
        static let openSymbol = "arrow.up.backward"
    }

    /// A sub-session says whose it is (Manny's ask, Dec 2026).
    var subtitle: String { parent.map { "Sub-session of \($0.title)" } ?? path }
}

extension HappierStore {
    func heading(of session: Session?) -> SessionHeading {
        SessionHeading(title: session?.title ?? "", path: session?.displayPath ?? "", parent: session?.parentSessionId.flatMap { id in
            // As the inbox counts it (`Inbox.waitingOnYou`): a parent archived or gone isn't one.
            guard id != session?.id, let parent = sessions[id], parent.isUserFacing else { return nil }
            return SessionHeading.Parent(id: id, title: parent.title)
        })
    }

    func open(_ parent: SessionHeading.Parent) {
        Task { await handle(PushTap(sessionId: parent.id, permission: nil)) }
    }
}

extension EnvironmentValues {
    /// The bar over the conversation is only its islands, with the conversation fading away under them (the iPhone,
    /// a narrow iPad window). Elsewhere it's the system's.
    @Entry var headerIsIslands = false
}

/// The computer the conversation runs on, at the top of it: its icon, whether it's on, and a menu with that
/// computer and the ones the session could move to (Manny's ask, Dec 2026). With `titleWidth`, an island with the
/// session's title beside the icon, as a chat app puts who you're talking to; without it, the icon alone, next to
/// the title the bar already has.
struct SessionComputerButton: View {
    let details: SessionDetailsMenu.Details
    var titleWidth: CGFloat?
    let perform: (SessionDetailsMenu.Action) -> Void
    @Environment(HappierStore.self) private var store
    /// "Online" is a heartbeat within the last minute, so it changes with time alone. Not a `TimelineView`: around
    /// a view the bar hosts, it laid the bar out again without end and hung the app (seen with Mac Catalyst 27).
    @State private var now = Date.now

    var body: some View {
        if let session = store.sessions[details.sessionId] {
            let computer = SessionComputer(of: session, among: store.machines, movable: details.movable, at: store.presenceDate(now))
            SessionComputerMenu(heading: store.heading(of: session), computer: computer, icon: store.machineIcon(of: session),
                                icons: (computer?.destinations ?? []).map { store.machineIcon($0.id, host: $0.host) },
                                hasTerminal: details.hasTerminal, hasScreen: details.screenMachineId != nil,
                                titleWidth: titleWidth, perform: perform, open: store.open)
                .equatable()
                .task {
                    while !Task.isCancelled {
                        now = .now
                        try? await Task.sleep(for: .seconds(15))
                    }
                }
        }
    }
}

/// Compared by what it shows: machines report in all the time, and that must not replace a menu being touched.
private struct SessionComputerMenu: View, Equatable {
    let heading: SessionHeading
    let computer: SessionComputer?
    let icon: MachineIcon?
    /// The destinations', in their order.
    let icons: [MachineIcon]
    let hasTerminal: Bool
    let hasScreen: Bool
    let titleWidth: CGFloat?
    let perform: (SessionDetailsMenu.Action) -> Void
    let open: (SessionHeading.Parent) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.heading == rhs.heading && lhs.computer == rhs.computer && lhs.icon == rhs.icon && lhs.icons == rhs.icons
            && lhs.hasTerminal == rhs.hasTerminal && lhs.hasScreen == rhs.hasScreen && lhs.titleWidth == rhs.titleWidth
    }

    var body: some View {
        if titleWidth != nil || icon != nil {
            #if os(iOS)
            HeaderIsland(heading: titleWidth == nil ? nil : heading, icon: icon, isOnline: computer?.isOnline, width: titleWidth ?? 0) {
                MenuButton(sections: sections, label: label, value: value)
            }
            #else
            if let icon {
                Menu {
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.entries) { entry in
                                Button(action: entry.perform) {
                                    Text(entry.title)
                                    if let detail = entry.detail { Text(detail) }
                                    Image(systemName: entry.symbol)
                                }
                                .disabled(!entry.isEnabled)
                            }
                        }
                    }
                } label: {
                    Label(label, systemImage: icon.rawValue)
                }
                .menuIndicator(.hidden)
                .overlay(alignment: .bottomTrailing) {
                    if let isOnline = computer?.isOnline { OnlineLight(isOnline: isOnline).padding(5) }
                }
                .help(Text(verbatim: value))
                .accessibilityValue(Text(verbatim: value))
                .accessibilityIdentifier(HeaderMenu.identifier)
            }
            #endif
        }
    }

    private var label: String {
        titleWidth == nil ? String(localized: "Computer") : [heading.title, heading.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var value: String { [computer?.name, status].compactMap { $0 }.joined(separator: " · ") }

    private var status: String? {
        computer?.isOnline.map { $0 ? String(localized: "Online") : String(localized: "Offline") }
    }

    private var sections: [HeaderMenu.Section] {
        var sections: [HeaderMenu.Section] = []
        // Where the title is this button, it's how a sub-session leads to its parent.
        if titleWidth != nil, let parent = heading.parent {
            sections.append(.init(title: "", entries: [.init(title: parent.openTitle, symbol: SessionHeading.Parent.openSymbol) { open(parent) }]))
        }
        guard let computer else { return sections }
        let isReachable = computer.isOnline != false
        var here: [HeaderMenu.Entry] = []
        if hasTerminal {
            here.append(.init(title: String(localized: "Terminal"), symbol: "terminal", isEnabled: isReachable) { perform(.terminal) })
        }
        if hasScreen {
            here.append(.init(title: String(localized: "View Mac's Screen"), symbol: "display", isEnabled: isReachable) { perform(.viewScreen) })
        }
        sections.append(.init(title: value, entries: here))
        if !computer.destinations.isEmpty {
            // Only opens the move, with that computer chosen: it's confirmed there.
            sections.append(.init(title: String(localized: "Move Session To"), entries: zip(computer.destinations, icons).map { destination, icon in
                .init(id: destination.id, title: destination.name, detail: destination.isOnline ? nil : String(localized: "Offline"),
                      symbol: icon.rawValue, isEnabled: destination.isOnline) { perform(.moveToMachine(destination.id)) }
            }))
        }
        return sections
    }
}

/// The menu as data: the Mac draws it with SwiftUI and iOS with UIKit (`MenuButton`).
private enum HeaderMenu {
    static let identifier = "session-computer"

    struct Section: Identifiable {
        let title: String
        let entries: [Entry]
        var id: String { title }
    }

    struct Entry: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let symbol: String
        let isEnabled: Bool
        let perform: () -> Void

        init(id: String? = nil, title: String, detail: String? = nil, symbol: String, isEnabled: Bool = true, perform: @escaping () -> Void) {
            self.id = id ?? symbol
            self.title = title
            self.detail = detail
            self.symbol = symbol
            self.isEnabled = isEnabled
            self.perform = perform
        }
    }
}

/// Green while the computer is on.
private struct OnlineLight: View {
    static let size: CGFloat = 9
    let isOnline: Bool

    var body: some View {
        Circle().fill(isOnline ? Color.green : Color.secondary)
            .frame(width: Self.size, height: Self.size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

#if os(iOS)
/// The computer's icon where a chat app has the photo, with its light, and beside it the session's title and place
/// if it's given one. Its glass is its own instead of the bar's, which adds a margin that depends on the system: the
/// icon's disc stays the same distance from the island's end as from its top and bottom.
private struct HeaderIsland<Button: View>: View {
    let heading: SessionHeading?
    let icon: MachineIcon?
    let isOnline: Bool?
    let width: CGFloat
    /// What's touched, over all of it.
    @ViewBuilder let button: Button

    private static var height: CGFloat { 44 }
    private static var disc: CGFloat { 32 }
    private static var inset: CGFloat { (height - disc) / 2 }
    private static var spacing: CGFloat { 9 }
    private static var trailing: CGFloat { 16 }

    var body: some View {
        let leading = icon == nil ? Self.trailing : Self.inset
        HStack(spacing: Self.spacing) {
            if let icon {
                Image(systemName: icon.rawValue)
                    .font(.system(size: heading == nil ? 16 : 14, weight: .medium))
                    .frame(width: Self.disc, height: Self.disc)
                    .background(.primary.opacity(heading == nil ? 0 : 0.13), in: Circle())
                    // Room for the light, cut out rather than ringed with a color: glass has none.
                    .mask {
                        let hole = isOnline == nil ? 0 : OnlineLight.size + 4, corner = Self.disc - OnlineLight.size - 2
                        Rectangle().subtracting(Circle().size(width: hole, height: hole).offset(x: corner, y: corner))
                    }
            }
            if let heading {
                AtMost(width: width - leading - (icon == nil ? 0 : Self.disc + Self.spacing) - Self.trailing) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: heading.title).font(.subheadline.weight(.semibold))
                        if !heading.subtitle.isEmpty {
                            // Cut in the middle, a path still says its folder.
                            Text(verbatim: heading.subtitle).font(.caption2).foregroundStyle(.secondary)
                                .truncationMode(heading.parent == nil ? .middle : .tail)
                        }
                    }
                    .lineLimit(1)
                }
            }
        }
        // The bar's height is fixed, as its own title's is: larger text shows holding it (`MenuButton`).
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .padding(.leading, leading)
        .padding(.trailing, heading == nil ? leading : Self.trailing)
        .frame(height: Self.height)
        .accessibilityHidden(true)
        .overlay { button }
        .glassEffect(.regular.interactive(), in: Capsule())
        .overlay(alignment: .bottomLeading) {
            // Over the glass, which would wash its color out.
            if icon != nil, let isOnline {
                OnlineLight(isOnline: isOnline)
                    .padding(.leading, Self.inset + Self.disc - OnlineLight.size)
                    .padding(.bottom, Self.inset)
            }
        }
        .glassHover()
    }
}

/// A bar takes a SwiftUI menu apart, wherever it is inside its item, and draws a button of its own with only the
/// image of its label (seen with Mac Catalyst 27). This one, clear and over what it's for, it leaves alone.
private struct MenuButton: UIViewRepresentable {
    let sections: [HeaderMenu.Section]
    let label: String
    let value: String

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton()
        button.showsMenuAsPrimaryAction = true
        button.accessibilityIdentifier = HeaderMenu.identifier
        button.accessibilityHint = String(localized: "Shows its computer, and the ones it can move to")
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.menu = UIMenu(children: sections.map { section in
            UIMenu(title: section.title, options: .displayInline, children: section.entries.map { entry in
                UIAction(title: entry.title, subtitle: entry.detail, image: UIImage(systemName: entry.symbol),
                         attributes: entry.isEnabled ? [] : .disabled) { _ in entry.perform() }
            })
        })
        button.accessibilityLabel = label
        button.accessibilityValue = value
        button.largeContentTitle = label
    }
}

/// As wide as it needs, up to `width`: a bar asks its items for their ideal size and gives them that.
private struct AtMost: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: min(ideal.width, max(width, 0)), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
#endif

/// With the header in islands there's no bar behind them: what scrolls under blurs little by little, with no edge.
struct HeaderFade: ViewModifier {
    @Environment(\.headerIsIslands) private var isOn

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .scrollEdgeEffectHidden(isOn, for: .top)
            .overlay(alignment: .top) { if isOn { fade } }
        #else
        content
        #endif
    }

    #if os(iOS)
    private var fade: some View {
        GeometryReader { proxy in
            ZStack {
                // Two layers that end at different heights: the blur grows instead of starting all at once.
                blur(until: 0.45, gone: 0.75)
                blur(until: 0.65, gone: 1)
                LinearGradient(colors: [Color(uiColor: .systemBackground).opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
            }
            .frame(height: proxy.safeAreaInsets.top + 44)
            .offset(y: -proxy.safeAreaInsets.top)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func blur(until full: Double, gone: Double) -> some View {
        Rectangle().fill(.ultraThinMaterial)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: full), .init(color: .clear, location: gone)],
                                 startPoint: .top, endPoint: .bottom))
    }
    #endif
}
