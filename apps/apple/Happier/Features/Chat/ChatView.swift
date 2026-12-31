import HappierKit
import os
import SwiftUI

struct ChatView: View {
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.tasksPanelAvailable) private var tasksPanelAvailable

    var body: some View {
        SessionChatHost(sessionId: sessionId, details: details).equatable()
            .offlineNotice()
            .modifier(ForkingNotice(sessionId: sessionId))
            .modifier(MovingNotice(sessionId: sessionId))
    }

    /// What the ⓘ menu shows, as plain values.
    private var details: SessionDetailsMenu.Details {
        let session = store.sessions[sessionId]
        let items = store.transcripts[sessionId]?.items ?? []
        let pins = store.pins.pinned(sessionId: sessionId).compactMap { pin -> SessionDetailsMenu.Pin? in
            items.first { $0.seq == pin.seq }.map { SessionDetailsMenu.Pin(itemId: $0.id, title: $0.previewText) }
        }
        return SessionDetailsMenu.Details(
            sessionId: sessionId,
            agentName: session?.agentId.flatMap { Agent.displayNames[$0] },
            vendorSessionId: session?.vendorSessionId,
            hasBackground: store.transcripts[sessionId]?.subagents.isEmpty == false || store.delegatedRuns[sessionId]?.isEmpty == false
                || (session?.runtimeActivityRevision ?? 0) > 0,
            pins: pins, active: session.map { $0.status() != .offline } ?? false, archived: session?.archivedAt != nil, loaded: session != nil,
            nested: session?.parentSessionId.map { store.sessions.keys.contains($0) } ?? false,
            deletable: session?.canDelete ?? false,
            folderPath: session?.path,
            folderColor: store.folderColor(of: session),
            // Where there's no Tasks panel (iPhone), the session's own tasks are in the ⓘ menu.
            sessionTasks: tasksPanelAvailable ? nil : sessionTaskCount,
            notificationsMuted: session?.notificationsMuted == true,
            screenMachineId: screenMachineId(of: session),
            hasTerminal: session?.machineId != nil,
            movable: store.sessionMovesAvailable && store.sessionMoves[sessionId] == nil && session.map(SessionMove.canMove) == true,
            receivesWalkie: store.accountSettings?.walkieSessionId == sessionId)
    }

    /// The Mac the session runs on, when its screen can be opened from the ⓘ menu. The session
    /// says its OS (`createSessionMetadata.ts`), so this works before Machines has loaded.
    private func screenMachineId(of session: Session?) -> String? {
        guard let session, let id = session.machineId else { return nil }
        let mac = store.machines.first(where: { $0.id == id })?.canShareScreen ?? (session.metadata["os"]?.stringValue == "darwin")
        return mac ? id : nil
    }

    /// Open tasks linked to this session, or nil when none is linked at all.
    private var sessionTaskCount: Int? {
        let linked = store.tasks.filter { $0.isLinked(to: sessionId) }
        return linked.isEmpty ? nil : linked.filter(\.isOpen).count
    }

}

/// The chrome changes when its displayed menu values change. The conversation and usage retain
/// their own subscriptions, so streaming doesn't regenerate a menu that is tracking a touch.
private struct SessionChatHost: View, Equatable {
    let sessionId: String
    let details: SessionDetailsMenu.Details
    @State private var showActivity = false
    @State private var finding = false
    @State private var pinnedToEnd = true
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    /// A pinned message chosen in the ⓘ menu, for the conversation to go to.
    @State private var jumpTo: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionId == rhs.sessionId && lhs.details == rhs.details
    }

    var body: some View {
        ChatConversationView(sessionId: sessionId, showActivity: $showActivity, scrollPosition: $scrollPosition,
                             pinnedToEnd: $pinnedToEnd, finding: $finding, jumpTo: $jumpTo)
            .modifier(SessionToolbar(sessionId: sessionId, details: details, showActivity: $showActivity,
                                     finding: $finding, jumpTo: $jumpTo))
    }
}

/// What the conversation shows of its session. The conversation reads only these, so a session
/// update that changes nothing here (read position, metadata, heartbeats) doesn't redraw it.
private struct ConversationFacts: Equatable {
    var exists: Bool
    var working: Bool
    var heading: SessionHeading
    var folderColor: AccountSettings.FolderColor?
    var agentId: String?
    var thinking: AccountSettings.ThinkingDisplay
}

/// Reads the session (cheap to redraw) and hands the conversation only what it shows of it.
private struct ChatConversationView: View {
    let sessionId: String
    @Binding var showActivity: Bool
    @Binding var scrollPosition: ScrollPosition
    @Binding var pinnedToEnd: Bool
    @Binding var finding: Bool
    @Binding var jumpTo: String?
    @Environment(HappierStore.self) private var store
    /// Bumped only when "working" flips with time alone.
    @State private var statusClock = 0
    /// The account's choice as this device last knew it: its settings take a moment to arrive, and a conversation
    /// shouldn't open one way and change under the reader.
    @AppStorage("happier.chat.thinkingDisplay") private var lastThinking = AccountSettings.ThinkingDisplay.open

    var body: some View {
        let _ = statusClock
        let session = store.sessions[sessionId]
        let facts = ConversationFacts(
            exists: session != nil,
            working: session?.status(at: store.presenceDate()) == .working,
            heading: store.heading(of: session),
            folderColor: store.folderColor(of: session),
            agentId: session?.agentId,
            thinking: store.accountSettings?.thinkingDisplay ?? lastThinking)
        ChatConversationContent(sessionId: sessionId, facts: facts, showActivity: $showActivity, scrollPosition: $scrollPosition,
                                pinnedToEnd: $pinnedToEnd, finding: $finding, jumpTo: $jumpTo)
            .equatable()
            .onChange(of: store.accountSettings?.thinkingDisplay, initial: true) { _, chosen in
                if let chosen, chosen != lastThinking { lastThinking = chosen }
            }
            .task(id: sessionId) {
                // "Working" ends by itself once the session stops signalling: check every 15 s and
                // redraw only if it flipped.
                var shown = store.sessions[sessionId]?.status(at: store.presenceDate()) == .working
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    let now = store.sessions[sessionId]?.status(at: store.presenceDate()) == .working
                    if now != shown { statusClock &+= 1 }
                    shown = now
                }
            }
    }
}

