// Renders the app icon artwork on the GPU: relief terrain, one meandering
// river that widens as it runs down to the sea, and the tidal flats a falling
// sea uncovers. Our own artwork, drawn by this shader for this project; it
// uses only Apple frameworks (Metal, CoreGraphics, ImageIO).
//
//   swift scripts/icon/render.swift <out.png> [size]
//
// Run through scripts/icon/make-icon.sh, which renders at 2048 px and builds
// the icon from it.
import Foundation
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let shader = """
#include <metal_stdlib>
using namespace metal;

static float hsh(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
static float vn(float2 p) {
    float2 i = floor(p), f = fract(p); float2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hsh(i), hsh(i + float2(1, 0)), u.x), mix(hsh(i + float2(0, 1)), hsh(i + float2(1, 1)), u.x), u.y);
}
constant float2x2 ROT = float2x2(float2(1.6, -1.2), float2(1.2, 1.6));
static float fbm(float2 p) { float s = 0, a = 0.5; for (int i = 0; i < 6; i++) { s += a * vn(p); p = ROT * p; a *= 0.5; } return s; }
static float ridged(float2 p) {
    float s = 0, a = 0.5;
    for (int i = 0; i < 5; i++) { float n = 1.0 - abs(vn(p) * 2.0 - 1.0); s += a * n * n; p = ROT * p; a *= 0.5; }
    return s;
}
// River centreline: from the hills beyond the top-left edge down to its mouth
// on the coast at the bottom right. Meanders grow as the land flattens.
static float2 river(float t) {
    float2 a = float2(0.04, -0.06), b = float2(0.72, 0.76);
    float2 d = normalize(b - a), n = float2(-d.y, d.x);
    float m = sin(t * 13.0 + 0.4) * (0.020 + 0.085 * t) * (1.0 - smoothstep(0.86, 1.0, t))
            + sin(t * 29.0 + 1.3) * 0.006 * t;
    return mix(a, b, t) + n * m;
}
// x: distance to the river, y: how far along it the nearest point is.
static float2 riverDist(float2 p) {
    float best = 9, bt = 0; float2 prev = river(0);
    for (int i = 1; i <= 128; i++) {
        float t = float(i) / 128.0; float2 cur = river(t);
        float2 e = cur - prev, w = p - prev; float k = clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
        float d = length(w - e * k);
        if (d < best) { best = d; bt = (float(i) - 1.0 + k) / 128.0; }
        prev = cur;
    }
    return float2(best, bt);
}
// A thin stream in the hills, widening downstream, opening into an estuary.
static float halfWidth(float t) { return 0.004 + 0.030 * pow(t, 1.4); }
// Land rises from the coast at the bottom right to mountains at the top left.
// The coast is bent by large, slow noise so it never reads as a ruled line.
static float land(float2 p) {
    float2 big = float2(fbm(p * 2.2 + 7.0), fbm(p * 2.2 - 5.0)) - 0.5;
    float along = dot(p + big * 0.95, float2(0.62, 0.78));
    float rise = clamp(1.18 - along * 1.08, 0.0, 1.0);
    float2 w = p + big * 0.08;
    float hills = fbm(w * 3.2);
    float peaks = ridged(w * 2.4);
    return 0.17 + 0.55 * rise * (0.45 + 0.5 * hills) + 0.35 * pow(rise, 2.5) * peaks + 0.012 * fbm(w * 14.0);
}
// The river spreads as it crosses the low coastal plain: an estuary.
static float widthAt(float2 rd, float ground) {
    return halfWidth(rd.y) * (1.0 + 1.1 * smoothstep(0.38, 0.24, ground));
}
static float height(float2 p) {
    float2 rd = riverDist(p);
    float h = land(p);
    float hw = widthAt(rd, h);
    float valley = smoothstep(hw * 6.0, hw * 0.5, rd.x);
    return mix(h, min(h, 0.262 + 0.12 * (1.0 - rd.y)), valley * 0.9);
}

kernel void render(texture2d<float, access::write> out [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 R = float2(out.get_width(), out.get_height());
    if (gid.x >= uint(R.x) || gid.y >= uint(R.y)) return;
    float3 acc = 0;
    // 2x2 supersampling.
    for (int sy = 0; sy < 2; sy++) for (int sx = 0; sx < 2; sx++) {
    float2 p = (float2(gid) + float2(0.25 + 0.5 * sx, 0.25 + 0.5 * sy)) / R;
    float e = 1.5 / R.x;
    float2 rd = riverDist(p);
    float h = height(p);
    float hx = height(p + float2(e, 0)) - height(p - float2(e, 0));
    float hy = height(p + float2(0, e)) - height(p - float2(0, e));
    float3 n = normalize(float3(-hx * 70.0, -hy * 70.0, 1.0));
    float3 L = normalize(float3(-0.55, -0.62, 0.58));
    float sh = clamp(dot(n, L), 0.0, 1.0);
    float det = fbm(p * 22.0);
    float sea = 0.235;
    float3 sand = float3(0.80, 0.72, 0.55), gl1 = float3(0.55, 0.60, 0.38), gl2 = float3(0.36, 0.46, 0.27);
    float3 fo = float3(0.20, 0.31, 0.18), ro = float3(0.50, 0.47, 0.43), sn = float3(0.93, 0.93, 0.92);
    float slope = length(float2(hx, hy)) * 70.0;
    float3 col = sand;
    col = mix(col, gl1, smoothstep(0.255, 0.285, h));
    col = mix(col, gl2, smoothstep(0.34, 0.44, h) * (0.7 + 0.3 * det));
    col = mix(col, fo, smoothstep(0.40, 0.52, h) * smoothstep(0.2, 0.7, det + 0.2));
    col = mix(col, ro, clamp(smoothstep(0.58, 0.70, h) * 0.8 + smoothstep(0.6, 1.3, slope) * 0.5, 0.0, 1.0));
    col = mix(col, sn, smoothstep(0.72, 0.80, h + det * 0.05) * (1.0 - smoothstep(1.0, 1.8, slope) * 0.6));
    col *= (0.40 + 0.78 * sh) * (0.92 + 0.12 * det);
    // Tidal flats: wet sand the falling sea has just uncovered.
    float flat = smoothstep(sea + 0.035, sea + 0.004, h) * step(sea, h);
    float3 wet = mix(float3(0.70, 0.63, 0.49), float3(0.42, 0.39, 0.32), smoothstep(sea + 0.02, sea, h)) * (0.95 + 0.08 * fbm(p * 90.0));
    col = mix(col, wet * (0.75 + 0.35 * sh), flat);
    // The river.
    float hw = widthAt(rd, land(p));
    float px = 1.0 / R.x;
    float water = smoothstep(hw + px * 1.5, hw - px * 1.5, rd.x) * step(sea, h);
    float bank = smoothstep(hw * 2.4, hw, rd.x) * (1.0 - water);
    col *= 1.0 - bank * 0.30;
    float3 wc = mix(float3(0.06, 0.22, 0.28), float3(0.10, 0.33, 0.40), rd.y);
    float sheen = pow(clamp(1.0 - rd.x / hw, 0.0, 1.0), 0.7) * smoothstep(0.4, 0.8, fbm(p * 14.0 + rd.y * 3.0));
    wc += float3(0.30, 0.42, 0.46) * sheen * 0.35;
    col = mix(col, wc, water);
    // The sea.
    if (h < sea) {
        float dp = sea - h;
        float3 s1 = float3(0.36, 0.70, 0.68), s2 = float3(0.10, 0.43, 0.54), s3 = float3(0.03, 0.16, 0.29);
        float3 sc = mix(s1, s2, smoothstep(0.0, 0.025, dp)); sc = mix(sc, s3, smoothstep(0.025, 0.13, dp));
        float w1 = fbm(p * 22.0), w2 = fbm(p * 41.8 + 3.0);
        float3 wn = normalize(float3((w1 - 0.5) * 0.5, (w2 - 0.5) * 0.5, 1.0));
        sc += pow(max(dot(reflect(-L, wn), float3(0, 0, 1)), 0.0), 36.0) * 0.30;
        sc = mix(sc, float3(0.95, 0.97, 0.97), smoothstep(0.004, 0.0, dp) * smoothstep(0.35, 0.75, fbm(p * 120.0)) * 0.8);
        col = mix(col, sc, smoothstep(0.0, 0.0015, dp));
    }
    // Soft light falloff toward the corners.
    col *= 0.84 + 0.20 * smoothstep(1.05, 0.25, length(p - float2(0.40, 0.42)));
    acc += pow(clamp(col, 0.0, 1.0), float3(0.95));
    }
    out.write(float4(acc * 0.25, 1.0), gid);
}
"""

let args = CommandLine.arguments
guard args.count >= 2 else { FileHandle.standardError.write("usage: render.swift <out.png> [size]\n".data(using: .utf8)!); exit(2) }
let size = args.count >= 3 ? Int(args[2])! : 2048
guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { fatalError("no Metal device") }
let library = try device.makeLibrary(source: shader, options: nil)
let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "render")!)
let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
desc.usage = [.shaderWrite]
desc.storageMode = .shared
let texture = device.makeTexture(descriptor: desc)!
let cmd = queue.makeCommandBuffer()!
let enc = cmd.makeComputeCommandEncoder()!
enc.setComputePipelineState(pipeline)
enc.setTexture(texture, index: 0)
enc.dispatchThreads(MTLSize(width: size, height: size, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
enc.endEncoding()
cmd.commit()
cmd.waitUntilCompleted()
if let error = cmd.error { fatalError("render failed: \(error)") }

var pixels = [UInt8](repeating: 0, count: size * size * 4)
texture.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let image = ctx.makeImage()!
let url = URL(fileURLWithPath: args[1])
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
print("wrote \(url.path) (\(size)×\(size))")
