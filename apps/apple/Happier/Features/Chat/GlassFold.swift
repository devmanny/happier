import SwiftUI

/// A line of the conversation that opens: a small glass capsule that grows into a card with what it holds. One
/// shape all along, so what's below moves down with its edge instead of showing through.
struct GlassFold<Header: View, Content: View>: View {
    @Binding var expanded: Bool
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                AppHaptics.light()
                withAnimation(.smooth(duration: 0.25)) { expanded.toggle() }
            } label: {
                header
                    .frame(minHeight: 18)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            if expanded {
                content
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: expanded ? .infinity : nil, alignment: .leading)
        .clipShape(shape)
        // Not `.interactive()`: interactive glass keeps the tap from reaching the buttons.
        .glassEffect(.regular, in: shape)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 6)
        .padding(.trailing, 40)
        .padding(.vertical, 2)
    }
}
