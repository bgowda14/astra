// Renders the app's desert backdrops (day and night) on this Mac's GPU.
//   swift Tools/render_backdrop.swift <output folder>
// The pictures ship in Assets.xcassets, so the phone never has to do this work.
import AppKit
import Metal

let source = """
#include <metal_stdlib>
using namespace metal;
struct U { float2 res; float night; float seed; int frame; int row0; };

float hash(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float noise(float2 p) {
    float2 i = floor(p), f = fract(p); f = f*f*f*(f*(f*6.-15.)+10.);
    return mix(mix(hash(i), hash(i+float2(1,0)), f.x), mix(hash(i+float2(0,1)), hash(i+float2(1,1)), f.x), f.y);
}
float fbm(float2 p, int n) { float a = .5, s = 0; for (int i = 0; i < n; i++) { s += a*noise(p); p = float2x2(1.6,1.2,-1.2,1.6)*p + 7.1; a *= .5; } return s; }
float ridged(float2 p, int n) { float a = .5, s = 0; for (int i = 0; i < n; i++) { s += a*(1.-abs(2.*noise(p)-1.)); p = float2x2(1.6,1.2,-1.2,1.6)*p + 3.7; a *= .5; } return s; }

float butte(float2 p, float2 c, float r, float h, float seed) {
    float2 q = p - c;
    float ang = atan2(q.y, q.x);
    float rr = r*(.72 + .5*noise(float2(ang*1.7+seed, seed)) + .22*noise(float2(ang*6.+seed, seed*2.)));
    float d = length(q)/rr;
    float body = smoothstep(1.0, .62, d);
    float talus = smoothstep(2.1, .7, d)*.26;
    float top = .7 + .5*noise(q*.35+seed) + .22*ridged(q*.9+seed, 3);
    return h*(max(body*top, talus) );
}
float pool(float2 p) {                                    // <0 inside the water
    float2 q = (p - float2(1.2, 9.5))/float2(9.5, 4.6);
    return length(q) - 1. + .30*(fbm(p*.33, 4)-.5) + .10*(fbm(p*1.3, 3)-.5);
}
float height(float2 p, int n) {
    float dunes = .55*fbm(p*float2(.10,.16), 3) + .16*fbm(p*.45, n) + .025*fbm(p*2.6, n);
    float shore = smoothstep(-.10, .42, pool(p));
    float h = mix(-.5, .12 + dunes, shore);
    h += .16*smoothstep(.02,.10,pool(p))*smoothstep(.45,.12,pool(p));
    if (p.y > 24.) {
        h += butte(p, float2(-31, 62), 9., 11.5, 1.3);
        h += butte(p, float2(-19, 70), 7., 15.5, 4.1);
        h += butte(p, float2(-46, 58), 10., 13., 7.7);
        h += butte(p, float2(-9, 84), 6., 8.5, 2.2);
        h += butte(p, float2(40, 74), 10., 9.5, 9.4);
        h += butte(p, float2(53, 64), 9., 14.5, 5.9);
        h += butte(p, float2(29, 96), 8., 9., 3.3);
        h += smoothstep(105., 150., p.y)*16.*ridged(p*.018 + 2., 4);
    }
    return h;
}
float march(float3 ro, float3 rd, float tmax) {
    float t = .05, last = 0;
    for (int i = 0; i < 1500 && t < tmax; i++) {
        float3 p = ro + rd*t; float h = p.y - height(p.xz, 5);
        if (h < .0008*t) { float a = last, b = t; for (int k=0;k<8;k++){ float m=.5*(a+b); float3 q=ro+rd*m; if(q.y<height(q.xz,5)) b=m; else a=m; } return b; }
        last = t; t += max(max(.012, .0012*t), h*(p.y > 1.6 ? .13 : .3));
    }
    return -1;
}
float3 normalAt(float2 p, float t) {
    float e = max(.004, .0012*t);
    return normalize(float3(height(p-float2(e,0),7)-height(p+float2(e,0),7), 2.*e, height(p-float2(0,e),7)-height(p+float2(0,e),7)));
}
float3 sky(float3 rd, constant U &u) {
    float y = clamp(rd.y, 0., 1.);
    float3 low = mix(float3(.99,.83,.83), float3(.40,.17,.28), u.night);
    float3 mid = mix(float3(.90,.60,.67), float3(.16,.065,.15), u.night);
    float3 top = mix(float3(.71,.38,.48), float3(.035,.016,.045), u.night);
    float3 c = mix(low, mid, smoothstep(0., .26, y)); c = mix(c, top, smoothstep(.2, .72, y));
    float3 sun = normalize(float3(.62,.20,.75));
    c += mix(float3(.16,.13,.10), float3(.16,.05,.08), u.night)*pow(max(dot(rd,sun),0.), 7.);
    float clouds = fbm(float2(rd.x/(y+.18)*1.1, 1.4/(y+.18)), 6);
    c = mix(c, c*1.07 + float3(.05,.025,.03)*(1.-u.night*.7), smoothstep(.48,.85,clouds)*.5);
    if (u.night > .5) { float2 g = rd.xy*240.; float2 id = floor(g); float s = hash(id); float d = length(fract(g)-.5);
        c += smoothstep(.16,.0,d)*step(.988,s)*smoothstep(.06,.3,y)*float3(1,.86,.9)*.7*hash(id+3.); }
    return c;
}
float3 shade(float3 ro, float3 rd, float t, constant U &u) {
    float3 p = ro + rd*t; float3 n = normalAt(p.xz, t);
    float3 sun = normalize(float3(.62,.27,.32));
    float rock = smoothstep(.86,.62,n.y)*smoothstep(1.2,2.6,p.y);
    float3 sand = mix(float3(.90,.56,.54), float3(.98,.70,.66), fbm(p.xz*.5,4));
    sand *= .93 + .14*fbm(p.xz*9.,3);
    float strata = .5+.5*sin(p.y*3.4 + 2.*fbm(p.xz*.4,3) + p.y*p.y*.12);
    float3 stone = mix(float3(.58,.28,.23), float3(.95,.55,.44), .35+.65*strata*noise(p.xy*.8+p.z));
    float3 alb = mix(sand, stone, rock);
    float wet = smoothstep(.16,.0,p.y); alb *= mix(1., .62, wet);
    float dif = max(dot(n,sun),0.);
    float sh = 1.; { float s = .15; for (int i=0;i<60;i++){ float3 q=p+n*.03+sun*s; float h=q.y-height(q.xz,4); sh=min(sh, 9.*h/s); s+=clamp(h,.06,1.6); if(sh<.0||s>40.)break; } sh=clamp(sh,0.,1.); }
    float amb = .5+.5*n.y;
    float3 c = alb*(dif*sh*float3(1.0,.82,.74)*1.05 + amb*float3(.62,.40,.50)*.80 + .10*float3(1,.5,.55)*max(0.,-n.x));
    c = mix(c, c*float3(.17,.10,.19)*1.25, u.night);
    float haze = 1.-exp(-pow(t*.0082, 1.5));
    return mix(c, sky(normalize(float3(rd.x,.03,rd.z)),u), clamp(haze,0.,.93));
}
float3 scene(float3 ro, float3 rd, constant U &u) {
    float t = march(ro, rd, 230.);
    float tw = rd.y < 0. ? -ro.y/rd.y : -1.;
    if (tw > 0. && tw < 34. && (t < 0. || tw < t)) {
        float3 p = ro + rd*tw;
        float2 e = float2(.02,0); float2 w = p.xz*float2(1.4,2.6);
        float3 n = normalize(float3(-(fbm(w+e.xy,3)-fbm(w-e.xy,3))*.10, 1., -(fbm(w+e.yx,3)-fbm(w-e.yx,3))*.10));
        float3 r = reflect(rd, n); r.y = abs(r.y);
        float tr = march(p+float3(0,.01,0), r, 230.);
        float3 c = tr > 0. ? shade(p, r, tr, u) : sky(r, u);
        float f = .35 + .65*pow(1.-max(dot(-rd,n),0.), 3.);
        float3 deep = mix(float3(.76,.33,.45), float3(.10,.03,.08), u.night);
        return mix(deep, c*float3(1.,.90,.94), f);
    }
    return t > 0. ? shade(ro, rd, t, u) : sky(rd, u);
}
kernel void render(texture2d<float, access::read_write> out [[texture(0)]], constant U &u [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    uint2 px = g + uint2(0, u.row0);
    if (px.x >= out.get_width() || px.y >= out.get_height()) return;
    float2 j = float2(hash(float2(u.frame, 1.3)), hash(float2(u.frame, 7.7)));
    float2 uv = (float2(px) + j - .5*u.res)/u.res.y; uv.y = -uv.y;
    float3 ro = float3(0, 2.7, -2.);
    float3 rd = normalize(float3(uv.x, uv.y + .055, 1.02));
    float3 c = scene(ro, rd, u);
    c = pow(clamp(c, 0., 1.), float3(.96));
    float4 old = out.read(px);
    out.write(old + float4(c, 1), px);
}
"""

