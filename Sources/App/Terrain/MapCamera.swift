import Foundation
import SwiftUI
import simd

/// The 3D map's camera (ADR-0003): it looks down at a target on the stage
/// from a distance, tilted by `pitch` and turned by `heading`. Zoom brings it
/// closer; pan moves the target.
///
/// COUPLED (C3, as StageTransform was): the renderer draws through this and
/// MapLabels places labels through this, built from the same inputs in the
/// same transaction, so labels cannot drift off their rivers. Neither side may
/// project any other way.
struct MapCamera: Equatable {
    let size: CGSize
    var insets = EdgeInsets()
    var zoom: CGFloat = 1
    /// Moves the target from the stage's centre, in stage units.
    var pan: CGPoint = .zero
    /// Radians; 0 looks north (up the stage).
    var heading: Float = 0
    /// Radians above the horizon: π/2 is straight down.
    var pitch: Float = MapCamera.defaultPitch
    /// The ground's field height under the target, so the camera aims at the
    /// ground (close up in the hills, aiming at sea level framed the wrong
    /// place). COUPLED (C3): the renderer and MapLabels both take it from the
    /// same HeightGrid (groundHeight below).
    var groundHeight: Float = MapCamera.datum

    static let defaultPitch: Float = 0.62          // about 35°
    /// Down to almost level: standing at a waterfall's pool and looking at it.
    static let pitchRange: ClosedRange<Float> = 0.05...1.45
    static let fovY: Float = 0.62                   // about 35°
    static let maxZoom: CGFloat = 12
    /// World units per field height unit (Terrain.metal's V_SCALE, a little
    /// raised so the hills read as hills at a slant).
    static let verticalScale: Float = 470
    /// The field's height of the sea when the disk is full (BasinLayout.seaLevel).
    static let datum: Float = 0.30

    var aspect: Float { Float(max(1, size.width) / max(1, size.height)) }

    /// How far the camera stands at zoom 1: far enough that the stage's width
    /// fills the free area's width (or its height, the free height).
    var baseDistance: Float {
        let freeW = max(1, size.width - insets.leading - insets.trailing), freeH = max(1, size.height - insets.top - insets.bottom)
        let t = tan(Self.fovY / 2)
        let byWidth = Float(BasinLayout.stage.width) * 0.5 / (t * aspect * Float(freeW / max(1, size.width)))
        let byHeight = Float(BasinLayout.stage.height) * 0.5 * sin(pitch) / (t * Float(freeH / max(1, size.height)))
        return max(byWidth, byHeight) * 0.92
    }
    var distance: Float { baseDistance / Float(zoom) }
    var target: SIMD3<Float> {
        SIMD3(Float(BasinLayout.stage.width / 2 + pan.x), (max(groundHeight, Self.datum) - Self.datum) * Self.verticalScale * Float(min(1, (zoom - 1) / 2)),
              Float(BasinLayout.stage.height / 2 + pan.y))
    }
    var eye: SIMD3<Float> {
        let back = SIMD3<Float>(sin(heading) * cos(pitch), sin(pitch), cos(heading) * cos(pitch))
        return target + back * distance
    }

