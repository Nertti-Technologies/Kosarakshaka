import Foundation
import Testing
import simd
@testable import Kosarakshaka

/// T-018: the flow follows the channel, and a narrower channel runs faster.
@Suite("River flow") struct RiverFlowTests {
    @Test func flowFollowsTheChannel() {
        var g = RiverGeometry(layout: BasinLayout(sources: [], lakeThreshold: 1))
        let pts: [SIMD2<Float>] = (0...20).map { SIMD2(Float($0) * 10, Float($0) * 5) }
        g.rivers = [RiverGeometry.River(points: pts, halfWidth: 3, kind: .clear, discharge: 10)]
        let dir = simd_normalize(SIMD2<Float>(10, 5))
        for f in g.flowSamples() {
            let angle = acos(min(1, simd_dot(f.tangent, dir))) * 180 / .pi
            #expect(angle < 5)
        }
    }

    @Test func narrowerRunsFaster() {
        #expect(RiverGeometry.speed(discharge: 20, halfWidth: 2) > RiverGeometry.speed(discharge: 20, halfWidth: 5))
        #expect(RiverGeometry.speed(discharge: 50, halfWidth: 4) > RiverGeometry.speed(discharge: 1, halfWidth: 4))
        #expect((14...42).contains(RiverGeometry.speed(discharge: 1e6, halfWidth: 0.1)))
        #expect((14...42).contains(RiverGeometry.speed(discharge: 0, halfWidth: 9)))
    }
}
