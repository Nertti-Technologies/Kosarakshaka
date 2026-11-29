import Foundation
import simd

/// The one waterfall on the map: on the river of the single largest item,
/// protected or not (owner decisions, 2026-10-12). A protected item is a
/// dammed lake whose outlet is drawn dry; when it carries the waterfall, that
/// outlet flows (TerrainRenderer.waterState). It still cannot be cleaned. A rock step is cut across that river partway
/// down its course; close up, its water falls over it (Terrain.metal).
///
/// Its size follows the item's: a bigger item has a taller, wider fall. It
/// dries with its river when the item is cleaned, and moves when another item
/// becomes the largest (the layout, and so the field, is rebuilt then).
struct Waterfall: Equatable, Sendable {
    /// Which river (index into RiverGeometry.rivers) and the item it carries.
    var river: Int
    var sourceId: String
    /// The lip's centre, in stage units, and the downstream direction (unit).
    var lip: SIMD2<Float>
    var dir: SIMD2<Float>
    /// How far down the river the lip is, 0 at the spring … 1 at the mouth:
    /// the drying front passes it here (shade() compares it with rf).
    var along: Float
    /// Height of the step (field height units), the curtain's width and how
    /// far the falling water travels from the lip before it lands (stage units).
    var drop: Float
    var width: Float
    var throwLength: Float
    /// The river's own half width there.
    var riverHalfWidth: Float

    /// Where the fall sits along a leaf river (from its spring), and along a
    /// lake's outlet (from the lake).
    static let leafAlong: Float = 0.42, outletAlong: Float = 0.30

    /// The fall for this layout, or nil when there are no single items.
    static func place(layout: BasinLayout, geometry g: RiverGeometry) -> Waterfall? {
        // The single largest item: a spring's own source, or a lake's.
        var best: (id: String, bytes: Int64)?
        for s in layout.springs where s.combinedCount == 1 || s.members == nil {
            if s.source.bytes > (best?.bytes ?? 0) { best = (s.source.id, s.source.bytes) }
        }
        for l in layout.lakes where l.source.bytes > (best?.bytes ?? 0) { best = (l.source.id, l.source.bytes) }
        guard let best else { return nil }
        func carries(_ r: RiverGeometry.River) -> Bool {
            if r.sourceId == best.id || r.lakeId == best.id { return true }
            return r.members?.contains(best.id) ?? false
        }
        guard let ri = g.rivers.firstIndex(where: carries) else { return nil }
        let r = g.rivers[ri]
        // On the straightest stretch near the usual place: a rock step across
        // a bend cuts the river diagonally and leaves it looking like a plank.
        let base = r.lakeId != nil ? outletAlong : leafAlong
        // Inland, in the hills: near the coast the cliff would rise out of the
        // sea as an island. Of the places on land, the straightest reach.
        // The whole fall, from its lip to the far side of its pool.
        func inland(_ f: Float) -> Bool {
            guard let (p, dir) = Self.point(on: r.points, at: f) else { return false }
            let sea = BasinLayout.sea, c = SIMD2(Float(sea.cx), Float(sea.cy))
            let far = p + dir * 40
            return simd_length(p - c) / Float(sea.r) > 1.25 && simd_length(far - c) / Float(sea.r) > 1.25
        }
        let near = stride(from: base - 0.14, through: base + 0.14, by: 0.02).filter(inland)
        let candidates = near.isEmpty ? stride(from: Float(0.02), through: 0.9, by: 0.02).filter(inland) : near
        // A river near the coast all the way (a coastal lake's outlet): the
        // fall goes where its pool is furthest from the sea, never in it.
        func poolInland(_ f: Float) -> Float {
            guard let (p, dir) = Self.point(on: r.points, at: f) else { return 0 }
            let sea = BasinLayout.sea
            return simd_length(p + dir * 40 - SIMD2(Float(sea.cx), Float(sea.cy))) / Float(sea.r)
        }
        let at = candidates.min { Self.bend(r.points, at: $0) < Self.bend(r.points, at: $1) }
            ?? stride(from: Float(0.02), through: 0.9, by: 0.02).max { poolInland($0) < poolInland($1) } ?? base
        guard let (lip, dir) = Self.point(on: r.points, at: at) else { return nil }
        let gb = Double(best.bytes) / 1e9
        // Grows with the size, gently: a 1 GB item gets a low step, 100 GB a tall one.
        let grow = Float(min(1, max(0, log10(max(gb, 0.1)) / 2)))
        // A fall that reads as one: a drop many times the trees' height
        // (about 30–45 world units), a little wider than the river, landing
        // well out from the cliff.
        // A wall many times the trees' height across the whole valley (about
        // 75–100 world units high), the water landing well out from its foot.
        let width = max(12, r.halfWidth * 4.0) * (0.9 + 0.2 * grow)
        let drop: Float = 0.16 + 0.05 * grow
        return Waterfall(river: ri, sourceId: best.id, lip: lip, dir: dir, along: at, drop: drop, width: width,
                         throwLength: 8 + 6 * grow, riverHalfWidth: r.halfWidth)
    }

