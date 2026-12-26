import MetalKit
import SwiftUI

enum BallMood: String { case idle, listening, thinking, speaking }

/// Astra herself: the pink ball. It breathes when idle, leans in and ripples to
/// your voice, gathers its droplets into a ring while thinking, and swells,
/// hops and throws off droplets with the real loudness of what it is saying.
struct BallView: UIViewRepresentable {
    var mood: BallMood
    var isNight = false
    /// Dim for the clock at night.
    var dim = false
    /// Count up to send a ring across the surface (a tap).
    var pokes = 0
    /// Smooth enough to watch, or a slower idle while it is only scenery.
    var lively = true
    var calm = false
    /// How loud it is right now, 0...1. Asked for on every frame.
    var loudness: @MainActor () -> Double

    func makeCoordinator() -> BallRenderer { BallRenderer() }

    func makeUIView(context: Context) -> UIView {
        let holder = UIView()
        holder.isUserInteractionEnabled = false
        holder.backgroundColor = .clear
        context.coordinator.attach(to: holder)
        return holder
    }

    func updateUIView(_ view: UIView, context: Context) {
        let ball = context.coordinator
        ball.mood = mood
        ball.isNight = isNight
        ball.dim = dim
        ball.calm = calm
        ball.loudness = loudness
        ball.lively = lively
        if ball.pokes != pokes { ball.pokes = pokes; ball.poke() }
    }
}

@MainActor
final class BallRenderer: NSObject, MTKViewDelegate {
    var mood = BallMood.idle
    var isNight = false
    var dim = false
    var calm = false
    var pokes = 0
    var loudness: @MainActor () -> Double = { 0 }
    var lively = true { didSet { metal?.preferredFramesPerSecond = lively ? 60 : 30 } }

    private struct Engine {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
    }
    /// Compiled once for the whole app (a fraction of a second, off the main thread).
    private static let engine = Task.detached(priority: .userInitiated) { () -> Engine? in
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? await device.makeLibrary(source: BallShader.source, options: nil) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "ballVertex")
        d.fragmentFunction = library.makeFunction(name: "ballFragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? await device.makeRenderPipelineState(descriptor: d) else { return nil }
        return Engine(queue: queue, pipeline: pipeline)
    }

    private var ready: Engine?
    private var metal: MTKView?
    private var uniforms = BallShader.Uniforms()
    private var last = CACurrentMediaTime()
    private var time: Float = 0
    private var orbit: Float = 0
    private var previousLoudness: Float = 0
    private var sincePoke: Float = 0
    // Springs, so it moves like something with weight.
    private var hop = Spring(), squash = Spring(), lean = Spring()

    private struct Spring {
        var value: Float = 0, speed: Float = 0
        mutating func step(to target: Float, stiffness: Float, damping: Float, _ dt: Float) {
            speed += ((target - value) * stiffness - speed * damping) * dt
            value += speed * dt
        }
    }

    func attach(to holder: UIView) {
        Task {
            guard let engine = await Self.engine.value else {
                // No graphics chip to draw with: a still ball is better than none.
                let still = UIHostingController(rootView: StillBall().scaleEffect(1 / CGFloat(BallShader.reach))).view!
                still.backgroundColor = .clear
                still.frame = holder.bounds
                still.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                holder.addSubview(still)
                return
            }
            let view = MTKView(frame: holder.bounds, device: engine.queue.device)
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.isOpaque = false
            view.backgroundColor = .clear
            view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            view.colorPixelFormat = .bgra8Unorm
            view.contentScaleFactor = 2            // sharp enough for something this soft
            view.preferredFramesPerSecond = lively ? 60 : 30
            view.delegate = self
            holder.addSubview(view)
            ready = engine
            metal = view
        }
    }

    func poke() {
        uniforms.poke = 0
        sincePoke = 0
        squash.speed -= 2.6
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let ready, view.drawableSize.width > 0, let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { return }
        move(view)
        uniforms.size = SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height))
        guard let buffer = ready.queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(ready.pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<BallShader.Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private func move(_ view: UIView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(now - last, 1.0 / 20))
        last = now
        time += dt

        let loud = Float(min(max(loudness(), 0), 1))
        func ease(_ value: inout Float, to target: Float, _ rate: Float) { value += (target - value) * (1 - exp(-rate * dt)) }

        ease(&uniforms.level, to: loud, loud > uniforms.level ? 22 : 7)      // jumps up, sinks back
        let (swell, burst, speed): (Float, Float, Float) = switch mood {
        case .idle: (0.40, 0, 0.55)
        case .listening: (0.75, 0, 1.1)
        case .thinking: (0.55, 1, 1.5)
        case .speaking: (1.05 + 0.35 * loud, 0.72 + 0.28 * loud, 1.5 + 2.2 * loud)
        }
        let quiet: Float = calm ? 0.45 : 1
        ease(&uniforms.swell, to: swell * quiet, 4)
        ease(&uniforms.burst, to: calm && mood == .speaking ? 0.5 : burst, mood == .idle ? 2.2 : 3.6)
        ease(&uniforms.think, to: mood == .thinking ? 1 : 0, 3)
        ease(&uniforms.listen, to: mood == .listening ? 1 : 0, 5)
        ease(&uniforms.night, to: isNight ? 1 : 0, 2)
        ease(&uniforms.dim, to: dim ? 1 : 0, 2)
        uniforms.flow += dt * speed * quiet
        uniforms.breathe = time * 1.5
        orbit += dt * (mood == .thinking ? 2.4 : 0.9 + 1.6 * uniforms.level) * quiet

        // Each new syllable kicks it: a hop, a squash and sometimes a ring.
        sincePoke += dt
        let jump = loud - previousLoudness
        previousLoudness += (loud - previousLoudness) * (1 - exp(-12 * dt))
        if mood == .speaking, jump > 0.16, !calm {
            hop.speed += jump * 1.1
            squash.speed += jump * 2.0
            lean.speed += jump * (sin(time * 2.3) > 0 ? 1.5 : -1.5)
            if jump > 0.35, sincePoke > 0.9 { uniforms.poke = 0; sincePoke = 0 }
        }
        if uniforms.poke < 1 { uniforms.poke = min(1, uniforms.poke + dt * 1.25) }
        hop.step(to: 0, stiffness: 120, damping: 9, dt)
        squash.step(to: 0, stiffness: 190, damping: 9, dt)
        lean.step(to: 0, stiffness: 60, damping: 6, dt)
        uniforms.place(orbit: orbit)

        // It wanders in a slow loop, wider while it talks.
        let size = Float(view.bounds.width)
        let roam: Float = calm ? 0 : mood == .speaking ? 0.034 : mood == .thinking ? 0.020 : 0.012
        let rate: Float = mood == .speaking ? 1.7 : 0.8
        wander += dt * rate
        ease(&range, to: roam, 2)
        let x = sin(wander) * range * size
        let y = (sin(wander * 1.63 + 1) * range - max(hop.value, -0.05)) * size
        let s = max(-0.2, min(0.25, squash.value))
        view.transform = CGAffineTransform(translationX: CGFloat(x), y: CGFloat(y))
            .rotated(by: CGFloat(max(-0.3, min(0.3, lean.value))))
            .scaledBy(x: CGFloat(1 - s * 0.55), y: CGFloat(1 + s))
        // Turn the whole pattern over long runs so numbers never grow too big to be smooth.
        if uniforms.flow > 5000 { uniforms.flow -= 5000 }
    }
    private var wander: Float = 0
    private var range: Float = 0.012
}
