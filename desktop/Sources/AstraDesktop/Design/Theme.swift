import AppKit
import SwiftUI

/// Astra's look on the Mac: a dark glass heads-up display in cyan light.
enum HUD {
    static let cyan = Color(red: 0.35, green: 0.88, blue: 1.0)
    static let ice = Color(red: 0.86, green: 0.95, blue: 1.0)
    static let amber = Color(red: 1.0, green: 0.70, blue: 0.28)
    static let red = Color(red: 1.0, green: 0.35, blue: 0.40)
    static let green = Color(red: 0.40, green: 1.0, blue: 0.72)
    static let base = Color(red: 0.016, green: 0.027, blue: 0.047)
    static let panel = Color(red: 0.04, green: 0.07, blue: 0.11)
    static let text = Color.white.opacity(0.92)
    static let dim = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.28)

    /// Small capitals for labels: LIGHTS, TV, ONLINE.
    static func label(_ size: CGFloat = 10.5) -> Font { .system(size: size, weight: .semibold, design: .monospaced) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func color(for stage: AstraSession.Stage, online: Bool) -> Color {
        guard online else { return Color(white: 0.55) }
        switch stage {
        case .idle: return cyan
        case .listening: return cyan
        case .thinking: return amber
        case .speaking: return ice
        case .failed: return red
        }
    }

    static func stageName(_ stage: AstraSession.Stage, online: Bool) -> String {
        guard online else { return "OFFLINE" }
        switch stage {
        case .idle: return "STANDING BY"
        case .listening: return "LISTENING"
        case .thinking: return "PROCESSING"
        case .speaking: return "RESPONDING"
        case .failed: return "FAULT"
        }
    }
}

extension Text {
    /// A spaced-out caps label.
    func hudLabel(_ size: CGFloat = 10.5, color: Color = HUD.dim, tracking: CGFloat = 2.2) -> some View {
        self.font(HUD.label(size)).tracking(tracking).foregroundStyle(color)
    }
}

/// Targeting brackets on the four corners of a rectangle.
struct CornerBrackets: Shape {
    var length: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let l = min(length, rect.width / 3, rect.height / 3)
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l)); p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - l)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        p.move(to: CGPoint(x: rect.minX + l, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        return p
    }
}

/// A module of the Command Center: a titled glass card with corner brackets.
struct HUDCard<Content: View, Accessory: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(_ title: String, symbol: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUD.cyan)
                Text(title.uppercased()).hudLabel(10.5, color: HUD.cyan.opacity(0.9))
                Rectangle().fill(LinearGradient(colors: [HUD.cyan.opacity(0.35), .clear],
                                                startPoint: .leading, endPoint: .trailing))
                    .frame(height: 1)
                accessory
            }
            content
        }
        .padding(16)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(HUD.panel.opacity(0.72))
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [HUD.cyan.opacity(0.07), .clear], startPoint: .top, endPoint: .center))
                RoundedRectangle(cornerRadius: 14).strokeBorder(HUD.cyan.opacity(0.16), lineWidth: 1)
                CornerBrackets(length: 10).stroke(HUD.cyan.opacity(0.75), lineWidth: 1.5).padding(3)
            }
        }
    }
}

/// The deep-space backdrop: a soft glow in the middle, a faint grid, a slow scan line.
struct HUDBackground: View {
    var body: some View {
        ZStack {
            HUD.base
            RadialGradient(colors: [HUD.cyan.opacity(0.10), .clear], center: .center, startRadius: 10, endRadius: 620)
            Canvas { context, size in
                let step: CGFloat = 36
                var grid = Path()
                var x: CGFloat = 0
                while x < size.width { grid.move(to: .init(x: x, y: 0)); grid.addLine(to: .init(x: x, y: size.height)); x += step }
                var y: CGFloat = 0
                while y < size.height { grid.move(to: .init(x: 0, y: y)); grid.addLine(to: .init(x: size.width, y: y)); y += step }
                context.stroke(grid, with: .color(HUD.cyan.opacity(0.035)), lineWidth: 0.5)
            }
            TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                GeometryReader { geo in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let y = CGFloat((t / 9).truncatingRemainder(dividingBy: 1)) * geo.size.height
                    LinearGradient(colors: [.clear, HUD.cyan.opacity(0.05), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 140)
                        .offset(y: y - 70)
                }
            }
            RadialGradient(colors: [.clear, .black.opacity(0.55)], center: .center, startRadius: 380, endRadius: 1100)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// macOS glass behind SwiftUI content.
struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}

/// A thin glowing slider for brightness and the like.
struct HUDSlider: View {
    @Binding var value: Double
    var tint: Color = HUD.cyan
    var onCommit: (Double) -> Void = { _ in }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08)).frame(height: 4)
                Capsule().fill(LinearGradient(colors: [tint.opacity(0.4), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(4, w * value), height: 4)
                    .shadow(color: tint.opacity(0.8), radius: 6)
                Circle().fill(HUD.ice).frame(width: 12, height: 12)
                    .shadow(color: tint, radius: 6)
                    .offset(x: max(0, min(w - 12, w * value - 6)))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value = max(0.01, min(1, $0.location.x / w)) ; onCommit(value) })
        }
        .frame(height: 18)
    }
}

/// A small square glass button with a symbol.
struct HUDButton: View {
    let symbol: String
    var label: String?
    var tint: Color = HUD.cyan
    var active = false
    var size: CGFloat = 38
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: size * 0.36, weight: .medium))
                if let label { Text(label.uppercased()).font(HUD.label(7.5)).tracking(1) }
            }
            .foregroundStyle(active ? HUD.base : tint)
            .frame(minWidth: size, minHeight: size)
            .padding(.horizontal, label == nil ? 0 : 4)
            .background {
                RoundedRectangle(cornerRadius: 9)
                    .fill(active ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(hovering ? 0.16 : 0.07)))
            }
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(tint.opacity(hovering ? 0.6 : 0.25), lineWidth: 1) }
            .shadow(color: active ? tint.opacity(0.6) : .clear, radius: 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// A rounded chip (moods, modes).
struct HUDChip: View {
    let text: String
    var symbol: String?
    var tint: Color = HUD.cyan
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
                Text(text.uppercased()).font(HUD.label(9.5)).tracking(1.4)
            }
            .foregroundStyle(active ? HUD.base : tint)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(active ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(hovering ? 0.16 : 0.06))))
            .overlay(Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
