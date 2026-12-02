import SwiftUI

/// Astra's animated core: rings of light that turn slowly when idle, spin up while
/// thinking, and pulse with the voice (yours while listening, hers while speaking).
struct ReactorCore: View {
    var stage: AstraSession.Stage
    var level: Double
    var online: Bool
    /// Leaves out the finer detail at small sizes.
    var compact = false

    var body: some View {
        TimelineView(.animation(minimumInterval: compact ? 1 / 30 : 1 / 60)) { timeline in
            Canvas { context, size in
                draw(&context, size: size, t: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
        .drawingGroup()
        .accessibilityLabel("Astra \(HUD.stageName(stage, online: online).lowercased())")
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let color = HUD.color(for: stage, online: online)
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let r = min(size.width, size.height) / 2
        let active = online && stage != .idle
        let level = online ? min(1, max(0, level)) : 0
        let speed: Double = switch stage {
        case .thinking: 3.2
        case .listening, .speaking: 1.4
        default: 0.6
        }

        func circle(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
        }
        func arc(_ radius: CGFloat, from a: Double, to b: Double) -> Path {
            var p = Path()
            p.addArc(center: c, radius: radius, startAngle: .radians(a), endAngle: .radians(b), clockwise: false)
            return p
        }

        // Outer glow.
        let glow = r * (0.55 + 0.25 * level)
        ctx.fill(circle(r * 0.98), with: .radialGradient(
            Gradient(colors: [color.opacity(active ? 0.22 : 0.12), color.opacity(0.03), .clear]),
            center: c, startRadius: glow * 0.2, endRadius: r))

        // Faint outer ring.
        ctx.stroke(circle(r * 0.96), with: .color(color.opacity(0.14)), lineWidth: 1)

        // Ticks turning slowly.
        if !compact {
            var ticks = Path()
            let spin = t * 0.08 * speed
            for i in 0..<120 {
                let a = Double(i) / 120 * .pi * 2 + spin
                let long = i % 10 == 0
                let r1 = r * 0.90, r2 = r * (long ? 0.84 : 0.87)
                ticks.move(to: CGPoint(x: c.x + cos(a) * r1, y: c.y + sin(a) * r1))
                ticks.addLine(to: CGPoint(x: c.x + cos(a) * r2, y: c.y + sin(a) * r2))
            }
            ctx.stroke(ticks, with: .color(color.opacity(0.35)), lineWidth: 1)
        }

        // Segmented ring: six arcs, counter-rotating.
        let segSpin = -t * 0.35 * speed
        for i in 0..<6 {
            let a = Double(i) / 6 * .pi * 2 + segSpin
            ctx.stroke(arc(r * 0.78, from: a, to: a + 50 * .pi / 180),
                       with: .color(color.opacity(active ? 0.85 : 0.55)),
                       style: StrokeStyle(lineWidth: r * 0.035, lineCap: .butt))
        }

        // Dashed ring.
        ctx.stroke(circle(r * 0.70), with: .color(color.opacity(0.3)),
                   style: StrokeStyle(lineWidth: 1, dash: [2, 5], dashPhase: CGFloat(t * 8 * speed)))

        // Three arcs that chase each other.
        let trioSpin = t * 0.9 * speed
        for i in 0..<3 {
            let a = Double(i) / 3 * .pi * 2 + trioSpin
            ctx.stroke(arc(r * 0.63, from: a, to: a + 0.9),
                       with: .color((stage == .thinking ? HUD.amber : color).opacity(0.9)),
                       style: StrokeStyle(lineWidth: r * 0.018, lineCap: .round))
        }

        // Voice bars around the core.
        let bars = compact ? 48 : 90
        var wave = Path()
        for i in 0..<bars {
            let a = Double(i) / Double(bars) * .pi * 2 - .pi / 2
            let wobble = (sin(Double(i) * 0.9 + t * 7) + sin(Double(i) * 0.37 - t * 4.3)) * 0.5
            let idle = 0.03 + 0.02 * sin(t * 1.5 + Double(i))
            let len = r * (idle + level * (0.10 + 0.10 * wobble))
            let r1 = r * 0.47
            wave.move(to: CGPoint(x: c.x + cos(a) * r1, y: c.y + sin(a) * r1))
            wave.addLine(to: CGPoint(x: c.x + cos(a) * (r1 + max(1, len)), y: c.y + sin(a) * (r1 + max(1, len))))
        }
        ctx.stroke(wave, with: .color(color.opacity(0.75)), style: StrokeStyle(lineWidth: compact ? 1.2 : 1.6, lineCap: .round))

        // Inner disc, breathing.
        let breath = 0.5 + 0.5 * sin(t * (active ? 3 : 1.2))
        let inner = r * (0.40 + 0.03 * breath + 0.06 * level)
        ctx.fill(circle(inner), with: .radialGradient(
            Gradient(colors: [color.opacity(0.35), color.opacity(0.08), .clear]),
            center: c, startRadius: 0, endRadius: inner))
        ctx.stroke(circle(inner * 0.92), with: .color(color.opacity(0.5)), lineWidth: 1)

        // The core itself.
        var core = ctx
        core.addFilter(.blur(radius: r * 0.06))
        let coreR = r * (0.16 + 0.05 * breath + 0.12 * level)
        core.fill(circle(coreR), with: .radialGradient(
            Gradient(colors: [.white, color, color.opacity(0)]), center: c, startRadius: 0, endRadius: coreR))
        ctx.fill(circle(r * 0.07), with: .color(.white.opacity(online ? 0.95 : 0.5)))

        // Crosshairs.
        if !compact {
            var cross = Path()
            for a in stride(from: 0.0, to: .pi * 2, by: .pi / 2) {
                cross.move(to: CGPoint(x: c.x + cos(a) * r * 0.99, y: c.y + sin(a) * r * 0.99))
                cross.addLine(to: CGPoint(x: c.x + cos(a) * r * 0.93, y: c.y + sin(a) * r * 0.93))
            }
            ctx.stroke(cross, with: .color(color.opacity(0.6)), lineWidth: 1.5)
        }
    }
}
