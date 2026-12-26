import SwiftUI

/// Rose desert, frosted glass, white and black cards, one pink ball.
/// Every colour has a day and a night version and follows the colour scheme,
/// so a black card can simply declare itself dark and its text turns light.
enum Theme {
    /// Text and symbols.
    static let ink = pair(day: 0x1E1A1C, night: 0xF7E6EA)
    /// Chosen things and main buttons, and what is written on them.
    static let solid = pair(day: 0x1E1E1E, night: 0xF3D3DA)
    static let onSolid = pair(day: 0xFFFFFF, night: 0x2A1620)
    /// The solid white card, and the grey panel set into it.
    static let paper = pair(day: 0xFFFFFF, night: 0x2C1B26)
    static let inset = pair(day: 0xF0F0F0, night: 0x3A2632)
    static let coal = Color(red: 0.118, green: 0.118, blue: 0.118)

    static let rose = pair(day: 0xDB4B69, night: 0xFF8CA2)
    static let coral = pair(day: 0xF0604F, night: 0xFF9482)
    static let plum = pair(day: 0x86405F, night: 0xD79AB8)
    static let sage = pair(day: 0x2E8465, night: 0x83DDB9)
    static let ember = pair(day: 0xA95A00, night: 0xFFBE62)
    static let alarm = pair(day: 0xC9252D, night: 0xFF6B66)
    /// The clock at night: dim and red, easy on sleeping eyes.
    static let nightRed = Color(red: 0.98, green: 0.36, blue: 0.40)

    /// Page content clears the Dynamic Island (leading) and page icons (trailing).
    static let pageLeading: CGFloat = 76
    static let pageTrailing: CGFloat = 126
    static let pageVertical: CGFloat = 20
    /// Space between cards.
    static let gap: CGFloat = 10

    static let blush = LinearGradient(
        colors: [Color(red: 1, green: 0.66, blue: 0.62), Color(red: 0.94, green: 0.32, blue: 0.42)],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    private static func pair(day: Int, night: Int) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? rgb(night) : rgb(day) })
    }
    private static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

extension Font {
    /// The app's typeface: Avenir, a light geometric face that comes with iOS.
    static func astra(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let name = switch weight {
        case .ultraLight, .thin, .light: "Avenir-Light"
        case .medium, .semibold: "AvenirNext-Medium"
        case .bold, .heavy, .black: "AvenirNext-DemiBold"
        default: "AvenirNext-Regular"
        }
        return .custom(name, fixedSize: size)
    }
}

// MARK: - Surfaces

enum PanelStyle { case frost, paper, coal }

extension View {
    /// Frosted blush glass with a thin light edge.
    func frosted(in shape: some InsettableShape, interactive: Bool = false) -> some View {
        modifier(Frosted(shape: shape, interactive: interactive))
    }

    /// One of the three card surfaces: frosted glass, white, or black.
    @ViewBuilder
    func panel(_ style: PanelStyle = .frost, radius: CGFloat = 28) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        switch style {
        case .frost: frosted(in: shape)
        case .paper: background(Theme.paper, in: shape)
        case .coal: background(Theme.coal, in: shape).environment(\.colorScheme, .dark)
        }
    }
}

private struct Frosted<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let shape: S
    let interactive: Bool

    func body(content: Content) -> some View {
        let day = scheme == .light
        let glass = Glass.regular.tint(day ? Color(red: 1, green: 0.90, blue: 0.91).opacity(0.22)
                                           : Color(red: 0.30, green: 0.14, blue: 0.22).opacity(0.45))
        content
            .glassEffect(interactive ? glass.interactive() : glass, in: shape)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(day ? 0.75 : 0.22), .white.opacity(day ? 0.15 : 0.04)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

/// A rounded card. Frosted unless told otherwise.
struct GlassCard<Content: View>: View {
    var style = PanelStyle.frost
    var cornerRadius: CGFloat = 28
    var padding: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        content
            .foregroundStyle(Theme.ink)
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel(style, radius: cornerRadius)
    }
}

// MARK: - Type

