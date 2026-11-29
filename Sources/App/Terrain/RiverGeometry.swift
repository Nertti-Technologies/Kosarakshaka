import Foundation
import simd

/// River network geometry: meandering centrelines with widths, built from the
/// layout. Folders of many files feed tributaries; tributaries feed one trunk
/// that fans into a delta at the coast; lakes drain through outlet channels.
struct RiverGeometry: Sendable {
    enum Kind: Float, Sendable { case clear = 0, silty = 1, dry = 2 }
    struct River: Sendable {
        var points: [SIMD2<Float>]
        var halfWidth: Float
        var kind: Kind
        var sourceId: String? = nil       // a leaf river: dries from its spring downwards
        var members: [String]? = nil
        var group: String? = nil          // a tributary: thins as its sources dry
        var upstream: [String]? = nil     // a trunk segment: thins as everything above dries
        var lakeId: String? = nil         // a lake outlet
        /// What flows through it, in GB (T-018): its source, its group, or everything upstream.
        var discharge: Double = 0
        /// It begins where other rivers join it (a tributary's mouth or the trunk).
        var startsAtConfluence: Bool { group != nil || upstream != nil }
    }
    static let maxRivers = 40, maxLakes = 6
    var rivers: [River] = []
    var outlets: [String: (start: SIMD2<Float>, dir: SIMD2<Float>)] = [:]
    var groupGB: [String: Double] = [:]

    static func hwLeaf(_ gb: Double) -> Float { Float(0.7 + gb.squareRoot() * 0.55) }
    static func hwGroup(_ gb: Double) -> Float { Float(1.0 + gb.squareRoot() * 0.62) }
    static func hwTrunk(_ gb: Double) -> Float { Float(1.3 + gb.squareRoot() * 0.72) }

    private static let join: [String: [SIMD2<Float>]] = ["B": [[585, 404]], "C": [[745, 474]], "K": [[1030, 470], [835, 545]], "D": [[660, 700], [905, 612]]]
    static let trunk: [SIMD2<Float>] = [[300, 330], [585, 404], [745, 474], [835, 545], [905, 612]]
    static let upstreamOf: [[String]] = [["A"], ["A", "B"], ["A", "B", "C"], ["A", "B", "C", "K"], ["A", "B", "C", "K", "D"]]

    private static func hash1(_ n: Float) -> Float { let x = sin(n * 127.1) * 43758.5453; return x - floor(x) }
    private static func vn1(_ x: Float) -> Float { let i = floor(x), f = x - i, u = f * f * (3 - 2 * f); return hash1(i) * (1 - u) + hash1(i + 1) * u }

    /// A Catmull-Rom spline through the nodes, with natural multi-scale meander.
    /// `meanderSpan` sizes the meanders when the path runs on past what is seen
    /// (an extension out to deep water): they follow the visible length, so a
    /// longer hidden tail does not steepen them into zig-zags.
    static func path(_ nodes: [SIMD2<Float>], halfWidth hw: Float, seed: Float, meanderSpan: Float? = nil) -> [SIMD2<Float>] {
        var pts: [SIMD2<Float>] = []
        for k in 0..<(nodes.count - 1) {
            let p0 = nodes[max(0, k - 1)], p1 = nodes[k], p2 = nodes[k + 1], p3 = nodes[min(nodes.count - 1, k + 2)]
            let n = max(2, Int(ceil(simd_length(p2 - p1) / 4)))
            for i in (k == 0 ? 0 : 1)...n {
                let t = Float(i) / Float(n), t2 = t * t, t3 = t2 * t
                let a: SIMD2<Float> = 2 * p1
                let b: SIMD2<Float> = (p2 - p0) * t
                var c: SIMD2<Float> = 2 * p0 - 5 * p1
                c += 4 * p2 - p3
                var d: SIMD2<Float> = 3 * p1 - p0
                d -= 3 * p2 - p3
                pts.append(0.5 * (a + b + c * t2 + d * t3))
            }
        }
        var cum: [Float] = [0]
        for i in 1..<pts.count { cum.append(cum[i - 1] + simd_length(pts[i] - pts[i - 1])) }
        let total = cum.last ?? 1
        let amp = (5 + hw * 3) * max(1, min(2.4, (meanderSpan ?? total) / 260))
        return pts.indices.map { i in
            let a = pts[max(0, i - 1)], b = pts[min(pts.count - 1, i + 1)], d = b - a, l = max(simd_length(d), 0.0001)
            let u = cum[i] / max(total, 1), taper = sin(Float.pi * min(1, u * 1.02))
            let n1: Float = (vn1(cum[i] * 0.02 + seed) - 0.5) * 2
            let n2: Float = (vn1(cum[i] * 0.055 + seed * 3) - 0.5) * 0.9
            let n3: Float = (vn1(cum[i] * 0.11 + seed * 5) - 0.5) * 0.12
            let off: Float = amp * taper * (n1 + n2 + n3)
            return pts[i] + SIMD2<Float>(-d.y / l, d.x / l) * off
        }
    }

