import HappierKit
import SwiftUI

/// The agents atop the session list: one circle per agent in a row that scrolls sideways, like
/// stories, and a last one to add another. The ring around each one is the weekly usage of its account
/// and how far into its week it is; its name is blue while it works. Usage never turns red (Manny, Dec 2026): the
/// ring keeps its blue however much is used, as every usage ring and bar does; red is for errors.
/// Tapping one opens its chat the way a session opens (selected in the sidebar, the chat in the
/// detail; full screen on the iPhone). Agents that wait on you come first; the rest keep the
/// account's order (`AccountSettings.agentOrder`), which rising never changes: Reorder Agents (the list's
/// "…" menu, or holding one) lays them out in that order as rows with drag handles. The list shows them once
/// there are agents.
struct AgentsSection: View {
    /// The list's sessions (throttled by the list), every state but archived.
    let sessions: [Session]
    /// Shown in the iPhone drawer (rather than the sidebar): the rows take the drawer's session-row look.
    let drawer: Bool
    /// What the list has selected: a session, or an agent's profile (`AgentProfile.selection(id:)`).
    let selection: String?
    /// Opens a session or a profile the way the list does (the drawer's `onOpen`, or the split view's selection).
    let open: (String) -> Void
    /// "New Session with…": the list presents the new-session sheet for this agent.
    let newSession: (AgentProfile) -> Void
    /// Opens an agent to change it, and a new one.
    let edit: (AgentProfile) -> Void
    let create: () -> Void
    /// Reordering shows the agents as rows with drag handles. The list holds it: the edit mode only
    /// reaches the rows set on the whole list.
    @Binding var editing: Bool
    @Environment(HappierStore.self) private var store

    private var savedOrder: [String] { store.accountSettings?.agentOrder ?? [] }
    private var profiles: [AgentProfile] { AgentRoster.ordered(store.agentProfiles, by: savedOrder) }

    var body: some View {
        let profiles = profiles
        Section {
            if editing {
                // Rows, to drag into place.
                ForEach(profiles) { profile in
                    AgentRow(profile: profile, sessions: sessions, drawer: drawer,
                             selected: selection == AgentProfile.selection(id: profile.id), open: open, newSession: newSession)
                }
                .onMove { offsets, destination in
                    let next = AgentRoster.order(afterMoving: offsets, to: destination, in: profiles.map(\.id), saved: savedOrder)
                    AppHaptics.selection()
                    Task { await store.updateAccountSettings { $0.delta(agentOrder: next) } }
                }
            } else {
                AgentStrip(profiles: profiles, sessions: sessions, selection: selection, open: open, newSession: newSession, edit: edit, create: create)
            }
        } header: {
            // The faces need no title; reordering them says what it is and how to end it.
            if editing {
                HStack {
                    Text("Reorder Agents")
                    Spacer()
                    Button("Done") {
                        AppHaptics.light()
                        withAnimation(.smooth(duration: 0.2)) { editing = false }
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                    .pointerHover()
                    .textCase(nil)
                    .accessibilityIdentifier("agents-edit-done")
                }
            }
        }
        // Readings for agents with none shown yet: one read of one session each, when the section
        // appears or an agent gets a session to read from.
        .task(id: usageSources(profiles).map(\.id)) { await readMissingUsage(profiles) }
        // The agents' chats and the threads they answer in are rooms (`AgentRoom`): read once
        // when the agents show; later changes come with the account's.
        .task { await store.refreshRooms() }
    }

    /// The session each agent's usage would be read from.
    private func usageSources(_ profiles: [AgentProfile]) -> [Session] {
        profiles.compactMap { AgentRoster.sessionToReadUsage(of: $0, sessions: sessions) }
    }

    private func readMissingUsage(_ profiles: [AgentProfile]) async {
        for profile in profiles {
            guard AgentRoster.weeklyUsage(of: profile, sessions: sessions, usage: { store.usage(for: $0.id) }) == nil,
                  let session = AgentRoster.sessionToReadUsage(of: profile, sessions: sessions) else { continue }
            await store.refreshProviderUsage(session.id)
        }
    }
}

/// The agents as circles in one row that scrolls sideways, like stories: those that wait on you
/// first (`AgentRoster.needingYouFirst`), each group in the saved order.
private struct AgentStrip: View {
    /// In the saved order.
    let profiles: [AgentProfile]
    let sessions: [Session]
    let selection: String?
    let open: (String) -> Void
    let newSession: (AgentProfile) -> Void
    let edit: (AgentProfile) -> Void
    let create: () -> Void
    @Environment(HappierStore.self) private var store
    @Environment(\.sessionListOnScreen) private var onScreen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // "Working" fades after two minutes without news, as in the session rows.
        TimelineView(.periodic(from: .now, by: onScreen ? 30 : 3_600)) { context in
            let now = store.presenceDate(context.date)
            let filter = store.taskContext
            // A reply in a room is read (and answered) in the room, not in its thread.
            let threads = store.roomThreads
            let summaries = AgentRoster.needingYouFirst(profiles.map { profile in
                AgentRoster.summary(of: profile, sessions: sessions, context: filter, now: now,
                                    usage: { store.usage(for: $0.id) }, threads: threads)
            })
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(summaries) { summary in
                        AgentBubble(profile: summary.profile, summary: summary,
                                    selected: selection == AgentProfile.selection(id: summary.id),
                                    open: open, newSession: newSession, edit: edit)
                    }
                    NewAgentBubble(create: create)
                }
                // An agent that starts or stops waiting on you slides to its place.
                .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: summaries.map(\.id))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}