/// Small quiet label above a group.
struct SectionLabel: View {
    let text: String
    var symbol: String?
    var tint: Color = Theme.ink.opacity(0.7)

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .medium))
            }
            Text(text).font(.astra(size: 13, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(tint)
    }
}

/// Large light page title with a grey line under it.
struct PageHeader: View {
    let title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: -2) {
            Text(title)
                .font(.astra(size: 36))
                .tracking(-1.2)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let subtitle {
                Text(subtitle)
                    .font(.astra(size: 13))
                    .foregroundStyle(Theme.ink.opacity(0.7))
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
    }
}

/// A symbol in a small round badge.
struct Badge: View {
    let symbol: String
    var tint: Color = Theme.ink
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.43, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(Circle().fill(Theme.paper))
    }
}

// MARK: - Buttons

/// A pill and a circle joined by a short neck, like two drops touching.
struct DropletShape: Shape {
    var gap: CGFloat = 7

    func path(in r: CGRect) -> Path {
        let h = r.height, circle = r.maxX - h, end = circle - gap
        var p = Path(roundedRect: CGRect(x: r.minX, y: r.minY, width: end - r.minX, height: h), cornerRadius: h / 2)
        p.addEllipse(in: CGRect(x: circle, y: r.minY, width: h, height: h))
        // The neck: starts a little inside each side and pinches in the middle.
        let y = r.midY, wide = h * 0.30, thin = h * 0.13, reach = h * 0.12, mid = (end + circle) / 2
        var neck = Path()
        neck.move(to: CGPoint(x: end - reach, y: y - wide))
        neck.addQuadCurve(to: CGPoint(x: circle + reach, y: y - wide), control: CGPoint(x: mid, y: y - thin + (wide - thin) * 0.4))
        neck.addLine(to: CGPoint(x: circle + reach, y: y + wide))
        neck.addQuadCurve(to: CGPoint(x: end - reach, y: y + wide), control: CGPoint(x: mid, y: y + thin - (wide - thin) * 0.4))
        neck.closeSubpath()
        return p.union(neck)
    }
}

/// The app's main button.
struct DropletButton: View {
    let title: String
    let symbol: String
    var height: CGFloat = 42
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title)
                    .font(.astra(size: height * 0.36, weight: .medium))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .padding(.horizontal, height * 0.45)
                    .frame(minWidth: height * 2)
                Image(systemName: symbol)
                    .font(.system(size: height * 0.34, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: height, height: height)
            }
            .foregroundStyle(Theme.onSolid)
            .frame(height: height)
            .background(DropletShape().fill(Theme.solid))
            .contentShape(Rectangle())
        }
        .buttonStyle(Squish())
    }
}

/// Gives way under the finger and springs back.
struct Squish: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.5), value: configuration.isPressed)
    }
}

/// One choice in a row of choices; the chosen one is solid.
struct Choice: View {
    let title: String
    var symbol: String?
    let chosen: Bool
    var size: CGFloat = 13
    var height: CGFloat = 34
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: size * 0.92, weight: .medium)) }
                Text(title).font(.astra(size: size, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(chosen ? Theme.onSolid : Theme.ink.opacity(0.75))
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Capsule().fill(chosen ? Theme.solid : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(Squish())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A small still picture of the ball, for places that can't draw the real one.
struct StillBall: View {
    var body: some View {
        GeometryReader { geo in
            let d = min(geo.size.width, geo.size.height)
            Circle()
                .fill(RadialGradient(colors: [Color(red: 1, green: 0.86, blue: 0.87), Color(red: 0.96, green: 0.50, blue: 0.58),
                                              Color(red: 0.78, green: 0.22, blue: 0.38)],
                                     center: .init(x: 0.34, y: 0.28), startRadius: 0, endRadius: d * 0.82))
                .overlay(Ellipse().fill(.white.opacity(0.85)).blur(radius: d * 0.04)
                    .frame(width: d * 0.24, height: d * 0.15).offset(x: -d * 0.16, y: -d * 0.24))
                .frame(width: d, height: d)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }
}
