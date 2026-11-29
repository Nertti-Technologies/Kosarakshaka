import Foundation
import Testing
@testable import Kosarakshaka

/// T-024 and T-077: the map's data animations, and the timing the words and
/// the report share with them.
@Suite("Data animation") struct DataAnimationTests {
    @Test func durationGrowsWithSizeWithinBounds() {
        #expect(DataAnimation.duration(gb: 0.1) == 0.8)
        #expect(DataAnimation.duration(gb: 1) == 0.8)
        #expect(abs(DataAnimation.duration(gb: 10) - 1.4) < 1e-9)
        #expect(abs(DataAnimation.duration(gb: 100) - 2.0) < 1e-9)
        #expect(abs(DataAnimation.duration(gb: 1000) - 2.6) < 1e-9)
        #expect(DataAnimation.duration(gb: 1e9) == 4.0)
        #expect(DataAnimation.duration(gb: 0) == 0.8)
    }

    @Test func curvesStartAtZeroAndArrive() {
        for c in [DataAnimation.Curve.easeInOut, .easeOut, .spring] {
            #expect(DataAnimation.progress(c, 0, 2) == 0)
            #expect(DataAnimation.progress(c, 2, 2) == 1)
            var last = 0.0
            for i in 0...20 { let v = DataAnimation.progress(c, Double(i) / 10, 2); #expect(v >= last - 1e-12); last = v }
        }
        #expect(DataAnimation.progress(.spring, 1.95, 2) > 0.97)
    }

    @Test func simultaneousChangesAreStaggeredLargestFirst() {
        var a = DataAnimator()
        a.set([("small", 0, 1_000_000_000, .easeInOut), ("big", 0, 50_000_000_000, .easeInOut)], now: 0)
        a.set([("small", 1, 1_000_000_000, .easeInOut), ("big", 1, 50_000_000_000, .easeInOut)], now: 10)
        #expect(a.tracks["big"]?.start == 10)
        #expect(a.tracks["small"]?.start == 10 + DataAnimation.stagger)
        #expect(a.isAnimating(now: 10.5))
        #expect(a.value("big", now: 100) == 1)
        #expect(!a.isAnimating(now: 100))
    }

    @Test func aFeatureSeenFirstDoesNotAnimate() {
        var a = DataAnimator()
        a.set([("x", 1, 5_000_000_000, .easeInOut)], now: 0)
        #expect(a.value("x", now: 0) == 1)
        #expect(!a.isAnimating(now: 0.1))
    }

    @Test func theReadingGuardHoldsThenReleases() {
        var a = DataAnimator()
        a.set([("x", 0, 5_000_000_000, .easeInOut)], now: 0)
        a.set([("x", 1, 5_000_000_000, .easeInOut)], now: 1, hold: true)
        #expect(a.value("x", now: 5) == 0, "held while the owner reads")
        #expect(!a.isAnimating(now: 5))
        a.release(now: 6)
        #expect(a.isAnimating(now: 6.2))
        #expect(a.value("x", now: 20) == 1)
    }

    @Test func reduceMotionJumps() {
        var a = DataAnimator()
        a.set([("x", 0, 5_000_000_000, .easeInOut)], now: 0)
        a.set([("x", 1, 5_000_000_000, .easeInOut)], now: 1, instant: true)
        #expect(a.value("x", now: 1) == 1)
        #expect(!a.isAnimating(now: 1))
    }

    /// C1: the words use the map's timing; C2: the report waits for the slowest part.
    @Test func wordsAndReportShareTheMapTiming() {
        let t = DataAnimation.timing(front: 20_000_000_000, order: 2)
        #expect(t.response == DataAnimation.duration(bytes: 20_000_000_000))
        #expect(t.delay == 2 * DataAnimation.stagger)
        #expect(MotionToken.data(t).spring.duration == t.response)
        let settle = DataAnimation.settleDuration(frontBytes: [1_000_000_000, 20_000_000_000], freed: 21_000_000_000)
        #expect(settle >= DataAnimation.duration(bytes: 20_000_000_000))
        #expect(settle >= DataAnimation.stagger + DataAnimation.duration(bytes: 1_000_000_000))
    }
}
