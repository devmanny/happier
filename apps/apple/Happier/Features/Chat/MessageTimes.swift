import SwiftUI
#if os(iOS)
import UIKit
#endif

/// When each message came: out of sight, and pulling the conversation to the left brings it in from the
/// right, as in Messages. Only the rows' own modifier reads `pull`, so the finger doesn't redraw the rest.
@MainActor
@Observable
final class MessageTimes {
    static let width: CGFloat = 54

    private(set) var pull: CGFloat = 0

    func follow(_ translation: CGFloat) {
        let asked = max(-translation, 0)
        // Past the times it follows the finger less and less.
        pull = asked <= Self.width ? asked : Self.width + (asked - Self.width) * 0.12
    }

    func letGo() { withAnimation(.smooth(duration: 0.28)) { pull = 0 } }
}

extension EnvironmentValues {
    @Entry var messageTimes: MessageTimes? = nil
}

extension View {
    /// `mine`: your bubbles reach the edge, so they move all the way; the agent's already leave most of the room.
    func messageTime(_ date: Date, mine: Bool) -> some View { modifier(MessageTimeModifier(date: date, mine: mine)) }
}

private struct MessageTimeModifier: ViewModifier {
    let date: Date
    let mine: Bool
    @Environment(\.messageTimes) private var times

    private var label: String { date.formatted(date: .omitted, time: .shortened) }

    func body(content: Content) -> some View {
        let pull = times?.pull ?? 0
        content
            .offset(x: mine ? -pull : -pull * 0.25)
            .overlay(alignment: .trailing) {
                if pull > 0 {
                    Text(label)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: 8 + MessageTimes.width - min(pull, MessageTimes.width))
                        .opacity(min(pull / MessageTimes.width, 1))
                        .accessibilityHidden(true)
                }
            }
            #if os(macOS)
            .help(Text(date.formatted(date: .abbreviated, time: .shortened)))
            #endif
            .accessibilityCustomContent(Text("Time"), Text(label))
    }
}

#if os(iOS)
/// Dragging to the left. It only claims a drag that starts out horizontal and leftward: what's under it still
/// scrolls vertically, a rightward drag stays the conversation's (on iPhone it opens the sessions,
/// `OpenSwipe`), and a table that can still scroll that way scrolls first.
struct LeftwardSwipe: UIGestureRecognizerRepresentable {
    var onChange: (CGFloat) -> Void
    var onEnd: (CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // In window coordinates: what's dragged moves with the finger, so its own space would not.
        let translation = min(recognizer.translation(in: recognizer.view?.window).x, 0)
        switch recognizer.state {
        case .began, .changed: onChange(translation)
        case .ended: onEnd(translation)
        case .cancelled, .failed: onEnd(0)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
            let velocity = pan.velocity(in: view)
            guard velocity.x < 0, abs(velocity.x) > abs(velocity.y) * 1.2 else { return false }
            var candidate = view.hitTest(pan.location(in: view), with: nil)
            while let current = candidate, current !== view {
                if let scroll = current as? UIScrollView,
                   scroll.contentOffset.x < scroll.contentSize.width + scroll.adjustedContentInset.right - scroll.bounds.width - 1 {
                    return false
                }
                candidate = current.superview
            }
            return true
        }
    }
}
#endif