    /// How much the river turns around a point (radians over about 60 stage
    /// units either side): 0 on a straight reach.
    static func bend(_ pts: [SIMD2<Float>], at f: Float) -> Float {
        var cum: [Float] = [0]
        for i in 1..<pts.count { cum.append(cum[i - 1] + simd_length(pts[i] - pts[i - 1])) }
        let total = max(cum.last!, 1)
        guard let (_, a) = point(on: pts, at: max(0, f - 60 / total)), let (_, b) = point(on: pts, at: f),
              let (_, c) = point(on: pts, at: min(1, f + 60 / total)) else { return .infinity }
        return acos(max(-1, min(1, simd_dot(a, b)))) + acos(max(-1, min(1, simd_dot(b, c))))
    }

    /// The point a fraction of the way along a polyline (by length), and the
    /// downstream direction there, smoothed over a few segments.
    static func point(on pts: [SIMD2<Float>], at fraction: Float) -> (SIMD2<Float>, SIMD2<Float>)? {
        guard pts.count >= 2 else { return nil }
        var cum: [Float] = [0]
        for i in 1..<pts.count { cum.append(cum[i - 1] + simd_length(pts[i] - pts[i - 1])) }
        let total = cum.last!, want = total * min(1, max(0, fraction))
        guard total > 0 else { return nil }
        let k = max(1, cum.firstIndex { $0 >= want } ?? pts.count - 1)
        let seg = max(cum[k] - cum[k - 1], 1e-4), t = (want - cum[k - 1]) / seg
        let p = pts[k - 1] + (pts[k] - pts[k - 1]) * t
        let a = pts[max(0, k - 4)], b = pts[min(pts.count - 1, k + 3)]
        guard simd_length(b - a) > 1e-4 else { return nil }
        return (p, simd_normalize(b - a))
    }

    /// For the field kernel (buffer 5): the lip and direction, then drop,
    /// width, throw and the plunge pool's radius. A zero drop means no fall.
    var fieldParams: [SIMD4<Float>] {
        [SIMD4(lip.x, lip.y, dir.x, dir.y), SIMD4(drop, width, throwLength, poolRadius)]
    }
    /// The plunge pool, scoured a little wider than the river.
    /// The plunge pool: wide, about one and a half curtains across.
    var poolRadius: Float { max(riverHalfWidth * 4.0, width * 1.5) }
    /// The pool's centre: just below where the falling water lands.
    var poolCentre: SIMD2<Float> { lip + dir * (throwLength + poolRadius * 0.55) }
    static let none: [SIMD4<Float>] = [.zero, .zero]
    /// How far trees keep back from the pool (and the cliff, scaled from it).
    var treeClearRadius: Float { poolRadius * 1.6 }
    /// How much of the falling water shows: none in the overview, fading in
    /// between 1.6× and 2.4× zoom.
    static func visibility(zoom: CGFloat) -> Float { Float(min(1, max(0, (zoom - 1.6) / 0.8))) }
}
