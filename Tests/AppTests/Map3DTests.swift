import Foundation
import SwiftUI
import simd
import Testing
import KosaCore
@testable import Kosarakshaka

/// ADR-0003: the 3D map's camera, the waterfall's placement, and labels on the ground.
@Suite("3D map") struct Map3DTests {
    let size = CGSize(width: 1440, height: 900)

    @Test func theTargetIsDrawnAtTheCentreOfTheFreeArea() throws {
        let insets = EdgeInsets(top: 72, leading: 56, bottom: 80, trailing: 410)
        let cam = MapCamera(size: size, insets: insets)
        let p = try #require(cam.point(SIMD2(cam.target.x, cam.target.z), height: MapCamera.datum))
        #expect(abs(p.x - (56 + (1440 - 56 - 410) / 2)) < 1)
        #expect(abs(p.y - (72 + (900 - 72 - 80) / 2)) < 1)
    }

    @Test func groundUnderAPointProjectsBackToIt() throws {
        let cam = MapCamera(size: size, zoom: 3, pan: CGPoint(x: 120, y: -80), heading: 0.6, pitch: 0.7)
        for v in [CGPoint(x: 700, y: 500), CGPoint(x: 300, y: 650), CGPoint(x: 1100, y: 420)] {
            let g = try #require(cam.groundPoint(v))
            let back = try #require(cam.point(g, height: cam.target.y / MapCamera.verticalScale + MapCamera.datum))
            #expect(abs(back.x - v.x) < 0.5 && abs(back.y - v.y) < 0.5, "\(v) → \(g) → \(back)")
        }
    }

    @Test func zoomingTowardThePointerKeepsTheGroundUnderIt() throws {
        let cam = MapCamera(size: size, zoom: 2, heading: 0.3, pitch: 0.8)
        let pointer = CGPoint(x: 1000, y: 600)
        let before = try #require(cam.groundPoint(pointer))
        let z = cam.zoomed(by: 1.5, toward: pointer)
        var after = cam; after.zoom = z.zoom; after.pan = z.pan
        let now = try #require(after.groundPoint(pointer))
        #expect(z.zoom == 3)
        #expect(simd_length(now - before) < 0.5)
    }

    @Test func zoomAndTiltStayInRange() {
        let cam = MapCamera(size: size, zoom: 1)
        #expect(cam.zoomed(by: 0.1) == 1)
        #expect(MapCamera(size: size, zoom: 11).zoomed(by: 5) == MapCamera.maxZoom)
        #expect(MapCamera.pitchRange.lowerBound < 0.1, "down to eye level, for the waterfall")
    }

    @Test func aLabelBehindAHillIsHidden() {
        // A ridge 0.4 high across x = 700…740; the ground elsewhere at the datum.
        let w = 300, h = 200, step: Float = 8
        var v = [Float](repeating: MapCamera.datum, count: w * h)
        for y in 0..<h { for x in 0..<w { let sx = Float(x) * step; if sx >= 900 && sx <= 940 { v[y * w + x] = 0.7 } } }
        let grid = HeightGrid(origin: .zero, step: step, width: w, height: h, values: v)
        // Looking from the west (heading −π/2 puts the eye at smaller x), low down.
        let cam = MapCamera(size: size, zoom: 4, pan: CGPoint(x: 0, y: 0), heading: -.pi / 2, pitch: 0.15)
        let near = SIMD2<Float>(cam.target.x - 60, cam.target.z), beyond = SIMD2<Float>(1150, cam.target.z)
        #expect(cam.target.x < 900)
        #expect(cam.canSee(near, height: MapCamera.datum, heights: grid))
        #expect(!cam.canSee(beyond, height: MapCamera.datum, heights: grid), "behind the ridge")
    }

    @Test func theWaterfallIsOnTheLargestItemOnAStraightReach() throws {
        func src(_ id: String, _ gb: Double, _ kind: MapSource.Kind, single: Bool = false) -> MapSource {
            MapSource(id: id, name: id, bytes: Int64(gb * 1e9), kind: kind, single: single, category: "build_artifact",
                      path: "~/Library/Developer/Xcode/DerivedData/\(id)", tool: "Xcode", rejected: false, state: .idle)
        }
        let layout = BasinLayout(sources: [src("big-protected", 40, .protected, single: true), src("flowing", 20, .safe), src("small", 2, .safe)],
                                 lakeThreshold: 5_000_000_000)
        let geometry = RiverGeometry(layout: layout)
        let fall = try #require(Waterfall.place(layout: layout, geometry: geometry))
        #expect(fall.sourceId == "big-protected", "the single largest item, protected or not (owner's choice)")
        let river = geometry.rivers[fall.river]
        #expect(Waterfall.bend(river.points, at: fall.along) <= Waterfall.bend(river.points, at: Waterfall.leafAlong) + 1e-5)
        #expect(fall.poolRadius > river.halfWidth && fall.drop > 0.1)
        #expect(simd_dot(fall.poolCentre - fall.lip, fall.dir) > 0, "the pool is downstream of the lip")
    }
}