    /// Perspective, shifted so the target sits at the centre of the area not
    /// covered by floating controls (a lens shift, so nothing is distorted).
    var viewProjection: simd_float4x4 {
        let f = eye, c = target
        let zAxis = simd_normalize(f - c)
        let xAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), zAxis))
        let yAxis = simd_cross(zAxis, xAxis)
        let view = simd_float4x4(columns: (
            SIMD4(xAxis.x, yAxis.x, zAxis.x, 0), SIMD4(xAxis.y, yAxis.y, zAxis.y, 0),
            SIMD4(xAxis.z, yAxis.z, zAxis.z, 0), SIMD4(-simd_dot(xAxis, f), -simd_dot(yAxis, f), -simd_dot(zAxis, f), 1)))
        let near: Float = max(1, distance * 0.02), far: Float = distance * 12 + 6000
        let ys = 1 / tan(Self.fovY / 2), xs = ys / aspect
        let freeC = CGPoint(x: insets.leading + (size.width - insets.leading - insets.trailing) / 2, y: insets.top + (size.height - insets.top - insets.bottom) / 2)
        let sx = Float((freeC.x / max(1, size.width)) * 2 - 1), sy = Float(1 - (freeC.y / max(1, size.height)) * 2)
        let proj = simd_float4x4(columns: (
            SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0),
            SIMD4(-sx, -sy, far / (near - far), -1), SIMD4(0, 0, near * far / (near - far), 0)))
        return proj * view
    }

    /// A stage point at a field height, in view points (top-left based); nil
    /// behind the camera.
    func point(_ p: SIMD2<Float>, height h: Float) -> CGPoint? {
        let world = SIMD4<Float>(p.x, (h - Self.datum) * Self.verticalScale, p.y, 1)
        let c = viewProjection * world
        guard c.w > 1e-3 else { return nil }
        let ndc = SIMD2(c.x / c.w, c.y / c.w)
        return CGPoint(x: CGFloat(ndc.x * 0.5 + 0.5) * size.width, y: CGFloat(1 - (ndc.y * 0.5 + 0.5)) * size.height)
    }

    /// Whether the ground at a stage point (field height `h`) can be seen from
    /// the camera: a few samples along the line to the eye, each checked
    /// against the ground under it. A label behind a hill is hidden.
    func canSee(_ p: SIMD2<Float>, height h: Float, heights: HeightGrid) -> Bool {
        let from = SIMD3<Float>(p.x, (h - Self.datum) * Self.verticalScale + 3, p.y), to = eye
        for i in 1...14 {
            let t = Float(i) / 15, q = from + (to - from) * t
            let ground = (max(heights.smoothHeight(at: SIMD2(q.x, q.z)), Self.datum) - Self.datum) * Self.verticalScale
            if ground > q.y + 1 { return false }
        }
        return true
    }

    /// The ground grid: `gridSize`² points spread from the target outward,
    /// densely near it and ever wider toward the horizon (spacing grows with
    /// the 1.7th power of the distance), so close views stay smooth and the
    /// far land still reaches the horizon, at a fixed cost.
    static let gridSize = 769
    var gridReach: Float { max(2400, distance * 4) }
    static let gridPower: Float = 1.7

    /// The sun's orthographic view of a square of ground around `centre`
    /// (half width `half`), for the trees' shadow map (Terrain.metal treeShadow).
    static func sunViewProjection(centre: SIMD3<Float>, half: Float) -> simd_float4x4 {
        let l = simd_normalize(SIMD3<Float>(-0.55, 0.62, -0.6))      // toward the sun (Terrain.metal Lw)
        let f = centre + l * 1500, zAxis = l
        let xAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), zAxis)), yAxis = simd_cross(zAxis, xAxis)
        let view = simd_float4x4(columns: (
            SIMD4(xAxis.x, yAxis.x, zAxis.x, 0), SIMD4(xAxis.y, yAxis.y, zAxis.y, 0),
            SIMD4(xAxis.z, yAxis.z, zAxis.z, 0), SIMD4(-simd_dot(xAxis, f), -simd_dot(yAxis, f), -simd_dot(zAxis, f), 1)))
        let n: Float = 1, fa: Float = 3200
        let proj = simd_float4x4(columns: (SIMD4(1 / half, 0, 0, 0), SIMD4(0, 1 / half, 0, 0), SIMD4(0, 0, 1 / (n - fa), 0), SIMD4(0, 0, n / (n - fa), 1)))
        return proj * view
    }

    /// Packed exactly like Camera3D in Terrain.metal.
    func gpu(fog: Float, sun: simd_float4x4 = matrix_identity_float4x4, shadow: Float = 0, texel: Float = 1.0 / 2048) -> [Float] {
        let m = viewProjection
        var out: [Float] = []
        for col in [m.columns.0, m.columns.1, m.columns.2, m.columns.3] { out += [col.x, col.y, col.z, col.w] }
        let e = eye, t = target
        // The mesh is finest at its centre. Looking down that is the target;
        // looking along the ground the near ground matters too, so the centre
        // moves toward the viewer as the camera levels out.
        let toward = 0.45 * (1 - min(1, pitch / 0.7))
        out += [e.x, e.y, e.z, Self.verticalScale]
        out += [t.x + (e.x - t.x) * toward, t.z + (e.z - t.z) * toward, gridReach, Self.gridPower]
        out += [Float(bitPattern: UInt32(Self.gridSize)), Float(bitPattern: UInt32(Self.gridSize)), fog, 0]
        for col in [sun.columns.0, sun.columns.1, sun.columns.2, sun.columns.3] { out += [col.x, col.y, col.z, col.w] }
        out += [shadow, texel, 0, 0]
        return out
    }

    // MARK: Gestures

    func zoomed(by factor: CGFloat) -> CGFloat { min(Self.maxZoom, max(1, zoom * factor)) }
    /// How much close-up relief the ground gets: none in the overview, full by 3×.
    static func groundDetail(zoom: CGFloat) -> Float { Float(min(1, max(0, (zoom - 1.4) / 1.6))) }

    /// Where a view point lands on the ground (at the aim's height), in stage
    /// units; nil toward the sky.
    func groundPoint(_ v: CGPoint) -> SIMD2<Float>? {
        let inv = viewProjection.inverse
        let x = Float(v.x / max(1, size.width)) * 2 - 1, y = 1 - Float(v.y / max(1, size.height)) * 2
        func unproject(_ z: Float) -> SIMD3<Float> { let w = inv * SIMD4(x, y, z, 1); return SIMD3(w.x, w.y, w.z) / w.w }
        let a = unproject(0), b = unproject(1), d = b - a
        guard d.y < -1e-4 else { return nil }
        let t = (target.y - a.y) / d.y
        let g = a + d * t
        return SIMD2(g.x, g.z)
    }
    /// Zoom and pan for zooming by `factor` toward a view point: the ground
    /// under the pointer stays under it (as near as the aim's height allows).
    func zoomed(by factor: CGFloat, toward v: CGPoint) -> (zoom: CGFloat, pan: CGPoint) {
        let z = zoomed(by: factor)
        guard let g = groundPoint(v) else { return (z, pan) }
        let k = Float(1 - zoom / z)
        let t = SIMD2(target.x, target.z), moved = t + (g - t) * k
        let mx = BasinLayout.stage.width * 0.6, my = BasinLayout.stage.height * 0.6
        return (z, CGPoint(x: min(mx, max(-mx, CGFloat(moved.x) - BasinLayout.stage.width / 2)),
                           y: min(my, max(-my, CGFloat(moved.y) - BasinLayout.stage.height / 2))))
    }
    /// Pan by a drag of `delta` view points: the ground follows the pointer.
    func panned(by delta: CGSize) -> CGPoint {
        // A view point covers about this many stage units at the target.
        let perPoint = CGFloat(2 * distance * tan(Self.fovY / 2)) / max(1, size.height)
        let dx = -delta.width * perPoint, dy = -delta.height * perPoint / CGFloat(max(0.35, sin(pitch)))
        let c = CGFloat(cos(heading)), s = CGFloat(sin(heading))
        let mx = BasinLayout.stage.width * 0.6, my = BasinLayout.stage.height * 0.6
        let x = pan.x + dx * c + dy * s, y = pan.y - dx * s + dy * c
        return CGPoint(x: min(mx, max(-mx, x)), y: min(my, max(-my, y)))
    }
}