    /// Carries a channel on in the direction it was flowing, out to deep water,
    /// so it always meets the sea wherever the tide line is. More free space
    /// lowers the sea and exposes more seabed (BasinLayout.seaLevel), so a fixed
    /// mouth would leave rivers ending on dry flats. Under-water parts are not
    /// drawn (Terrain.metal draws rivers only where h >= sea), so the extension
    /// shows only across exposed flats.
    static func toDeepWater(from a: SIMD2<Float>, to b: SIMD2<Float>) -> SIMD2<Float> {
        let sea = BasinLayout.sea
        let c = SIMD2(Float(sea.cx), Float(sea.cy))
        let dir = simd_normalize(b - a)
        // On to the point of closest approach to the sea's centre (channels
        // here head roughly toward it), and never less than 0.45 of the sea's
        // radius: that is deep water, where the seabed lies below the lowest
        // sea level (see the basin floor in Terrain.metal).
        let along = max(0, simd_dot(c - b, dir))
        return b + dir * max(along, Float(sea.r) * 0.45)
    }

    init(layout: BasinLayout) {
        let sea = BasinLayout.sea
        for s in layout.springs { groupGB[s.group, default: 0] += Double(s.source.bytes) / 1e9 }
        for (i, s) in layout.springs.enumerated() {
            let j = BasinLayout.junctions[s.group]!, gb = Double(s.source.bytes) / 1e9
            let mid = SIMD2((s.at.x + j.x) / 2 + 20, (s.at.y + j.y) / 2)
            rivers.append(River(points: Self.path([s.at, mid, j], halfWidth: Self.hwLeaf(gb), seed: Float(i) * 7.3 + 1), halfWidth: Self.hwLeaf(gb),
                                kind: s.source.kind == .review ? .silty : .clear, sourceId: s.source.id, members: s.members, discharge: gb))
        }
        for (i, g) in ["B", "C", "K", "D"].enumerated() where (groupGB[g] ?? 0) > 0 {
            rivers.append(River(points: Self.path([BasinLayout.junctions[g]!] + Self.join[g]!, halfWidth: Self.hwGroup(groupGB[g]!), seed: 40 + Float(i) * 5.1),
                                halfWidth: Self.hwGroup(groupGB[g]!), kind: g == "D" ? .silty : .clear, group: g, discharge: groupGB[g]!))
        }
        for i in 0..<4 {
            let gb = Self.upstreamOf[i].reduce(0) { $0 + (groupGB[$1] ?? 0) }
            guard gb > 0 else { continue }
            rivers.append(River(points: Self.path([Self.trunk[i], Self.trunk[i + 1]], halfWidth: Self.hwTrunk(gb), seed: 60 + Float(i) * 3.7), halfWidth: Self.hwTrunk(gb), kind: .clear, upstream: Self.upstreamOf[i], discharge: gb))
        }
        let all = Self.upstreamOf[4].reduce(0) { $0 + (groupGB[$1] ?? 0) }
        let cx = Float(sea.cx), cy = Float(sea.cy), rf = Float(sea.r)
        let th0 = atan2(612 - cy, 905 - cx), hm = SIMD2(cx + (rf + 30) * cos(th0), cy + (rf + 30) * sin(th0))
        if all > 0 {
            rivers.append(River(points: Self.path([[905, 612], hm], halfWidth: Self.hwTrunk(all), seed: 77), halfWidth: Self.hwTrunk(all), kind: .clear, upstream: Self.upstreamOf[4], discharge: all))
            for (i, d) in [Float(-0.08), 0, 0.075].enumerated() {
                let th = th0 + d, e = SIMD2(cx + rf * 0.55 * cos(th), cy + rf * 0.55 * sin(th))
                let mid = SIMD2((hm.x + e.x) / 2 + Float(i - 1) * 18, (hm.y + e.y) / 2)
                rivers.append(River(points: Self.path([hm, mid, e, Self.toDeepWater(from: mid, to: e)], halfWidth: Self.hwTrunk(all) * 0.55, seed: 90 + Float(i) * 9,
                                                      meanderSpan: simd_length(e - hm)),
                                    halfWidth: Self.hwTrunk(all) * 0.55, kind: .clear, upstream: Self.upstreamOf[4], discharge: all / 3))
            }
        }
        for (i, lake) in layout.lakes.enumerated() {
            let c = lake.center
            let th = atan2(c.y - cy, c.x - cx)
            let coast = SIMD2(cx + rf * 0.62 * cos(th), cy + rf * 0.62 * sin(th))
            let nearest = Self.trunk.min { simd_length($0 - c) < simd_length($1 - c) }!
            let to = simd_length(nearest - c) < simd_length(coast - c) * 0.6 ? nearest : coast
            let dir = simd_normalize(to - c), start = c + dir * lake.radius * 0.85
            let hw: Float = lake.source.kind == .protected ? 1.8 : Float(1.0 + (Double(lake.source.bytes) / 1e9).squareRoot() * 0.5)
            outlets[lake.source.id] = (start, dir)
            let mid = SIMD2((start.x + to.x) / 2, (start.y + to.y) / 2 + 10)
            let nodes = to == coast ? [start, mid, to, Self.toDeepWater(from: mid, to: to)] : [start, mid, to]
            rivers.append(River(points: Self.path(nodes, halfWidth: hw, seed: 120 + Float(i) * 6.1, meanderSpan: simd_length(to - start)), halfWidth: hw,
                                kind: lake.source.kind == .protected ? .dry : (lake.source.kind == .review ? .silty : .clear), lakeId: lake.source.id,
                                discharge: Double(lake.source.bytes) / 1e9))
        }
        if rivers.count > Self.maxRivers { rivers = Array(rivers.prefix(Self.maxRivers)) }
    }

