import simd

/// Astra's ball, drawn on the graphics chip: a liquid glass sphere marched ray
/// by ray, so it has real depth, reflections and droplets that break away and
/// flow back. Compiled when the app starts (building it into the app would need
/// Apple's separate Metal toolchain).
///
/// The picture is `BallShader.reach` ball-radiuses from middle to edge, which
/// leaves room for the droplets.
enum BallShader {
    static let reach: Float = 2.1

    /// Must match `Uniforms` in the shader.
    struct Uniforms {
        var size = SIMD2<Float>(1, 1)
        var flow: Float = 0, dim: Float = 0
        var level: Float = 0, swell: Float = 0.4, burst: Float = 0, think: Float = 0
        var listen: Float = 0, night: Float = 0, poke: Float = 1, breathe: Float = 0
        var turn = matrix_identity_float3x3
        var drops: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) =
            (.zero, .zero, .zero, .zero, .zero, .zero)

        /// Works out what every pixel shares: the rotation and the droplets.
        mutating func place(orbit: Float) {
            func turnY(_ p: SIMD3<Float>, _ a: Float) -> SIMD3<Float> { [cos(a) * p.x + sin(a) * p.z, p.y, cos(a) * p.z - sin(a) * p.x] }
            func turnX(_ p: SIMD3<Float>, _ a: Float) -> SIMD3<Float> { [p.x, cos(a) * p.y - sin(a) * p.z, sin(a) * p.y + cos(a) * p.z] }
            func spin(_ p: SIMD3<Float>) -> SIMD3<Float> { turnX(turnY(p, flow * 0.35), 0.3 * sin(flow * 0.22)) }
            turn = simd_float3x3(columns: (spin([1, 0, 0]), spin([0, 1, 0]), spin([0, 0, 1])))
            func drop(_ i: Int) -> SIMD4<Float> {
                let f = Float(i)
                let angle = orbit * (1 + 0.17 * f * (1 - think)) + f * (2.399 * (1 - think) + 1.0472 * think)
                let out = 1.38 + 0.14 * sin(flow * 1.3 + f * 1.9) * (1 - think) + 0.22 * level * sin(f * 2.7 + flow * 3)
                let r = 0.55 + (out - 0.55) * burst
                var p = SIMD3<Float>(cos(angle) * r, 0, sin(angle) * r)
                // Each on its own path; while thinking they line up into one tilted ring.
                p = turnY(turnX(p, 0.42 + f * 1.05 * (1 - think)), f * 0.8 * (1 - think))
                return SIMD4(p, (0.15 + 0.055 * sin(f * 4.1 + 1)) * (0.6 + 0.4 * burst) + 0.05 * level)
            }
            drops = (drop(0), drop(1), drop(2), drop(3), drop(4), drop(5))
        }
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 size;
        float flow;      // how far the liquid has moved
        float dim;       // 0...1, darker for the night clock
        float level;     // how loud it is right now, 0...1
        float swell;     // how strongly the surface moves
        float burst;     // how far the droplets are out, 0...1
        float think;     // 0...1
        float listen;    // 0...1
        float night;     // 0...1
        float poke;      // a ring running over the ball after a tap, 0...1 (1 = over)
        float breathe;
        float3x3 turn;      // the liquid's own slow rotation
        float4 drops[6];    // droplets: where, and how big
    };
    struct Vertex { float4 position [[position]]; float2 uv; };

    vertex Vertex ballVertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        Vertex v; v.position = float4(p*2. - 1., 0, 1); v.uv = p*2. - 1.; return v;
    }

    static float smin(float a, float b, float k) {
        float h = max(k - abs(a - b), 0.)/k;
        return min(a, b) - h*h*h*k*(1./6.);
    }
    static float map(float3 p, constant Uniforms &u) {
        float3 q = u.turn*p;
        float t = u.flow;
        // Big slow folds, then the finer ripple the voice drives through them.
        float w = sin(q.x*2.1 + t*1.1 + 1.6*sin(q.y*1.7 - t*.7))*.5
                + sin(q.y*2.7 - t*1.3 + 1.4*sin(q.z*2.0 + t*.9))*.35
                + sin(q.z*3.3 + t*1.7 + 1.2*sin(q.x*2.4 + t*.5))*.25;
        float fine = u.level < .01 ? 0. : sin(q.x*5.2 + t*3.1 + 1.4*sin(q.z*2.6 - t*1.2))*sin(q.y*4.9 - t*2.7)*sin(q.z*4.6 + t*2.2);
        float r = 1. + .02*sin(u.breathe) + u.level*.10;
        float d = length(p) - r - w*u.swell*.13 - fine*u.level*.13;
        if (u.poke < 1.) {
            float along = acos(clamp(p.z/max(length(p), .001), -1., 1.));
            d += .09*(1. - u.poke)*sin((along - u.poke*4.)*9.)*exp(-pow((along - u.poke*3.6)*2.2, 2.));
        }
        if (u.burst > .01) {
            for (int i = 0; i < 6; i++) {
                d = smin(d, length(p - u.drops[i].xyz) - u.drops[i].w, .42);
            }
        }
        return d;
    }

    static float3 normalAt(float3 p, constant Uniforms &u) {
        float2 e = float2(.004, -.004);
        return normalize(e.xyy*map(p + e.xyy, u) + e.yyx*map(p + e.yyx, u) + e.yxy*map(p + e.yxy, u) + e.xxx*map(p + e.xxx, u));
    }

    // The desert around the ball, as it shows up in the glass.
    static float3 world(float3 d, float night, float lights) {
        float y = d.y;
        float3 sky = mix(float3(1., .87, .87), float3(.83, .48, .60), smoothstep(0., .9, y));
        float3 sand = mix(float3(.93, .60, .62), float3(.62, .20, .33), smoothstep(0., -.9, y));
        float3 c = mix(sand, sky, smoothstep(-.22, .24, y));
        float ridge = .10 + .07*sin(d.x*5. + 1.) + .05*sin(d.x*13.);
        c = mix(c, float3(.55, .24, .28), smoothstep(.10, -.04, y - ridge)*smoothstep(-.14, .08, y)*.38);
        c = mix(c, c*float3(.42, .26, .42), night*.75);
        // Two soft studio lights and a thin strip.
        c += lights*2.2*smoothstep(.80, .95, dot(d, normalize(float3(-.55, .72, .45))));
        c += lights*.9*smoothstep(.90, .98, dot(d, normalize(float3(.80, .30, .50))));
        c += lights*.6*smoothstep(.07, .0, abs(d.x - .62 - .15*d.y))*smoothstep(-.2, .5, y)*smoothstep(0., .3, d.z);
        return c;
    }

    fragment float4 ballFragment(Vertex in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        const float reach = 2.1;
        float2 uv = in.uv*reach;
        float pixel = 2.*reach/u.size.y;
        float radius2 = dot(uv, uv);
        float3 rose = mix(float3(1., .56, .62), float3(.95, .36, .50), u.night);

        // Light spilling out around it: louder, wider.
        float away = max(sqrt(radius2) - 1., 0.);
        float halo = (.20 + .38*u.level + .10*u.think)*exp(-away*(3.4 - 1.2*u.level));
        halo *= smoothstep(reach, reach*.72, sqrt(radius2));
        float4 result = float4(rose*halo, halo*mix(.8, .55, u.night));
        if (radius2 > 1.95*1.95) return result;

        // Start where anything could first be met.
        float bound = 1.12 + u.swell*.15 + u.level*.24 + (u.poke < 1. ? .1 : 0.);
        for (int i = 0; i < 6 && u.burst > .01; i++) {
            if (length(uv - u.drops[i].xy) < u.drops[i].w + .3) bound = 1.9;
        }
        if (radius2 > bound*bound) return result;
        float3 p = float3(uv, sqrt(bound*bound - radius2)), hit = p;
        float nearest = 1e3; bool inside = false;
        for (int i = 0; i < 48; i++) {
            float d = map(p, u);
            if (d < nearest) { nearest = d; hit = p; }
            if (d < .0015) { inside = true; hit = p; break; }
            p.z -= d*.78;
            if (p.z < (bound > 1.8 ? -1.5 : -.5)) break;
        }
        float cover = inside ? 1. : smoothstep(pixel*1.4, 0., nearest);
        if (cover <= 0.) return result;

        float3 n = normalAt(hit, u), view = float3(0, 0, 1);
        float facing = clamp(dot(n, view), 0., 1.);
        float fresnel = .045 + .955*pow(1. - facing, 4.2);

        // Glass: what is behind bends through it, tinted by how thick it is there.
        float3 through = world(refract(-view, n, 1./1.33)*float3(-1, -1, 1), u.night, .12);
        float depth = facing*facing;
        float3 body = mix(float3(1., .71, .74), float3(.97, .40, .50), smoothstep(-.9, .95, -hit.y*.75 + hit.x*.35 + .2));
        body = mix(body, float3(.80, .22, .40), .35*smoothstep(.2, 1., -hit.y));
        body = mix(body, body*float3(.80, .46, .62), u.night*.45);
        float3 c = mix(through*body*1.25, body*1.04, .50 + .22*depth);

        // The glow inside it beats with the voice.
        float core = exp(-dot(hit.xy, hit.xy)*(2.6 - 1.3*u.level));
        c += float3(1., .62, .56)*core*(.06 + .34*u.level + .16*u.listen + .10*u.think*(1. + sin(u.flow*3.)));

        // A soap-film shimmer where the surface turns away.
        float3 film = .5 + .5*cos(6.2832*(float3(.0, .33, .67) + 1.3*facing + .12*u.flow + .25*n.y));
        c = mix(c, c*(.70 + .75*film), .40*(1. - facing)*(1. - .4*u.night));

        c = mix(c, world(reflect(-view, n), u.night, 1.), clamp(fresnel*.92 + .15, 0., 1.));
        float shine = pow(max(dot(n, normalize(float3(-.42, .62, .80))), 0.), 90.);
        c += shine*.9 + .16*pow(max(dot(n, normalize(float3(-.42, .62, .80))), 0.), 9.);
        c += rose*pow(1. - facing, 3.)*(.18 + .3*u.level);

        // Bright parts roll off instead of burning out.
        float most = max(c.r, max(c.g, c.b));
        c *= (most < .82 ? most : .82 + .18*(1. - exp(-(most - .82)*2.6)))/max(most, .001);
        c *= 1. - .22*u.dim;
        return mix(result*(1. - .6*u.dim), float4(clamp(c, 0., 1.), 1.), cover);
    }
    """
}