extension MapCamera {
    /// The ground height under where this camera aims, from a height grid.
    /// Smoothed over a wide disc and interpolated, so the aim never jumps
    /// from one grid point to the next as the camera moves (that shook the
    /// whole view while zooming).
    static func groundHeight(pan: CGPoint, heights: HeightGrid?) -> Float {
        guard let heights else { return datum }
        let c = SIMD2(Float(BasinLayout.stage.width / 2 + pan.x), Float(BasinLayout.stage.height / 2 + pan.y))
        var sum: Float = 0, n: Float = 0
        for dy in stride(from: -48, through: 48, by: 16) { for dx in stride(from: -48, through: 48, by: 16) {
            let w = Float(1) / (1 + Float(dx * dx + dy * dy) / 1500)
            sum += max(heights.smoothHeight(at: c + SIMD2(Float(dx), Float(dy))), datum) * w; n += w
        } }
        return sum / n
    }
}

/// Field heights on the CPU, for placing labels on the ground (MapLabels).
/// A downsampled copy of the baked field, handed over once per bake.
struct HeightGrid: Equatable, Sendable {
    let origin: SIMD2<Float>, step: Float, width: Int, height: Int
    let values: [Float]
    /// Bilinear between the four nearest samples.
    func smoothHeight(at p: SIMD2<Float>) -> Float {
        let g = (p - origin) / step
        let x0 = Int(max(0, min(Float(width - 2), floor(g.x)))), y0 = Int(max(0, min(Float(height - 2), floor(g.y))))
        let fx = max(0, min(1, g.x - Float(x0))), fy = max(0, min(1, g.y - Float(y0)))
        let a = values[y0 * width + x0], b = values[y0 * width + x0 + 1], c = values[(y0 + 1) * width + x0], d = values[(y0 + 1) * width + x0 + 1]
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }
    func height(at p: SIMD2<Float>) -> Float {
        let g = (p - origin) / step
        let x = Int(max(0, min(Float(width - 1), g.x.rounded()))), y = Int(max(0, min(Float(height - 1), g.y.rounded())))
        return values[y * width + x]
    }
}
