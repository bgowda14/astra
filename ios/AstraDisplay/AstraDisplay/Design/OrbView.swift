import SwiftUI

enum OrbState: String, CaseIterable {
    case idle, listening, thinking, speaking

    var caption: String {
        switch self {
        case .idle: "Say “Hey Astra”"
        case .listening: "Listening…"
        case .thinking: "Thinking…"
        case .speaking: "Speaking"
        }
    }

    var colors: [Color] {
        switch self {
        case .idle: [Theme.cyan, Theme.blue, Theme.violet]
        case .listening: [Theme.cyan, Theme.mint, Theme.blue]
        case .thinking: [Theme.violet, Theme.magenta, Theme.blue]
        case .speaking: [Theme.cyan, Theme.violet, Theme.magenta]
        }
    }

    /// How much the blob surfaces ripple.
    var energy: Double {
        switch self {
        case .idle: 0.35
        case .listening: 0.9
        case .thinking: 0.55
        case .speaking: 1.1
        }
    }

    var spin: Double {
        switch self {
        case .idle: 0.35
        case .listening: 0.8
        case .thinking: 2.2
        case .speaking: 1.0
        }
    }
}

/// Astra's living orb: layered liquid rings that breathe, ripple with the
/// mic level (M2), and change mood with state.
struct OrbView: View {
    var state: OrbState
    /// 0…1 microphone / speech level. Driven by audio in M2.
    var level: Double = 0

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                draw(in: &ctx, size: size, t: t)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: state)
    }

    private func draw(in ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let base = min(size.width, size.height) * 0.30
        let colors = state.colors
        let pulse = state == .speaking ? 0.5 + 0.5 * sin(t * 7) : 0
        let energy = state.energy + level * 0.8 + pulse * 0.4
        let breathe = 1 + 0.03 * sin(t * 1.4)

        // Outer halo
        ctx.drawLayer { halo in
            halo.addFilter(.blur(radius: base * 0.45))
            let r = base * 1.25 * breathe
            halo.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                      with: .radialGradient(
                        Gradient(colors: [colors[0].opacity(0.55), colors[2].opacity(0.25), .clear]),
                        center: center, startRadius: 0, endRadius: r))
        }

        ctx.blendMode = .plusLighter

        // Liquid rings
        for i in 0..<6 {
            let seed = Double(i)
            let color = colors[i % colors.count]
            let radius = base * breathe * (1 - seed * 0.035)
            let path = blob(center: center, radius: radius, t: t * state.spin, seed: seed, energy: energy)
            ctx.drawLayer { layer in
                layer.addFilter(.blur(radius: 10))
                layer.fill(path, with: .color(color.opacity(0.18)))
            }
            ctx.stroke(path, with: .color(color.opacity(0.75 - seed * 0.08)), lineWidth: 1.4)
        }

        // Glowing core
        ctx.drawLayer { core in
            core.addFilter(.blur(radius: base * 0.18))
            let r = base * (0.42 + 0.06 * energy * (0.5 + 0.5 * sin(t * 2.3)))
            core.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                      with: .radialGradient(
                        Gradient(colors: [.white.opacity(0.9), colors[0].opacity(0.6), .clear]),
                        center: center, startRadius: 0, endRadius: r))
        }
    }

    private func blob(center: CGPoint, radius: CGFloat, t: Double, seed: Double, energy: Double) -> Path {
        var path = Path()
        let steps = 160
        for s in 0...steps {
            let a = Double(s) / Double(steps) * 2 * .pi
            let wave =
                0.060 * sin(3 * a + t * 1.3 + seed * 2.1) +
                0.040 * sin(5 * a - t * 1.7 + seed * 1.3) +
                0.025 * sin(7 * a + t * 2.3 + seed * 3.7)
            let r = radius * (1 + energy * wave)
            let p = CGPoint(x: center.x + r * cos(a + seed * 0.4), y: center.y + r * sin(a + seed * 0.4))
            if s == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        return path
    }
}