/// One agent's circle: its avatar inside the ring of its account's weekly usage, and its name: blue while
/// it works, red when its newest turn failed. When it last did something is in its chat.
/// Asleep (quiet for a day), it fades. What it waits on you for shows only in where it stands in
/// the row (first) and in what VoiceOver reads ("3 need you"): the count badge on the circle and
/// the Approve/Reply button under the name went in Dec 2026, when Manny found neither told him
/// enough to use; it is to be designed again.
private struct AgentBubble: View {
    let profile: AgentProfile
    let summary: AgentSummary
    let selected: Bool
    let open: (String) -> Void
    let newSession: (AgentProfile) -> Void
    let edit: (AgentProfile) -> Void
    /// A task from the Tasks panel is being dragged over it.
    @State private var dropTargeted = false

    private static let size: CGFloat = 52
    /// Wider than the circle, so a name of about eight letters fits under it; it grows with the
    /// text size while the circle keeps its own.
    @ScaledMetric(relativeTo: .caption2) private var width: CGFloat = 66

    var body: some View {
        // The circle opens its chat.
        Button {
            AppHaptics.selection()
            open(AgentProfile.selection(id: profile.id))
        } label: {
            VStack(spacing: 2) {
                ZStack {
                    // The disc is 82 % of the avatar; the ring sits just outside it.
                    AgentProfileAvatar(profile: profile, size: Self.size)
                    AgentUsageRing(meter: summary.weekly, size: .photo, tint: .userBubble)
                }
                .frame(width: Self.size, height: Self.size)
                // Room for the ring's day dots, about 6 pt outside the circle, above and below.
                .padding(.vertical, 6)
                Text(profile.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(summary.isWorking ? Color.userBubble : summary.state == .failed ? .red : .primary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background { if selected { Capsule().fill(.fill.secondary) } }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerHover()
        .accessibilityElement(children: .combine)
        .accessibilityValue(state)
        .accessibilityIdentifier("agent-row-\(profile.id)")
        .frame(width: width)
        .opacity(summary.state == .asleep && !selected ? 0.5 : 1)
        // A task dropped on it is assigned to the agent (nothing starts).
        .overlay {
            if dropTargeted { RowDropHighlight() }
        }
        .taskDrop(onto: profile, targeted: $dropTargeted)
        .contextMenu {
            Button("New Session with \(profile.name)", systemImage: "plus") { newSession(profile) }
            Button("Edit \(profile.name)…", systemImage: "pencil") {
                AppHaptics.light()
                edit(profile)
            }
        }
    }

    private var state: Text {
        if summary.needsYou > 0 { return Text("\(summary.needsYou) need you") }
        if summary.isWorking { return Text("Working") }
        return summary.state == .failed ? Text("Error") : Text(verbatim: "")
    }
}

/// The last circle: adds an agent.
private struct NewAgentBubble: View {
    let create: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var width: CGFloat = 66

    var body: some View {
        Button(action: create) {
            VStack(spacing: 2) {
                Image(systemName: "plus")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .overlay { Circle().strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])) }
                    .frame(width: 52, height: 52)
                    .padding(.vertical, 6)
                Text("New").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerHover()
        .frame(width: width)
        .accessibilityLabel(Text("New Agent"))
        .accessibilityIdentifier("agent-new")
    }
}

/// One agent: the emoji and name over "4 open · 1 working", then its provider logo, its account's
/// weekly usage ring and, only when something needs you, an amber count.
private struct AgentRow: View {
    let profile: AgentProfile
    let sessions: [Session]
    let drawer: Bool
    let selected: Bool
    let open: (String) -> Void
    let newSession: (AgentProfile) -> Void
    @Environment(HappierStore.self) private var store
    @Environment(\.sessionListOnScreen) private var onScreen
    #if os(iOS)
    @Environment(\.editMode) private var editMode
    private var isEditing: Bool { editMode?.wrappedValue.isEditing == true }
    #else
    private let isEditing = false
    #endif
    private var selection: String { AgentProfile.selection(id: profile.id) }
    /// A task from the Tasks panel is being dragged over it.
    @State private var dropTargeted = false

    var body: some View {
        Group {
            if drawer {
                // The drawer's rows are buttons, as its session rows are; the selected one keeps
                // their rounded highlight.
                Button {
                    AppHaptics.selection()
                    open(selection)
                } label: {
                    content
                }
                .buttonStyle(.plain)
                .sessionListRow(drawer: drawer)
                .listRowBackground(selected ? DrawerRowHighlight().fill(Color.primary.opacity(0.1)) : nil)
            } else {
                // The sidebar selects it like a session row: the list's own selection highlight.
                content
                    .sessionListRow(drawer: drawer)
                    .tag(selection)
            }
        }
        // A task dropped on the row is assigned to the agent (nothing starts), lit like a session
        // row taking a session.
        .overlay {
            if dropTargeted { RowDropHighlight() }
        }
        .taskDrop(onto: profile, targeted: $dropTargeted)
        .sessionListRowLift(drawer: drawer)
        .accessibilityIdentifier("agent-row-\(profile.id)")
        .contextMenu {
            Button("New Session with \(profile.name)", systemImage: "plus") { newSession(profile) }
        }
    }

    private var content: some View {
        // "Working" fades after two minutes without news, as in the session rows.
        TimelineView(.periodic(from: .now, by: onScreen ? 30 : 3_600)) { context in
            label(AgentRoster.summary(of: profile, sessions: sessions, context: store.taskContext,
                                      now: store.presenceDate(context.date), usage: { store.usage(for: $0.id) }))
        }
        .contentShape(Rectangle())
    }

    private func label(_ summary: AgentSummary) -> some View {
        HStack(spacing: 8) {
            // The session rows' avatar: the emoji on the provider's glass disc, at their size.
            AgentProfileAvatar(profile: profile, size: SessionListView.drawerAvatar)
                .padding(.trailing, SessionListView.avatarGap - 8)
            VStack(alignment: .leading, spacing: 1) {
                // The provider's logo right after the name, on its line.
                HStack(spacing: 6) {
                    Text(profile.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    ProviderLogo(providerId: profile.providerId, size: 14)
                }
                AgentActivityLine(summary: summary)
                    .font(.caption)
                    .lineLimit(1)
            }
            // The text takes the room the indicators leave and never reaches them: a 14 pt gap.
            .padding(.trailing, 14 - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            // While reordering, the drag handles take the indicators' place.
            if !isEditing {
                if summary.open > 0 {
                    OpenSessionsBadge(count: summary.open, needsYou: summary.needsYou > 0)
                }
                AgentUsageRing(meter: summary.weekly)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "4 open · 1 working", the working count in the list's working blue; "No open sessions" at none.
/// The row's second line (provisional): what its newest working session is, else when it last
/// did something, else that nothing is open.
private struct AgentActivityLine: View {
    let summary: AgentSummary

    var body: some View {
        if let working = summary.latestWorking {
            let others = summary.working - 1
            // Only the session's title gives way (…); "Working on" and "+N" always show whole.
            HStack(spacing: 0) {
                Text("\(Text("Working").foregroundStyle(Color.userBubble)) \(Text("on").foregroundStyle(.secondary)) ")
                    .fixedSize()
                    .layoutPriority(2)
                Text(working.title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if others > 0 {
                    Text(" +\(others)")
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .layoutPriority(2)
                }
            }
        } else if let last = summary.lastActivity {
            Text("Last activity \(last, format: .relative(presentation: .named, unitsStyle: .abbreviated))").foregroundStyle(.secondary)
        } else {
            Text("No open sessions").foregroundStyle(.secondary)
        }
    }
}

/// The model picker's agent icon, as in Settings: its emoji centered on a gray rounded square.
struct AgentIcon: View {
    let emoji: String?

    private var tile: Color {
        #if os(iOS)
        Color(uiColor: .systemGray2)
        #else
        Color(nsColor: .systemGray)
        #endif
    }

    var body: some View {
        AgentEmoji(emoji: emoji, size: 24)
            .frame(width: 30, height: 30)
            .background(tile, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// The agent's emoji, or a neutral person where it has none.
private struct AgentEmoji: View {
    let emoji: String?
    let size: CGFloat

    var body: some View {
        Group {
            if let emoji, !emoji.isEmpty {
                Text(emoji).font(.system(size: size * 0.75))
            } else {
                Image(systemName: "person.crop.circle").font(.system(size: size * 0.8)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The account's weekly usage and how far into its week it is (the ring Manny chose, Dec 2026, to see
/// whether the usage runs ahead of the week). From the reset, a gray shade fills the track as the week
/// goes by; the usage is a line of color along it, primary (or the tint) however much is used
/// (it turned red from 80 % until Manny asked for no red, Dec 2026); seven dots outside mark where each
/// day starts, solid once it has. Without a reset there's no week to draw, only the usage ring; an empty
/// track without a reading.
private struct AgentUsageRing: View {
    enum Size {
        /// Around the agent's photo atop the list: its dots stand about 6 pt outside the 52 pt circle.
        case photo
        /// In the agent's row.
        case row

        var track: CGFloat { self == .photo ? 49 : 16.5 }
        /// The track's and the week's shade's width.
        var band: CGFloat { self == .photo ? 5 : 3.8 }
        var line: CGFloat { self == .photo ? 2.2 : 1.6 }
        var dotsRadius: CGFloat { self == .photo ? 30.2 : 11.3 }
        var dot: CGFloat { self == .photo ? 3.2 : 2 }
        var frame: CGFloat { self == .photo ? 52 : 24 }
        /// The usage ring alone, as it was before the week: diameter and width.
        var plain: (diameter: CGFloat, width: CGFloat) { self == .photo ? (49, 3) : (20, 2.6) }
    }

    let meter: ProviderUsage.Meter?
    var size: Size = .row
    /// The used part's color.
    var tint: Color = .primary
    @Environment(\.colorScheme) private var colorScheme

    private var fraction: Double? { meter.map { $0.usedPercent / 100 } }
    /// The week's gray: darker than its track, so the time gone by stands out from the time left.
    private var weekGray: Color {
        colorScheme == .dark ? Color(red: 0.64, green: 0.64, blue: 0.67) : Color(red: 0.5, green: 0.5, blue: 0.53)
    }

    var body: some View {
        // The week moves under a point an hour on the photo's ring: a minute's tick is plenty.
        TimelineView(.everyMinute) { context in
            let week = meter?.elapsed(at: context.date)
            Group {
                if let week, let fraction {
                    weekRing(fraction: fraction, week: week)
                } else {
                    plainRing
                }
            }
            .frame(width: size.frame, height: size.frame)
            .accessibilityElement()
            .accessibilityLabel(Text("Weekly usage"))
            .accessibilityValue(accessibilityValue(week: week))
        }
    }

    private func weekRing(fraction: Double, week: Double) -> some View {
        ZStack {
            Circle().stroke(colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.07), lineWidth: size.band)
            Circle()
                .trim(from: 0, to: week)
                .stroke(weekGray.opacity(colorScheme == .dark ? 0.7 : 0.6), style: StrokeStyle(lineWidth: size.band, lineCap: .butt))
                .rotationEffect(.degrees(-90))
            Circle()
                .trim(from: 0, to: max(0.02, min(fraction, 1)))
                .stroke(tint, style: StrokeStyle(lineWidth: size.line, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size.track, height: size.track)
        .overlay {
            ForEach(0..<7, id: \.self) { day in
                let start = Double(day) / 7
                let angle = start * 2 * .pi - .pi / 2
                Circle()
                    .fill(day == 0 || start <= week ? weekGray : weekGray.opacity(0.3))
                    .frame(width: size.dot, height: size.dot)
                    .offset(x: size.dotsRadius * cos(angle), y: size.dotsRadius * sin(angle))
            }
        }
    }

    private var plainRing: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.3), lineWidth: size.plain.width)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.02, min(fraction, 1)))
                    .stroke(tint, style: StrokeStyle(lineWidth: size.plain.width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: size.plain.diameter, height: size.plain.diameter)
    }

    private func accessibilityValue(week: Double?) -> Text {
        guard let fraction else { return Text("Not available") }
        let used = fraction.formatted(.percent.precision(.fractionLength(0)))
        guard let week else { return Text(verbatim: used) }
        return Text("\(used) used, day \(min(Int(week * 7) + 1, 7)) of 7")
    }
}

/// How many sessions the agent has open, on a neutral fill; a small blue dot when one of them
/// needs you (the list filter's rule). Shown only with something open.
private struct OpenSessionsBadge: View {
    let count: Int
    let needsYou: Bool

    /// A neutral gray that a white number reads on, light or dark.
    private static var fill: Color {
        #if os(iOS)
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.47, alpha: 0.32) : .systemGray2 })
        #else
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.47, alpha: 0.32) : .systemGray })
        #endif
    }

    var body: some View {
        Text(count, format: .number)
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .background(Self.fill, in: Capsule())
            // The dot is cut out of the badge first, so a 2 pt ring of whatever is behind it (the
            // cell, in the list and in the sidebar alike) sets it apart.
            .overlay(alignment: .topTrailing) {
                if needsYou { Circle().frame(width: 12, height: 12).offset(x: 4, y: -4).blendMode(.destinationOut) }
            }
            .compositingGroup()
            .overlay(alignment: .topTrailing) {
                if needsYou { Circle().fill(Color.blue).frame(width: 8, height: 8).offset(x: 2, y: -2) }
            }
            .accessibilityElement()
            .accessibilityLabel(needsYou ? Text("\(count) open, something needs you") : Text("\(count) open"))
    }
}
