import SwiftUI

/// Slow-moving aurora mesh over deep space with twinkling stars.
struct AuroraBackground: View {
    var isNight: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                Color.black
                MeshGradient(
                    width: 3, height: 3,
                    points: points(t),
                    colors: [
                        .black, Color(red: 0.05, green: 0.06, blue: 0.20), .black,
                        Color(red: 0.10, green: 0.05, blue: 0.30),
                        Color(red: 0.02, green: 0.22, blue: 0.34),
                        Color(red: 0.20, green: 0.04, blue: 0.28),
                        .black, Color(red: 0.03, green: 0.10, blue: 0.22), .black,
                    ])
                .opacity(isNight ? 0.12 : 0.9)
                Starfield(t: t).opacity(isNight ? 0.25 : 0.8)
                // Vignette keeps text crisp at the edges.
                RadialGradient(colors: [.clear, .black.opacity(0.65)],
                               center: .center, startRadius: 200, endRadius: 700)
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 1.5), value: isNight)
    }

    private func points(_ t: Double) -> [SIMD2<Float>] {
        func wobble(_ base: Float, _ speed: Double, _ phase: Double, _ amount: Float = 0.12) -> Float {
            base + Float(sin(t * speed + phase)) * amount
        }
        return [
            [0, 0], [wobble(0.5, 0.13, 0), 0], [1, 0],
            [0, wobble(0.5, 0.11, 1)],
            [wobble(0.5, 0.17, 2, 0.18), wobble(0.5, 0.15, 3, 0.18)],
            [1, wobble(0.5, 0.09, 4)],
            [0, 1], [wobble(0.5, 0.12, 5), 1], [1, 1],
        ]
    }
}

private struct Starfield: View {
    let t: Double

    var body: some View {
        Canvas { ctx, size in
            var rng = SeededRandom(seed: 42)
            for _ in 0..<140 {
                let x = rng.next() * size.width
                let y = rng.next() * size.height
                let r = 0.4 + rng.next() * 1.1
                let speed = 0.4 + rng.next() * 1.6
                let phase = rng.next() * 6.28
                let alpha = 0.25 + 0.55 * (0.5 + 0.5 * sin(t * speed + phase))
                ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                         with: .color(.white.opacity(alpha)))
            }
        }
    }
}

/// Deterministic generator so stars stay put between frames.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 33) / Double(1 << 31)
    }
}