let args = CommandLine.arguments
let folder = args.count > 1 ? args[1] : "."
let scale = args.count > 2 ? Double(args[2])! : 1
let W = Int(2868 * scale), H = Int(1320 * scale), samples = args.count > 3 ? Int(args[3])! : 9
let device = MTLCreateSystemDefaultDevice()!
let library = try! device.makeLibrary(source: source, options: nil)
let pipeline = try! device.makeComputePipelineState(function: library.makeFunction(name: "render")!)
let queue = device.makeCommandQueue()!
struct U { var res: SIMD2<Float>; var night: Float; var seed: Float; var frame: Int32; var row0: Int32 }

for (name, night) in [("BackdropDay", Float(0)), ("BackdropNight", 1)] {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: W, height: H, mipmapped: false)
    d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .shared
    let tex = device.makeTexture(descriptor: d)!
    for s in 0..<samples {
        for row in stride(from: 0, to: H, by: 32) {          // small bites, so the Mac stays responsive
            let b = queue.makeCommandBuffer()!, e = b.makeComputeCommandEncoder()!
            var u = U(res: [Float(W), Float(H)], night: night, seed: 0, frame: Int32(s), row0: Int32(row))
            e.setComputePipelineState(pipeline); e.setTexture(tex, index: 0); e.setBytes(&u, length: MemoryLayout<U>.stride, index: 0)
            e.dispatchThreads(MTLSize(width: W, height: 32, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            e.endEncoding(); b.commit(); b.waitUntilCompleted()
            if let error = b.error { print(error); exit(1) }
        }
    }
    var px = [Float](repeating: 0, count: W * H * 4)
    tex.getBytes(&px, bytesPerRow: W * 16, from: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 3,
                               hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: W * 3, bitsPerPixel: 24)!
    for i in 0..<(W * H) {
        for c in 0..<3 {   // a little grain hides banding in the sky
            let v = px[i * 4 + c] / Float(samples) * 255 + Float.random(in: -0.8...0.8)
            rep.bitmapData![i * 3 + c] = UInt8(max(0, min(255, v.rounded())))
        }
    }
    try! rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88])!.write(to: URL(fileURLWithPath: "\(folder)/\(name).jpg"))
    print(name, W, H)
}