    /// Surface speed in stage units per second (T-018): discharge over width, so
    /// for the same flow a narrow channel runs faster than a wide one, and
    /// bigger rivers run a little faster. Kept within a calm range.
    static func speed(discharge gb: Double, halfWidth hw: Float) -> Float {
        let q = Float((max(0, gb)).squareRoot())
        return min(42, max(14, 14 + 9 * q / max(0.5, hw)))
    }

    /// The flow along every segment: unit tangent and speed (T-018).
    func flowSamples() -> [(river: Int, tangent: SIMD2<Float>, speed: Float)] {
        var out: [(river: Int, tangent: SIMD2<Float>, speed: Float)] = []
        for (ri, r) in rivers.enumerated() {
            let v = Self.speed(discharge: r.discharge, halfWidth: r.halfWidth)
            for k in 0..<max(0, r.points.count - 1) {
                let d = r.points[k + 1] - r.points[k]
                guard simd_length(d) > 1e-4 else { continue }
                out.append((ri, simd_normalize(d), v))
            }
        }
        return out
    }

    /// Flattened segments for the GPU: (a.x, a.y, b.x, b.y) and (river index, start distance, length, half width).
    func segments() -> (seg: [SIMD4<Float>], meta: [SIMD4<Float>], totals: [Float]) {
        var seg: [SIMD4<Float>] = [], meta: [SIMD4<Float>] = [], totals: [Float] = []
        for (ri, r) in rivers.enumerated() {
            var cum: Float = 0
            for k in 0..<(r.points.count - 1) {
                let a = r.points[k], b = r.points[k + 1], l = simd_length(b - a)
                seg.append(SIMD4(a.x, a.y, b.x, b.y)); meta.append(SIMD4(Float(ri), cum, l, r.halfWidth)); cum += l
            }
            totals.append(max(cum, 1))
        }
        return (seg, meta, totals)
    }
}
