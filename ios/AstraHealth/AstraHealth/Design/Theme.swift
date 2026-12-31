import SwiftUI

/// Astra's look: rose desert, frosted glass, white cards, one pink ball.
/// Every colour has a day and a night version and follows the phone.
enum Theme {
    /// Text and symbols.
    static let ink = pair(day: 0x1E1A1C, night: 0xF7E6EA)
    /// Chosen things and main buttons, and what is written on them.
    static let solid = pair(day: 0x1E1E1E, night: 0xF3D3DA)
    static let onSolid = pair(day: 0xFFFFFF, night: 0x2A1620)
    /// The solid white card, and the grey panel set into it.
    static let paper = pair(day: 0xFFFFFF, night: 0x2C1B26)
    static let inset = pair(day: 0xF0F0F0, night: 0x3A2632)

    static let rose = pair(day: 0xDB4B69, night: 0xFF8CA2)
    static let coral = pair(day: 0xF0604F, night: 0xFF9482)
    static let plum = pair(day: 0x86405F, night: 0xD79AB8)
    static let sage = pair(day: 0x2E8465, night: 0x83DDB9)
    static let ember = pair(day: 0xA95A00, night: 0xFFBE62)
    static let alarm = pair(day: 0xC9252D, night: 0xFF6B66)

    /// Space between cards.
    static let gap: CGFloat = 10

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

enum PanelStyle { case frost, paper }

extension View {
    /// Frosted blush glass with a thin light edge.
    func frosted(in shape: some InsettableShape, interactive: Bool = false) -> some View {
        modifier(Frosted(shape: shape, interactive: interactive))
    }

    /// One of the two card surfaces: frosted glass or white.
    @ViewBuilder
    func panel(_ style: PanelStyle = .frost, radius: CGFloat = 28) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        switch style {
        case .frost: frosted(in: shape)
        case .paper: background(Theme.paper, in: shape)
        }
    }
}

private struct Frosted<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let shape: S
    let interactive: Bool

    func body(content: Content) -> some View {
        let day = scheme == .light
        let tint = day ? Color(red: 1, green: 0.90, blue: 0.91).opacity(0.22)
                       : Color(red: 0.30, green: 0.14, blue: 0.22).opacity(0.45)
        surface(content, tint: tint)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(day ? 0.75 : 0.22), .white.opacity(day ? 0.15 : 0.04)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    /// Real glass on iOS 26, the older frosted material before that.
    @ViewBuilder
    private func surface(_ content: Content, tint: Color) -> some View {
        if #available(iOS 26, *) {
            let glass = Glass.regular.tint(tint)
            content.glassEffect(interactive ? glass.interactive() : glass, in: shape)
        } else {
            content.background(tint, in: shape).background(.ultraThinMaterial, in: shape)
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
                    .frame(maxWidth: .infinity)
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

// MARK: - Backdrop

/// The rose desert behind everything.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            Image(scheme == .dark ? "BackdropNight" : "BackdropDay")
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}