/// The conversation itself: redrawn for its transcript, queue and drafts, and for `facts`, not for
/// every change to its session.
private struct ChatConversationContent: View, Equatable {
    let sessionId: String
    let facts: ConversationFacts
    @Environment(HappierStore.self) private var store
    @Environment(\.headerIsIslands) private var headerIsIslands

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionId == rhs.sessionId && lhs.facts == rhs.facts
    }
    /// The rows' actions: one object for the conversation's life, so the environment its rows read
    /// doesn't change on every update (see `ChatRowActions`).
    @State private var rowActions = ChatRowActions()
    @State private var draft = ""
    /// The synced draft text the composer last took up or saw, to tell your own edits from it.
    @State private var lastSyncedDraft = ""
    @Binding var showActivity: Bool
    /// The message open for selecting its text ("Select Text"), and where it is on screen.
    @State private var textSelectingId: String?
    @State private var textSelectingFrame = CGRect.zero
    /// A reply suggestion being dragged: dropped on the conversation, it goes to the composer.
    @State private var draggedReply: String?
    @State private var attachments: [AttachmentDraft] = []
    @State private var dropTargeted = false
    @Binding var scrollPosition: ScrollPosition
    /// Follow the newest message until the user drags away from it (`ChatScroll`).
    @Binding var pinnedToEnd: Bool
    /// Where the scroll is, written every frame: kept out of the view's state so scrolling
    /// doesn't redraw the conversation. Only what's shown from it is state (`showsJump`).
    @State private var scrollState = ChatScrollState()
    @State private var readingPlace = ReadingPlace()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsJump = false
    /// Rows last seen on screen, and when a blank viewport was last put right.
    @State private var lastBlankRepair = Date.distantPast
    /// How many of the newest rows are drawn (`ChatWindow`).
    @State private var windowLimit = ChatWindow.initial
    /// The first row drawn when the reader left the end: kept in the window while they read up.
    @State private var windowStart: String?
    @State private var revealingOlder = false
    /// Search inside this conversation.
    @Binding var finding: Bool
    @Binding var jumpTo: String?
    @State private var findQuery = ""
    @State private var findCurrentId: String?
    /// The item last asked for (a search result, a pinned message): where it's folded, it opens.
    @State private var revealed: String?
    @State private var times = MessageTimes()
    /// The row a message-search result opened, lit for a moment.
    @State private var jumpHighlightId: String?
    /// Selected transcript item ids; nil when not in selection mode.
    @State private var selected: Set<String>?
    @State private var choosingDestination = false
    /// An Edit from Here waiting for the user to say what happens to the files.
    @State private var pendingEdit: FileRestoreQuestion?
    /// `facts.thinking` as drawn: it changes once the reader's place is noted (`applyThinking`).
    @State private var drawnThinking: AccountSettings.ThinkingDisplay?

    private var queue: [PendingMessage] { store.pendingQueues[sessionId] ?? [] }

    /// Transcript items plus server-queued messages, in one list. A sent message keeps the same id
    /// (`UserText.stableId`) whether it's optimistic, queued or committed, so SwiftUI updates it in
    /// place instead of removing one bubble and inserting another. A branch's earlier conversation
    /// comes first (`HappierStore.conversationItems`). What other sessions sent waits under the header instead
    /// (`QueuedNotices`).
    private var items: [ChatItem] {
        var all = store.conversationItems(sessionId)
        let present = Set(all.compactMap { item -> String? in if case .userText(let user) = item { user.localId } else { nil } })
        for message in queue where !present.contains(message.localId) && !message.isFromSession {
            all.append(.userText(UserText(id: UserText.stableId(localId: message.localId), text: message.text,
                                          createdAt: message.createdAt, localId: message.localId, isPending: true,
                                          files: message.files, sessionMessageOrigin: message.sessionMessageOrigin)))
        }
        return all
    }

    private var thinking: AccountSettings.ThinkingDisplay { drawnThinking ?? facts.thinking }

    /// The conversation's rows, with the thinking in sight or put away.
    private func chatRows(working: Bool) -> [ChatRow] {
        ChatRow.rows(from: items, working: working, hidingThinking: thinking == .hidden)
    }

    var body: some View {
        let working = facts.working
        Group {
        ScrollView {
            // Drawn in full, not lazily: a lazy stack moved by the app's own scrolls (opening,
            // following the end) could rest on rows it had only estimated and stay blank.
            // `ChatWindow` keeps how many rows are drawn bounded.
            VStack(spacing: Self.rowSpacing) {
                let allRows = chatRows(working: working)
                let rows = Array(ChatWindow.visible(allRows, limit: windowLimit, keeping: windowStart))
                if rows.count < allRows.count || store.hasOlderMessages[sessionId] == true || store.hasOlderForkContext(sessionId) {
                    // One step back in history each time it comes into view.
                    HappierSpinner()
                        .padding()
                        .onScrollVisibilityChange(threshold: 0.01) { visible in
                            if visible { Task { await revealOlder() } }
                        }
                }
                // Straight in the stack: the rows must be the scroll target layout's own children.
                // Wrapped in a view of their own (even one that only skipped redraws) the scroll
                // stopped seeing them, kept its position on the bottom anchor and pulled the
                // reader back there on every redraw.
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, _ in
                    transcriptRow(rows, at: index, working: working)
                }
                // The running turn's work line already shows progress; the dots cover the gap before it appears.
                if working, !(rows.last.map { if case .work(_, _, true) = $0 { true } else { false } } ?? false) {
                    HStack {
                        TypingIndicator()
                        Spacer()
                    }
                    .padding(.top, 8)
                    .transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.bottomAnchor)
            }
            .scrollTargetLayout()
            .coordinateSpace(.named(ReadingPlace.content))
        }
        .environment(\.readingPlace, readingPlace)
        .onAppear { readingPlace.moved = { followReading($0) } }
        .onChange(of: MessageSpeaker.shared.speakingText == nil) { _, ended in if ended { readingEnded() } }
        // Margins, not padding: the initial bottom positioning aligns the scroll target layout's
        // frame with the viewport, so padding around it became a horizontal offset that ate the
        // left margin until the first scroll.
        .simultaneousGesture(closeTextSelection)
        #if os(iOS)
        .gesture(LeftwardSwipe { times.follow($0) } onEnd: { _ in times.letGo() })
        #endif
        .contentMargins(.horizontal, 14, for: .scrollContent)
        .contentMargins(.vertical, 10, for: .scrollContent)
        .scrollPosition($scrollPosition)
        // Opens on the newest message. Growing content doesn't pull the view down (that kept a
        // reader scrolled up from reading while the agent worked); a pinned chat follows the
        // end on its own (`onScrollGeometryChange`).
        .defaultScrollAnchor(.bottom)
        .onChange(of: items.isEmpty, initial: true) { _, isEmpty in
            // On open (including an already-loaded transcript) land on the concrete bottom
            // anchor: it renders the latest messages instead of an estimated (blank) region and
            // settles the horizontal offset on the content margin. A message-search result opens
            // at its message instead (`jumpToRequestedMessage`).
            if !isEmpty, store.messageRequest?.sessionId != sessionId {
                pinnedToEnd = true
                scrollToBottom(animated: false)
            }
        }
        .onScrollGeometryChange(for: ChatScroll.Geometry.self, of: Self.chatGeometry) { _, new in
            scrollState.geometry = new
            let jump = ChatScroll.showsJumpToLatest(new)
            if jump != showsJump { showsJump = jump }
            // Rows measured at their real height, typing dots, a streamed reply or a taller
            // composer moved the end: a pinned chat goes back to it.
            guard ChatScroll.shouldFollow(pinned: pinnedToEnd, geometry: new), !scrollState.followScheduled else { return }
            scrollState.followScheduled = true
            scrollToBottom(animated: false, onlyIfPinned: true)
        }
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { visible in
            // A lazy stack can settle on a stretch it hasn't drawn yet (a jump while rows were
            // still being measured, mostly on the Mac with a long, busy transcript) and stay
            // blank until the next scroll. Seeing no row at all, put the reader back on drawn ones.
            guard visible.isEmpty else {
                scrollState.visibleIds = visible
                return
            }
            guard !items.isEmpty, Date.now.timeIntervalSince(lastBlankRepair) > 0.5 else { return }
            lastBlankRepair = .now
            Self.scrollLog.notice("blank transcript viewport; scrolling back onto rows")
            if pinnedToEnd {
                scrollPosition.scrollTo(id: Self.bottomAnchor, anchor: .bottom)
            } else if let row = scrollState.visibleIds.first {
                scrollPosition.scrollTo(id: row, anchor: .top)
            } else {
                scrollPosition.scrollTo(id: Self.bottomAnchor, anchor: .bottom)
            }
        }
        .environment(\.thinkingDisplay, thinking)
        .onChange(of: facts.thinking, initial: true) { applyThinking() }
        .onScrollPhaseChange { old, new, context in
            // Only the user's own drags pin or unpin; programmatic scrolls don't.
            scrollState.userScrolls = new == .interacting || new == .decelerating
            if new == .interacting {
                pinnedToEnd = false
                scrollState.letGoOfReading()
            }
            if new == .idle, old == .interacting || old == .decelerating {
                pinnedToEnd = ChatScroll.isPinned(afterUserScrollTo: Self.chatGeometry(context.geometry))
            }
        }
        // Away from the end, new rows mustn't push the first drawn one out of the window: it's
        // kept from leaving the end, and again each time the window widens (load older, find).
        .onChange(of: pinnedToEnd) { _, _ in keepWindowStart() }
        .onChange(of: windowLimit) { _, _ in keepWindowStart() }
        .onChange(of: items.last?.id) { _, _ in
            // Your own message just landed (optimistic bubble): follow it to the bottom. One queued
            // from another device (it's in the server's queue) leaves a reader up in the history.
            if case .userText(let message)? = items.last, message.isPending,
               !queue.contains(where: { $0.localId == message.localId }) {
                pinnedToEnd = true
                scrollState.letGoOfReading()
                scrollToBottom()
            }
        }
        .modifier(HeaderFade())
        // Scrolled up into the history: a button back to the newest message.
        .overlay(alignment: .bottom) {
            if showsJump {
                Button {
                    AppHaptics.light()
                    pinnedToEnd = true
                    scrollState.letGoOfReading()
                    scrollToBottom()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .glassHover()
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .padding(.bottom, 10)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .accessibilityLabel(Text("Jump to latest"))
            }
        }
        .animation(.smooth(duration: 0.2), value: showsJump)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let selected {
                SelectionBar(count: selected.count) {
                    MessageClipboard.copy(selectedText(working: working))
                    AppHaptics.success()
                    withAnimation(.smooth) { self.selected = nil }
                } onSend: {
                    AppHaptics.light()
                    choosingDestination = true
                } onSelectAll: {
                    AppHaptics.selection()
                    self.selected = Set(selectableItems(working: working).map(\.id))
                } onCancel: {
                    AppHaptics.light()
                    withAnimation(.smooth) { self.selected = nil }
                }
                .sheet(isPresented: $choosingDestination) {
                    SessionPickerSheet(title: Text("Send to Session"), offers: { $0.id != sessionId }) { destination in
                        let text = selectedText(working: working)
                        withAnimation(.smooth) { self.selected = nil }
                        Task {
                            await store.send(text, to: destination.id)
                            store.openRequest = destination.id
                        }
                    }
                }
            } else {
            VStack(spacing: 0) {
            OidoListeningBar(sessionId: sessionId)
            if MessageSpeaker.shared.showsPlayer(in: sessionId) {
                SpeechControls()
                    .padding(.top, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Composer(sessionId: sessionId, text: $draft, attachments: $attachments, working: working) { attachments in
                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty || !attachments.isEmpty else { return }
                draft = ""
                pinnedToEnd = true
                scrollToBottom()
                Task { await store.send(text, attachments: attachments, to: sessionId) }
            } onStop: {
                Task { await store.abort(sessionId) }
            } onShowActivity: {
                showActivity = true
            }
            }
            .animation(.smooth(duration: 0.25), value: MessageSpeaker.shared.speakingText != nil)
            }
        }
    }
        .safeAreaInset(edge: .top, spacing: 0) {
            let waiting = queue.filter(\.isFromSession)
            VStack(spacing: 0) {
            if !waiting.isEmpty {
                QueuedNotices(messages: waiting, sessionId: sessionId, working: facts.working)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if finding {
                let matches = TranscriptSearch.matches(in: items, query: findQuery)
                FindBar(query: $findQuery, matches: matches, currentId: $findCurrentId,
                        searchingOlder: !findQuery.isEmpty && store.hasOlderMessages[sessionId] == true) {
                    withAnimation(.smooth(duration: 0.2)) {
                        finding = false
                        findQuery = ""
                        findCurrentId = nil
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            }
            .animation(.smooth(duration: 0.25), value: waiting.map(\.id))
        }
        .onChange(of: findCurrentId) { _, id in if let id { reveal(id) } }
        .onChange(of: jumpTo) { _, id in
            guard let id else { return }
            jumpTo = nil
            reveal(id)
        }
        .environment(\.messageTimes, times)
        .task(id: pendingMessageJump) { await jumpToRequestedMessage() }
        .task(id: finding && !findQuery.isEmpty) {
            // The transcript is end-to-end encrypted: searching it means having it here, all of it.
            guard finding, !findQuery.isEmpty else { return }
            while store.hasOlderMessages[sessionId] == true, !Task.isCancelled {
                let before = store.transcripts[sessionId]?.minSeq
                await store.loadOlder(sessionId)
                if store.transcripts[sessionId]?.minSeq == before { break }
            }
        }
        // Read again when the session switches agent: the limits are the new provider's.
        .task(id: "\(sessionId)|\(facts.agentId ?? "")") {
            // The provider's limits, read again as often as the daemon refreshes them.
            while !Task.isCancelled {
                await store.refreshProviderUsage(sessionId)
                let interval = max(30, store.providerUsage[sessionId]?.staleAfter ?? 300)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle(facts.heading.title)
        .background {
            // Held by views of their own so the conversation keeps its state when the window or the session's
            // parent changes. In islands the title has both (`SessionComputerButton`), and the iPhone's bar would
            // draw the subtitle again under it.
            if !headerIsIslands {
                Color.clear.navigationSubtitle(facts.heading.subtitle)
                // A sub-session's title opens the session it belongs to (Manny's ask, Dec 2026). Only there: an
                // empty title menu still shows its chevron.
                if let parent = facts.heading.parent {
                    Color.clear.toolbarTitleMenu {
                        Button(parent.openTitle, systemImage: SessionHeading.Parent.openSymbol) { store.open(parent) }
                    }
                }
            }
        }
        .overlay {
            if items.isEmpty {
                if let error = store.transcriptErrors[sessionId] {
                    ContentUnavailableView {
                        Label("Couldn't Load Messages", systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { store.retryLoading(sessionId) }
                            .buttonStyle(.glassProminent)
                            .glassHover()
                    }
                } else if store.loadingTranscripts.contains(sessionId) {
                    HappierSpinner(size: HappierSpinner.hero)
                }
            }
        }
        // Drop a screenshot thumbnail, a photo or a file anywhere on the conversation to attach it.
        .dropDestination(for: DroppedAttachment.self) { items, _ in
            if let reply = draggedReply {
                draggedReply = nil
                appendToDraft(reply)
                return true
            }
            // A session row dragged over from the list isn't a file to attach.
            let files = items.map(\.draft).filter { !SessionDrag.isPayload($0.data) }
            AttachmentLoader.add(files, to: $attachments, store: store)
            return !files.isEmpty
        } isTargeted: { targeted in
            withAnimation(.smooth(duration: 0.2)) { dropTargeted = targeted && draggedReply == nil }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Color.userBubble, style: StrokeStyle(lineWidth: 2.5, dash: [10, 6]))
                    .background(Color.userBubble.opacity(0.08), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .overlay {
                        Label("Drop to attach", systemImage: "paperclip")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .glassEffect()
                    }
                    .padding(10)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .environment(\.chatRowActions, rowActions)
        .modifier(EditFilesQuestion(pending: $pendingEdit))
        // Your bubbles in the project folder's color, when it has one.
        .environment(\.userBubbleColor, facts.folderColor?.color ?? .userBubble)
        .background { FolderWash(color: facts.folderColor?.color) }
        .environment(\.textSelectingId, textSelectingId)
        .modifier(SessionFilePreview(sessionId: sessionId))
        .onAppear {
            connectRowActions()
            // What you were typing here before switching away, synced or not.
            if draft.isEmpty, let local = store.localDraft(sessionId) { draft = local }
        }
        .onChange(of: store.syncedDrafts[sessionId], initial: true) { _, synced in
            // A draft from another device fills the composer unless you've typed over it here.
            guard let synced else { return }
            if draft == lastSyncedDraft || draft.isEmpty { draft = synced.text }
            lastSyncedDraft = synced.text
        }
        .onChange(of: draft) { _, text in
            store.draftChanged(sessionId, text: text)
            // Dropped straight into the field (the text view took it): the drag is over.
            draggedReply = nil
        }
        .onChange(of: store.draftSeeds[sessionId], initial: true) { _, seed in
            // Text restored by "Restore to Here" or carried into a fork.
            guard let seed else { return }
            draft = seed
            store.draftSeeds[sessionId] = nil
        }
    }

    /// One transcript row with its date separator above and its time below, as its neighbours call for.
    @ViewBuilder
    private func transcriptRow(_ rows: [ChatRow], at index: Int, working: Bool) -> some View {
        let row = rows[index]
        let previous = index > 0 ? rows[index - 1] : nil
        let next = index + 1 < rows.count ? rows[index + 1] : nil
        if previous.map({ !Calendar.current.isDate(row.createdAt, inSameDayAs: $0.createdAt) }) ?? true {
            Text(ChatDate.dayLabel(row.createdAt))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.top, 14)
                .padding(.bottom, 6)
        }
        HStack(alignment: .center, spacing: 10) {
            if let selected, case .item(let item) = row, MessageSelection.isSelectable(item) {
                Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected.contains(item.id) ? Color.userBubble : Color.secondary)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            rowContent(row, previous: previous, next: next, working: working)
                .modifier(MessageTimeWhen(row: row))
                .environment(\.borrowedInto, origin(of: row) != sessionId ? sessionId : nil)
                .allowsHitTesting(selected == nil)
        }
        .background {
            if (finding && findCurrentId != nil && ChatRow.rowId(showing: findCurrentId!, in: [row]) != nil) || row.id == jumpHighlightId {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.yellow.opacity(0.28))
                    .padding(-4)
            }
        }
        .contentShape(Rectangle())
        // Row taps toggle selection only in selection mode; otherwise the bubble's own controls win.
        .gesture(TapGesture().onEnded {
            guard case .item(let item) = row, MessageSelection.isSelectable(item) else { return }
            if selected != nil { AppHaptics.selection() }
            if self.selected?.contains(item.id) == true { self.selected?.remove(item.id) } else { self.selected?.insert(item.id) }
        }, including: selected == nil ? .subviews : .all)
        .padding(.top, previous.map { Side($0) == Side(row) ? 4 : 12 } ?? 0)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scrollState.rowHeights[row.id] = $0 }
    }

    @ViewBuilder
    private func rowContent(_ row: ChatRow, previous: ChatRow?, next: ChatRow?, working: Bool) -> some View {
        switch row {
        case .item(.userText(let user)) where user.isPending && queue.contains { $0.localId == user.localId }:
            if let queued = queue.first(where: { $0.localId == user.localId }) {
                PendingBubble(message: queued, sessionId: sessionId, working: working)
            }
        case .item(let item):
            ChatItemView(item: item, sessionId: origin(of: row), tail: Side(row) != next.map(Side.init) || working && next == nil)
        case .work(let steps, _, let inProgress):
            // Duration runs from the message before these steps to the agent's next message.
            WorkRow(steps: steps, inProgress: inProgress,
                    startedAt: previous.flatMap { if case .item = $0 { $0.createdAt } else { nil } },
                    endedAt: next.flatMap { Side($0) == .agent ? $0.createdAt : nil },
                    sessionId: origin(of: row), showing: revealed)
        case .updates(let items, _):
            UpdatesRow(items: items, sessionId: origin(of: row), showing: revealed)
        }
    }

    /// The conversation a row belongs to: in a branch, its earlier rows are the conversation it
    /// came from, so their actions (files, branching again) act there.
    private func origin(of row: ChatRow) -> String {
        row.firstItemId.flatMap { store.forkContextSession(ofItem: $0, in: sessionId) } ?? sessionId
    }

    // MARK: Selection

    private func selectableItems(working: Bool) -> [ChatItem] {
        chatRows(working: working).compactMap { row in
            if case .item(let item) = row, MessageSelection.isSelectable(item) { return item }
            return nil
        }
    }

    private func selectedText(working: Bool) -> String {
        let chosen = selectableItems(working: working).filter { selected?.contains($0.id) == true }
        let agentName = facts.agentId.flatMap { Agent.displayNames[$0] } ?? String(localized: "Agent")
        return MessageSelection.clipboardText(chosen, agentName: agentName)
    }

    /// Scrolls to a concrete view at the end of the transcript, after the new bubble has been laid
    /// out. Scrolling to an *edge* while a LazyVStack is still growing can land on an unrealized
    /// region and leave the viewport blank until the user scrolls; a concrete id forces it to render.
    private static let scrollLog = Logger(subsystem: "dev.happier.apple", category: "chat-scroll")

    /// A tap outside the message being selected puts it back to normal.
    private var closeTextSelection: some Gesture {
        SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
            guard textSelectingId != nil, !textSelectingFrame.contains(tap.location) else { return }
            withAnimation(.smooth(duration: 0.2)) { textSelectingId = nil }
        }
    }

    /// Goes to an item of the conversation, opening the line it's folded in.
    private func reveal(_ itemId: String) {
        pinnedToEnd = false
        scrollState.letGoOfReading()
        let rows = chatRows(working: facts.working)
        guard let row = ChatRow.rowId(showing: itemId, in: rows) else { return }
        revealed = itemId
        // An older one may lie outside the drawn window: widen it first, then scroll.
        windowLimit = ChatWindow.limit(including: row, in: rows, current: windowLimit)
        Task { @MainActor in
            await Task.yield()
            withAnimation(.smooth) { scrollPosition.scrollTo(id: row, anchor: .center) }
        }
    }

    /// What the rows' actions do here; set once (they write this view's state, which outlives copies).
    private func connectRowActions() {
        rowActions.beginMessageSelection = { id in
            AppHaptics.selection()
            withAnimation(.smooth) { selected = [id] }
        }
        rowActions.readFromHere = { id in
            AppHaptics.light()
            MessageSpeaker.shared.readFromHere(id, in: sessionId, store: store)
        }
        rowActions.editInComposer = { text in appendToDraft(text) }
        rowActions.editFromHere = { message, text in
            // A question SwiftUI couldn't show (a sheet was up) is still set and would keep the
            // next one from showing: cleared here, the next arrives after the dry run as a change.
            pendingEdit = nil
            Task {
                if let question = await store.editFromHere(message, in: sessionId, text: text) { pendingEdit = question }
            }
        }
        rowActions.beginTextSelection = { id in
            AppHaptics.light()
            withAnimation(.smooth(duration: 0.2)) { textSelectingId = id }
        }
        rowActions.reportTextSelectionFrame = { frame in textSelectingFrame = frame }
        rowActions.replyDragStarted = { text in draggedReply = text }
    }

    /// Adds text to what's being written, a space apart.
    private func appendToDraft(_ text: String) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = text
        } else {
            draft += (draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " ") + text
        }
    }

    /// A message-search result to show in this conversation, once its first page has loaded: the
    /// transcript appears before the store knows whether older pages exist, and a jump started in
    /// between would stop short at the newest page.
    private var pendingMessageJump: MessageRequest? {
        guard let request = store.messageRequest, request.sessionId == sessionId, store.transcripts[sessionId] != nil,
              !store.loadingTranscripts.contains(sessionId) else { return nil }
        return request
    }

    /// Opens the conversation at the message a search found: older pages load until it is in the
    /// transcript (it grows back from the newest page), then it scrolls into view, lit for a moment.
    private func jumpToRequestedMessage() async {
        guard let request = pendingMessageJump else { return }
        // Cleared last: clearing it changes this task's id, which would cancel the jump midway.
        defer { if store.messageRequest == request { store.messageRequest = nil } }
        // Among the branch's own rows: those borrowed from where it came from have their own seqs.
        func rowId() -> String? {
            ChatRow.rowId(showingSeq: request.seq, in: chatRows(working: facts.working).filter { origin(of: $0) == sessionId })
        }
        while rowId() == nil, store.hasOlderMessages[sessionId] == true, !Task.isCancelled {
            let before = store.transcripts[sessionId]?.minSeq
            if let before, before <= request.seq { break }
            await store.loadOlder(sessionId)
            if store.transcripts[sessionId]?.minSeq == before { break }
        }
        guard !Task.isCancelled, let target = rowId() else { return }
        // Let the opened conversation lay out before moving it.
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        pinnedToEnd = false
        scrollState.letGoOfReading()
        revealed = items.first { item in
            switch item {
            case .userText(let said): said.seq == request.seq
            case .agentText(let said): said.seq == request.seq && !said.isThinking
            default: false
            }
        }?.id
        windowLimit = ChatWindow.limit(including: target, in: chatRows(working: facts.working), current: windowLimit)
        await Task.yield()
        withAnimation(.smooth) { scrollPosition.scrollTo(id: target, anchor: .center) }
        guard request.lit else { return }
        jumpHighlightId = target
        try? await Task.sleep(for: .seconds(2.5))
        if jumpHighlightId == target { withAnimation(.easeOut(duration: 0.6)) { jumpHighlightId = nil } }
    }

    /// Opens, folds or hides the thinking without losing the reader's place: the first message in view stays at the same
    /// height on screen, whatever is folded or unfolded above it. A conversation at its end follows it, as always.
    private func applyThinking() {
        guard drawnThinking != nil else {
            drawnThinking = facts.thinking
            return
        }
        let before = ChatWindow.visible(chatRows(working: facts.working), limit: windowLimit, keeping: windowStart)
        let visible = Set(scrollState.visibleIds)
        // `scrollTo(y:)` counts from under the header.
        let offset = scrollState.geometry.map { $0.offsetY + $0.topInset }
        drawnThinking = facts.thinking
        guard !pinnedToEnd, let offset else { return }

        // The same stretch of history stays drawn, in more rows or fewer.
        let all = ChatRow.rows(from: items, working: facts.working, hidingThinking: facts.thinking == .hidden)
        guard let start = before.first?.firstItemId.flatMap({ ChatRow.rowId(showing: $0, in: all) }),
              let first = all.firstIndex(where: { $0.id == start }) else { return }
        windowStart = start
        windowLimit = all.count - first
        let after = all[first...]

        let kept = Set(after.map(\.id))
        let shown = before.filter { visible.contains($0.id) }
        let message = shown.first { if case .item = $0 { kept.contains($0.id) } else { false } }?.id
        let line = shown.first?.firstItemId.flatMap { ChatRow.rowId(showing: $0, in: Array(after)) }
        func above(_ id: String, in rows: ArraySlice<ChatRow>) -> CGFloat {
            rows.prefix { $0.id != id }.reduce(0) { $0 + (scrollState.rowHeights[$1.id] ?? 0) + Self.rowSpacing }
        }
        let old = message.map { above($0, in: before) }
        Task { @MainActor in
            await Task.yield()
            if let message, let old {
                scrollPosition.scrollTo(y: offset + above(message, in: after) - old)
            } else if let line {
                // Nothing but a thought filled the screen: the line it went into.
                scrollPosition.scrollTo(id: line, anchor: .top)
            }
        }
    }

    private func keepWindowStart() {
        windowStart = pinnedToEnd ? nil : ChatWindow.visible(chatRows(working: facts.working),
                                                             limit: windowLimit, keeping: windowStart).first?.id
    }

    /// The sentence being read aloud goes on: the conversation follows it, moving only when it's out of sight. Whoever
    /// scrolls somewhere else is left there until what's read is in sight again.
    private func followReading(_ spot: ReadingPlace.Spot) {
        let speaker = MessageSpeaker.shared
        let sentence = ChatScrollState.SentenceRead(message: speaker.speakingText, number: spot.sentence)
        // The same one, moved by what changed above it.
        guard sentence != scrollState.sentenceRead else { return }
        // A reading that starts takes along who asked for it or who is at the end, not a reader up in the history.
        if scrollState.sentenceRead == nil { scrollState.followsReading = pinnedToEnd || speaker.queue.current?.picked == true }
        scrollState.sentenceRead = sentence
        guard !finding, selected == nil, !scrollState.userScrolls, let geometry = scrollState.geometry else { return }
        guard let target = ChatScroll.target(showing: spot.top, to: spot.bottom, in: geometry) else {
            scrollState.followsReading = true
            return
        }
        guard scrollState.followsReading else { return }
        if pinnedToEnd {
            pinnedToEnd = false
            scrollState.returnsToEnd = true
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.5)) { scrollPosition.scrollTo(y: target) }
    }

    /// Everything was read: who was at the end goes back to it. Not when it was stopped halfway.
    private func readingEnded() {
        if scrollState.returnsToEnd, let last = scrollState.sentenceRead, let message = last.message,
           last.number == SpokenText.sentences(markdown: message).count - 1 {
            pinnedToEnd = true
            scrollToBottom()
        }
        scrollState.returnsToEnd = false
        scrollState.sentenceRead = nil
    }

    private func scrollToBottom(animated: Bool = true, onlyIfPinned: Bool = false) {
        Task { @MainActor in
            await Task.yield()
            defer { scrollState.followScheduled = false }
            if onlyIfPinned, !pinnedToEnd { return }
            // A chat that fits on screen already rests on its end (bottom-anchored); an id-anchored
            // scroll would push the last message under the composer.
            if scrollState.geometry?.fitsOnScreen == true { return }
            if animated {
                withAnimation(.smooth(duration: 0.3)) { scrollPosition.scrollTo(id: Self.bottomAnchor, anchor: .bottom) }
            } else {
                scrollPosition.scrollTo(id: Self.bottomAnchor, anchor: .bottom)
            }
        }
    }

    private static func chatGeometry(_ g: ScrollGeometry) -> ChatScroll.Geometry {
        ChatScroll.Geometry(offsetY: g.contentOffset.y, containerHeight: g.containerSize.height,
                            contentHeight: g.contentSize.height, topInset: g.contentInsets.top)
    }

    private static let bottomAnchor = "chat-bottom"
    private static let rowSpacing: CGFloat = 2

    /// One step back in history: more of what is already loaded, or the page before it. The
    /// oldest message drawn stays in place and the new rows land above it, out of view, so the
    /// next step waits until you scroll up to the loader again. Only while the transcript doesn't
    /// fill the screen (a page of agent steps folds into one line) do steps follow on their own.
    private func revealOlder() async {
        guard !revealingOlder else { return }
        revealingOlder = true
        defer { revealingOlder = false }
        for _ in 0..<20 {
            let filled = scrollState.geometry?.fitsOnScreen == false
            let allRows = chatRows(working: false)
            let shown = ChatWindow.visible(allRows, limit: windowLimit, keeping: windowStart)
            let anchor = shown.first { if case .item = $0 { true } else { false } }?.id
            if allRows.count > shown.count {
                windowLimit = shown.count + ChatWindow.step
            } else if store.hasOlderMessages[sessionId] == true {
                await store.loadOlder(sessionId)
                windowLimit = chatRows(working: false).count
            } else if store.hasOlderForkContext(sessionId) {
                // A branch, all its own history here: the conversation it came from, a page at a time.
                await store.loadOlderForkContext(sessionId)
                windowLimit = chatRows(working: false).count
            } else {
                return
            }
            if filled {
                if let anchor {
                    await Task.yield()
                    scrollPosition.scrollTo(id: anchor, anchor: .top)
                }
                return
            }
            // Let the new rows lay out before checking whether the screen is full now.
            try? await Task.sleep(for: .milliseconds(80))
        }
    }


}

/// A branch is being made from this conversation (`HappierStore.fork`). It can take a while (the
/// daemon may replay the conversation into a new session), so it says so until the branch opens.
private struct ForkingNotice: ViewModifier {
    let sessionId: String
    @Environment(HappierStore.self) private var store

    func body(content: Content) -> some View {
        let forking = store.isForking(from: sessionId)
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if forking {
                    Label {
                        Text("Making a branch from here…")
                    } icon: {
                        ProgressView().controlSize(.small)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .accessibilityElement(children: .combine)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: forking)
    }
}

/// Asks what happens to the files before an edit branches the conversation
/// (`HappierStore.editFromHere`): restore them too, or leave them; or, without a restore point,
/// edit anyway. Hosted by the conversation so the question stays up when the row that asked
/// scrolls away.
private struct EditFilesQuestion: ViewModifier {
    @Binding var pending: FileRestoreQuestion?
    @Environment(HappierStore.self) private var store

    func body(content: Content) -> some View {
        content
            .confirmationDialog(pending?.files != nil ? Text("Restore Files Too?") : Text("Files Can't Be Restored"),
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { question in
                if question.files != nil {
                    Button("Edit and Restore Files", role: .destructive) {
                        AppHaptics.warning()
                        answer(question, restoringFiles: true)
                    }
                    Button("Edit Only") { answer(question, restoringFiles: false) }
                } else {
                    Button("Edit Anyway") { answer(question, restoringFiles: false) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { question in
                if let files = question.files {
                    Text("^[\(files.count) file](inflect: true) changed after this message. Restoring puts them back the way they were, in the folder every conversation here shares. Other changes, like those made by shell commands, stay as they are.")
                } else {
                    Text("There's no restore point for this message, so the files stay as they are.")
                }
            }
    }

    private func answer(_ question: FileRestoreQuestion, restoringFiles: Bool) {
        Task { await store.editFromHere(answering: question, restoringFiles: restoringFiles) }
    }
}

extension EnvironmentValues {
    /// The branch showing this row, when the row is borrowed from the conversation it came from:
    /// reading it or branching from it again applies there, but what continues the conversation
    /// (a reply option, the read-aloud player) belongs to the branch, and pins and rewinds don't
    /// apply.
    @Entry var borrowedInto: String? = nil
}

/// The toolbar and its presentations own a separate update boundary from the live transcript.
/// Usage observes the store inside its own toolbar content; a token update must not replace the
/// native menu's actions while UIKit is tracking a touch.
private struct SessionToolbar: ViewModifier {
    let sessionId: String
    let details: SessionDetailsMenu.Details
    /// The tasks linked to this session (iPhone, from the ⓘ menu).
    @State private var showSessionTasks = false
    @State private var showOidoListen = false
    @State private var screenMachineId: String?
    @State private var terminalPlace: TerminalPlace?
    @State private var moving: Move?
    @Binding var showActivity: Bool
    @Binding var finding: Bool
    @Binding var jumpTo: String?
    @Environment(HappierStore.self) private var store
    @State private var showInfo = false
    @State private var showUsage = false
    @State private var renaming: Session?
    @State private var showBrowser = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(BrowserModel.self) private var browser

    /// The iPhone, or a small iPad window, a conversation's own too: with three buttons its title had no room
    /// left at all (Manny, Dec 2026).
    private var isNarrow: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    /// "Move Session", with a computer already chosen or not.
    private struct Move: Identifiable {
        let machineId: String?
        var id: String { machineId ?? "" }
    }

    func body(content: Content) -> some View {
        // The title matters most: at most three buttons beside it, and in a narrow bar only ⓘ, with
        // everything else (`SessionToolbarLayout`).
        let slots = SessionToolbarLayout.slots(isNarrow: isNarrow)
        content
            #if os(macOS)
            // Search keeps its shortcut now that it lives in the ⓘ menu.
            .background {
                Button("Search Here") { startFinding() }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            #endif
            .environment(\.headerIsIslands, isNarrow)
            .toolbar {
                #if os(iOS)
                if isNarrow {
                    // In the title's place, which the bar fits between its buttons. Not one more item: when those
                    // don't fit by a point, the bar puts them all away in a "…", ≡ included.
                    ToolbarItem(placement: .principal) { SessionComputerButton(details: details, showsTitle: true, perform: perform) }
                } else {
                    ToolbarSpacer(.fixed, placement: .topBarLeading)
                    ToolbarItem(placement: .topBarLeading) { SessionComputerButton(details: details, perform: perform) }
                        .sharedBackgroundVisibility(.hidden)
                }
                #else
                ToolbarItem(placement: .navigation) { SessionComputerButton(details: details, perform: perform) }
                #endif
                if slots.contains(.readAloud) {
                    ToolbarItem(placement: .primaryAction) { AutoReadButton(sessionId: sessionId, color: details.folderColor?.color ?? .userBubble) }
                }
                SessionUsageToolbar(sessionId: sessionId, isNarrow: isNarrow)
                ToolbarItem(placement: .primaryAction) {
                    SessionDetailsMenu(details: details, readAloudInMenu: !slots.contains(.readAloud), usageInMenu: isNarrow, perform: perform).equatable()
                }
            }
            .modifier(RenameSessionAlert(session: $renaming))
            .remoteScreen(machineId: $screenMachineId)
            .terminal(at: $terminalPlace)
            .sheet(item: $moving) { move in
                MoveSessionSheet(sessionId: sessionId, to: move.machineId)
            }
            .sheet(isPresented: $showOidoListen) {
                OidoListenSheet(sessionId: sessionId)
            }
            .sheet(isPresented: $showSessionTasks) {
                TasksView(openSessionId: sessionId, onlyThisSession: true)
            }
            .sheet(isPresented: $showActivity) {
                AgentActivitySheet(sessionId: sessionId)
                    .environment(\.userBubbleColor, details.folderColor?.color ?? .userBubble)
                    #if os(macOS)
                    .frame(minWidth: 480, minHeight: 520)
                    #endif
            }
            .sheet(isPresented: $showBrowser) {
                BrowserView(inSheet: true)
            }
            .sheet(isPresented: $showUsage) {
                SessionUsageSheet(sessionId: sessionId)
            }
            .sheet(isPresented: $showInfo) {
                SessionInfoView(sessionId: sessionId)
                    #if os(macOS)
                    .frame(minWidth: 480, minHeight: 560)
                    #endif
            }
    }

    private func startFinding() {
        AppHaptics.light()
        withAnimation(.smooth(duration: 0.2)) { finding = true }
    }

    /// The browser on this session's tab: its own window on the Mac and iPad, a sheet on the iPhone.
    private func openBrowser() {
        AppHaptics.light()
        browser.showTab(for: sessionId)
        if supportsMultipleWindows {
            openWindow(id: BrowserWindow.id, value: BrowserWindow.value)
        } else {
            showBrowser = true
        }
    }

    private func perform(_ action: SessionDetailsMenu.Action) {
        switch action {
        case .info: AppHaptics.light(); showInfo = true
        case .usage: AppHaptics.light(); showUsage = true
        case .search: startFinding()
        case .background: AppHaptics.light(); showActivity = true
        case .sessionTasks: AppHaptics.light(); showSessionTasks = true
        case .listenWithOido: AppHaptics.light(); showOidoListen = true
        case .toggleReadAloud:
            AppHaptics.light()
            MessageSpeaker.shared.toggleAutoRead(sessionId, store: store)
        case .toggleWalkie:
            AppHaptics.selection()
            store.toggleWalkie(sessionId)
        case .toggleNotifications:
            AppHaptics.selection()
            let muted = store.sessions[sessionId]?.notificationsMuted == true
            Task { await store.setNotificationsMuted(!muted, in: sessionId) }
        case .openInWindow: openWindow(id: SessionWindow.id, value: sessionId)
        case .browser: openBrowser()
        case .viewScreen: AppHaptics.light(); screenMachineId = details.screenMachineId
        case .terminal: AppHaptics.light(); terminalPlace = .session(sessionId)
        case .moveToMachine(let machineId): AppHaptics.light(); moving = Move(machineId: machineId)
        case .folderColor(let color):
            AppHaptics.light()
            if let path = store.sessions[sessionId]?.path { store.setFolderColor(color, forPath: path) }
        case .rename: AppHaptics.light(); renaming = store.sessions[sessionId]
        case .moveToTopLevel:
            AppHaptics.confirm()
            Task { await store.nest(sessionId, under: nil) }
        case .jump(let itemId):
            AppHaptics.selection()
            jumpTo = itemId
        case .stopAgent:
            AppHaptics.warning()
            Task { await store.abort(sessionId) }
        case .stopSession: AppHaptics.warning(); store.requestStop(sessionId)
        case .archive:
            AppHaptics.confirm()
            Task { await store.archive(sessionId) }
        case .unarchive:
            AppHaptics.confirm()
            Task { await store.unarchive(sessionId) }
        case .delete:
            AppHaptics.warning()
            if let session = store.sessions[sessionId] { store.requestDelete(session) }
        }
    }
}

private struct SessionUsageToolbar: ToolbarContent {
    let sessionId: String
    let isNarrow: Bool
    @Environment(HappierStore.self) private var store

    var body: some ToolbarContent {
        let usage = SessionUsage(sessionId, in: store)
        if let usage, usage.slots(isNarrow: isNarrow).contains(.usage) {
            ToolbarItem(placement: .primaryAction) { SessionUsageButton(usage: usage) }
        }
    }
}

private extension SessionUsage {
    func slots(isNarrow: Bool) -> [SessionToolbarLayout.Slot] {
        SessionToolbarLayout.slots(isNarrow: isNarrow, usage: [contextFraction, weeklyFraction])
    }
}

/// Which side of the conversation an item sits on, for grouping and bubble tails.
private enum Side: Equatable {
    case user, agent, center
    init(_ row: ChatRow) {
        switch row {
        case .item(.userText(let message)): self = message.sessionNotice == nil && message.sessionMessageOrigin == nil ? .user : .center
        case .item(.agentText), .item(.toolCall), .work: self = .agent
        case .item(.event), .updates: self = .center
        }
    }
}

/// Your messages, the agent's and the files it sent say when they came (`MessageTimes`).
private struct MessageTimeWhen: ViewModifier {
    let row: ChatRow

    func body(content: Content) -> some View {
        let isMessage = switch row {
        case .item(.userText), .item(.agentText): true
        case .item(.toolCall(let tool)): tool.sentFiles != nil
        default: false
        }
        if isMessage, Side(row) != .center { content.messageTime(row.createdAt, mine: Side(row) == .user) } else { content }
    }
}

private extension ChatItem {
    var seq: Int? {
        switch self {
        case .userText(let message): message.seq
        case .agentText(let message): message.seq
        default: nil
        }
    }

    var previewText: String {
        let text: String = switch self {
        case .userText(let message): message.text
        case .agentText(let message): message.text
        case .toolCall(let tool): tool.name
        case .event(let event): event.summary
        }
        return String(text.prefix(60))
    }
}

/// Replaces the composer while selecting messages (RN `TranscriptSelectionToolbar`).
private struct SelectionBar: View {
    let count: Int
    let onCopy: () -> Void
    let onSend: () -> Void
    let onSelectAll: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button("Cancel", role: .cancel, action: onCancel)
                .buttonStyle(.glass)
                .glassHover()
            Spacer(minLength: 0)
            Text(count == 1 ? String(localized: "1 selected") : String(localized: "\(count) selected"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Menu {
                Button("Select All", systemImage: "checkmark.circle", action: onSelectAll)
                Button("Send to Session…", systemImage: "arrowshape.turn.up.right", action: onSend)
                    .disabled(count == 0)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.button)
            .buttonStyle(.glass)
            .glassHover()
            .buttonBorderShape(.circle)
            Button("Copy", action: onCopy)
                .buttonStyle(.glassProminent)
                .glassHover()
                .disabled(count == 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Search inside the open conversation: a field, how many messages match, and arrows to walk
/// them from the newest up; the message in view is highlighted in the transcript. Laid out like
/// the drawer's search: the glass field, and a glass X beside it to put it away.
private struct FindBar: View {
    @Binding var query: String
    /// Matching message ids, oldest first.
    let matches: [String]
    @Binding var currentId: String?
    let searchingOlder: Bool
    let onDone: () -> Void
    @FocusState private var focused: Bool

    private var index: Int? { currentId.flatMap { matches.firstIndex(of: $0) } }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search Here", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onSubmit { step(-1) }
                if searchingOlder {
                    HappierSpinner(size: HappierSpinner.mini)
                        .accessibilityLabel(Text("Searching older messages"))
                }
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(position)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button { step(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled((index ?? 0) <= 0)
                    .accessibilityLabel(Text("Older match"))
                Button { step(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(index.map { $0 >= matches.count - 1 } ?? true)
                    .accessibilityLabel(Text("Newer match"))
            }
            .buttonStyle(.pressable)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .glassEffect(.regular.interactive(), in: Capsule())
            Button { AppHaptics.light(); onDone() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .glassHover()
            .buttonBorderShape(.circle)
            .accessibilityLabel(Text("Close Search"))
        }
        .onAppear { focused = true }
        .onChange(of: matches) { _, matches in
            // A new search starts at the newest match; older pages arriving keep the one in view.
            if currentId.map(matches.contains) != true { currentId = matches.last }
        }
        #if os(macOS)
        .onExitCommand(perform: onDone)
        #endif
    }

    /// "1 of 12" counts from the newest.
    private var position: String {
        guard !matches.isEmpty else { return String(localized: "No results") }
        let fromNewest = matches.count - (index ?? matches.count - 1)
        return String(localized: "\(fromNewest) of \(matches.count)")
    }

    private func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        let next = min(max((index ?? matches.count - 1) + delta, 0), matches.count - 1)
        if currentId != matches[next] { AppHaptics.selection() }
        currentId = matches[next]
    }
}

/// The ⓘ menu, grouped by navigation, session actions, then stop/archive. Compared by its
/// displayed values so unrelated session updates don't rebuild it while it is open.
struct SessionDetailsMenu: View, Equatable {
    struct Pin: Equatable {
        let itemId: String
        let title: String
    }

    struct Details: Equatable {
        let sessionId: String
        let agentName: String?
        let vendorSessionId: String?
        let hasBackground: Bool
        let pins: [Pin]
        let active: Bool
        let archived: Bool
        let loaded: Bool
        let nested: Bool
        let deletable: Bool
        let folderPath: String?
        let folderColor: AccountSettings.FolderColor?
        /// Open tasks linked to this session; nil hides the entry (none linked, or a Tasks panel exists).
        var sessionTasks: Int? = nil
        var notificationsMuted = false
        /// The session's Mac, when its screen can be opened (Happier Screen, a Mac only).
        var screenMachineId: String? = nil
        /// The session says its machine, so a shell can be opened there.
        var hasTerminal = false
        /// It can go to another machine, and isn't on its way to one.
        var movable = false
        /// What's said with the walkie-talkie comes here.
        var receivesWalkie = false
    }

    enum Action {
        case info, usage, search, openInWindow, browser, rename, moveToTopLevel, background, jump(String), stopAgent, stopSession, archive, unarchive, delete, sessionTasks, toggleNotifications, toggleReadAloud, toggleWalkie, listenWithOido, viewScreen, terminal, moveToMachine(String?)
        case folderColor(AccountSettings.FolderColor?)
    }

    let details: Details
    /// No room for "read aloud" in the bar (`SessionToolbarLayout`).
    let readAloudInMenu: Bool
    /// Nor for the usage, which comes out to the bar only when it's running out.
    let usageInMenu: Bool
    let perform: (Action) -> Void
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.inSessionWindow) private var inSessionWindow

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.details == rhs.details && lhs.readAloudInMenu == rhs.readAloudInMenu && lhs.usageInMenu == rhs.usageInMenu
    }

    var body: some View {
        Menu {
            // What's used most; the rest is one level down (Manny, Dec 2026: it had grown to twenty).
            Section {
                Button("Search Here", systemImage: "magnifyingglass") { perform(.search) }
                if readAloudInMenu {
                    ReadAloudMenuButton(sessionId: details.sessionId) { perform(.toggleReadAloud) }
                }
                ThinkingPicker().pickerStyle(.menu)
                if !details.pins.isEmpty {
                    Menu("Pinned Messages", systemImage: "pin") {
                        ForEach(details.pins, id: \.itemId) { pin in
                            Button(pin.title) { perform(.jump(pin.itemId)) }
                        }
                    }
                }
                if details.hasBackground {
                    Button("Subagents & Tasks", systemImage: "square.stack.3d.down.right") { perform(.background) }
                }
                if let open = details.sessionTasks {
                    // The session's own tasks (no Tasks panel here); only when it has linked tasks.
                    Button(open == 0 ? "Session Tasks" : "Session Tasks · \(open) open", systemImage: "checklist") {
                        perform(.sessionTasks)
                    }
                }
            }
            // The computer it runs on.
            Section {
                if details.hasTerminal {
                    Button("Terminal", systemImage: "terminal") { perform(.terminal) }
                }
                if details.screenMachineId != nil {
                    Button("View Mac's Screen", systemImage: "display") { perform(.viewScreen) }
                }
                // This session's tab in the integrated browser, where its agent browses.
                Button("Browser", systemImage: "safari") { perform(.browser) }
            }
            Section {
                if usageInMenu { Button("Usage…", systemImage: "chart.pie") { perform(.usage) } }
                if details.loaded { Button("Session Info…", systemImage: "info.circle") { perform(.info) } }
                Menu("More", systemImage: "ellipsis.circle") {
                    if supportsMultipleWindows && !inSessionWindow {
                        Button("Open in New Window", systemImage: "macwindow.badge.plus") { perform(.openInWindow) }
                    }
                    Section {
                        // The session's bell, with its state: on by default; off, it never notifies you. It
                        // still reports to its parent session, which notifies as usual.
                        Button(details.notificationsMuted ? "Turn On Notifications" : "Mute Notifications",
                               systemImage: details.notificationsMuted ? "bell.slash" : "bell") {
                            perform(.toggleNotifications)
                        }
                        // What's said holding the watch's button comes here, whichever device chose it.
                        WalkieMenuButton(on: details.receivesWalkie) { perform(.toggleWalkie) }
                        // What a device hears, sent here every minute and a half for feedback.
                        Button("Listen with Oído…", systemImage: "ear.badge.waveform") { perform(.listenWithOido) }
                    }
                    if details.loaded {
                        // The session itself: its name and the ids other tools know it by.
                        Section {
                            Button("Rename…", systemImage: "pencil") { perform(.rename) }
                            if let path = details.folderPath {
                                FolderColorMenu(path: path, current: details.folderColor) { perform(.folderColor($0)) }
                            }
                            if details.movable {
                                Button("Move to Another Machine…", systemImage: "laptopcomputer.and.arrow.down") { perform(.moveToMachine(nil)) }
                            }
                            if details.nested {
                                Button { perform(.moveToTopLevel) } label: {
                                    Label("Detach from Parent", image: "DetachFromParent")
                                }
                            }
                            SessionIDMenu(sessionId: details.sessionId, providerName: details.agentName,
                                          providerSessionId: details.vendorSessionId)
                        }
                    }
                }
            }
            if details.loaded {
                // Ending things, last.
                Section {
                    if details.active {
                        Button("Stop Agent", systemImage: "stop.circle") { perform(.stopAgent) }
                        RestartSessionButton(sessionId: details.sessionId)
                        Button("Stop Session", systemImage: "power", role: .destructive) { perform(.stopSession) }
                    } else {
                        ResumeSessionButton(sessionId: details.sessionId)
                    }
                    if details.archived {
                        Button("Unarchive", systemImage: "tray.and.arrow.up") { perform(.unarchive) }
                    } else {
                        Button("Archive", systemImage: "archivebox") { perform(.archive) }
                    }
                    if details.deletable {
                        Button("Delete…", systemImage: "trash", role: .destructive) { perform(.delete) }
                    }
                }
            }
        } label: {
            Label("Details", systemImage: "info.circle")
        }
    }
}

/// The conversation's scroll bookkeeping, read by its handlers rather than drawn.
@MainActor
final class ChatScrollState {
    var geometry: ChatScroll.Geometry?
    var visibleIds: [String] = []
    /// Each row's height as last drawn. Heights, not places on screen: those would be measured again on every
    /// frame of a scroll.
    var rowHeights: [String: CGFloat] = [:]
    var followScheduled = false
    /// A finger on it, or still gliding from one.
    var userScrolls = false

    struct SentenceRead: Equatable {
        let message: String?
        let number: Int
    }

    /// The last sentence read aloud here (`followReading`).
    var sentenceRead: SentenceRead?
    var followsReading = false
    /// The reading took the conversation away from its end.
    var returnsToEnd = false

    func letGoOfReading() {
        followsReading = false
        returnsToEnd = false
    }
}

/// One conversation of the account receives the walkie-talkie; choosing another moves it there.
struct WalkieMenuButton: View {
    static let symbol = "applewatch.radiowaves.left.and.right"
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(on ? "Stop Receiving Walkie-Talkie" : "Receive Walkie-Talkie", systemImage: Self.symbol, action: action)
    }
}

extension HappierStore {
    func toggleWalkie(_ sessionId: String) {
        let on = accountSettings?.walkieSessionId == sessionId
        Task { await setWalkieSession(on ? nil : sessionId) }
    }
}

/// "Read new messages aloud" in the ⓘ menu, with its state, when the bar has no room for it.
private struct ReadAloudMenuButton: View {
    let sessionId: String
    let action: () -> Void
    @State private var speaker = MessageSpeaker.shared

    var body: some View {
        let on = speaker.autoReadSessionId == sessionId
        Button(on ? "Stop Reading New Messages" : "Read New Messages Aloud",
               systemImage: on ? "speaker.wave.2.fill" : "speaker.wave.2", action: action)
    }
}

/// How the agents' thinking shows, for every conversation and device of the account: in Settings, and in the
/// conversation's menu for whoever wants it out of the way right there.
struct ThinkingPicker: View {
    @Environment(HappierStore.self) private var store

    var body: some View {
        if let settings = store.accountSettings {
            Picker("Thinking", systemImage: "brain", selection: Binding(get: { settings.thinkingDisplay }, set: { display in
                AppHaptics.selection()
                Task { await store.updateAccountSettings { $0.delta(thinkingDisplay: display) } }
            })) {
                Text("Open").tag(AccountSettings.ThinkingDisplay.open)
                Text("One Line").tag(AccountSettings.ThinkingDisplay.collapsed)
                Text("Hidden").tag(AccountSettings.ThinkingDisplay.hidden)
            }
        }
    }
}
