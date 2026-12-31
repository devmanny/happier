import HappierKit
import SwiftUI

extension Color {
    /// The app's blue: the main key and your voice. The rest of the keyboard is neutral.
    static let keyboardAccent = Color(red: 0, green: 122 / 255, blue: 1)
}

/// What a key is made of.
enum KeyMaterial {
    case plain, accent, contrast
}

/// A key as a piece of glass: an even body, an edge that takes the light on two corners, the glass's
/// thickness just inside it, and a neutral shadow. Drawn here rather than with the system's glass,
/// which takes its light from what's behind it: behind a keyboard there's an even gray.
private struct GlassKey<S: InsettableShape>: ViewModifier {
    let shape: S
    let material: KeyMaterial
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let look = Self.look(material, dark: dark)
        content
            .background { shape.fill(look.body) }
            .overlay {
                shape.strokeBorder(Self.light(look.thickness, least: 0.12), lineWidth: 4)
                    .blur(radius: 2.5)
                    .clipShape(shape)
                    .allowsHitTesting(false)
            }
            .overlay { shape.strokeBorder(Self.light(look.edge, least: 0.10), lineWidth: 0.85).allowsHitTesting(false) }
            .overlay {
                if !dark, material == .plain { shape.strokeBorder(.black.opacity(0.07), lineWidth: 0.5).allowsHitTesting(false) }
            }
            .compositingGroup()
            .shadow(color: .black.opacity(look.shadow * 0.8), radius: 0.7, y: 0.8)
            .shadow(color: .black.opacity(look.shadow * 0.55), radius: 4, y: 2.5)
            .contentShape(shape)
    }

    private static func look(_ material: KeyMaterial, dark: Bool) -> (body: Color, edge: Double, thickness: Double, shadow: Double) {
        switch material {
        case .plain: dark ? (Color(white: 0.235), 0.62, 0.15, 0.6) : (Color(white: 0.985), 1, 0.9, 0.17)
        case .accent: (.keyboardAccent, 0.85, 0.30, dark ? 0.6 : 0.26)
        case .contrast: dark ? (Color(white: 0.95), 1, 0.9, 0.6) : (Color(white: 0.12), 0.55, 0.16, 0.3)
        }
    }

    /// The light around the edge, strongest at the top left and answered at the bottom right.
    private static func light(_ strength: Double, least: Double) -> AngularGradient {
        let stops: [(Double, Double)] = [
            (0, 0.22), (0.10, 0.62), (0.17, 0.5), (0.30, least), (0.44, least), (0.55, 0.45),
            (0.63, 1), (0.74, 0.85), (0.86, 0.32), (0.94, least), (1, 0.22),
        ]
        return AngularGradient(stops: stops.map { .init(color: .white.opacity(strength * $0.1), location: $0.0) }, center: .center)
    }
}

extension View {
    func glassKey(_ shape: some InsettableShape = Capsule(), _ material: KeyMaterial = .plain) -> some View {
        modifier(GlassKey(shape: shape, material: material))
    }
}

/// The little screen sunk into the keyboard: what's being heard, and the dots that show it.
struct SunkenScreen<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        content
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                shape.fill((dark ? Color(white: 0.035) : Color(white: 0.80))
                    .shadow(.inner(color: .black.opacity(dark ? 0.95 : 0.26), radius: 4, y: 2.5))
                    .shadow(.inner(color: .black.opacity(dark ? 0.6 : 0.12), radius: 1, y: 1)))
                // The room's light on its glass.
                shape.fill(RadialGradient(colors: [.white.opacity(dark ? 0.085 : 0.35), .white.opacity(0)],
                                          center: .init(x: 0.12, y: -0.25), startRadius: 0, endRadius: 210))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.black.opacity(dark ? 0.7 : 0.16), .white.opacity(dark ? 0.05 : 0.3), .white.opacity(dark ? 0.30 : 0.95)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

/// Happier's dots, drawn large: a voice moving through them, newest on the right, or a light passing
/// while a Mac writes.
struct VoiceDots: View {
    enum Mode: Equatable {
        case still
        /// How loud the voice has been (0…1), newest last.
        case voice([Float])
        case writing
    }

    let mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let pitch: CGFloat = 7

    var body: some View {
        if mode == .writing, !reduceMotion {
            TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                dots(time: timeline.date.timeIntervalSinceReferenceDate)
            }
        } else {
            dots(time: 0)
        }
    }

    private func dots(time: TimeInterval) -> some View {
        Canvas { context, size in
            let pitch = Self.pitch
            let columns = max(Int(size.width / pitch), 1)
            let fit = Int((size.height - 5) / pitch) + 1
            let rows = max(fit.isMultiple(of: 2) ? fit - 1 : fit, 1)
            let left = (size.width - CGFloat(columns - 1) * pitch) / 2
            let top = (size.height - CGFloat(rows - 1) * pitch) / 2
            let middle = Double(rows / 2)
            for column in 0..<columns {
                let age = Double(columns - 1 - column) / Double(max(columns - 1, 1))
                for row in 0..<rows {
                    let distance = abs(Double(row) - middle)
                    let lit: Double
                    switch mode {
                    case .still:
                        lit = 0
                    case .voice(let levels):
                        let index = levels.count - (columns - column)
                        let level = index >= 0 ? Double(levels[index]) : 0
                        lit = max(0, min(1, level * (middle + 0.9) - distance + 0.35)) * (1 - pow(age, 3) * 0.65)
                    case .writing:
                        let head = reduceMotion ? 0.5 : (time * 0.85).truncatingRemainder(dividingBy: 1.35) - 0.17
                        lit = pow(max(0, 1 - abs(1 - age + (Double(row) - middle) * 0.02 - head) / 0.17), 1.6)
                    }
                    let radius = 0.95 + lit * 1.85
                    let dot = CGRect(x: left + CGFloat(column) * pitch - radius, y: top + CGFloat(row) * pitch - radius, width: radius * 2, height: radius * 2)
                    let color: Color = lit < 0.02 ? .primary.opacity(0.17) : (mode == .writing ? Color.primary : .keyboardAccent).opacity(0.22 + 0.78 * lit)
                    context.fill(Path(ellipseIn: dot), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The Happier mark, for the AI.
struct HappierMarkIcon: View {
    var side: CGFloat = 18

    var body: some View {
        Canvas { context, size in
            let cell = size.width / 3, radius = cell * 0.33
            for dot in HappierMark.dots {
                context.fill(Path(ellipseIn: CGRect(x: (CGFloat(dot.col) + 0.5) * cell - radius, y: (CGFloat(dot.row) + 0.5) * cell - radius,
                                                    width: radius * 2, height: radius * 2)), with: .foreground)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// A key answers the finger as it lands.
struct KeyPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? 0.07 : 0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
            .animation(configuration.isPressed ? nil : .snappy(duration: 0.22), value: configuration.isPressed)
    }
}
