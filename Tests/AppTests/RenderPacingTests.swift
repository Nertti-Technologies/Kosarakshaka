import Foundation
import Testing
@testable import Kosarakshaka

/// The frame policy (ADR-0001 §4.5), one row per state.
@Suite("Render pacing") struct RenderPacingTests {
    func decide(_ change: (inout PacingInputs) -> Void) -> Pacing {
        var i = PacingInputs(); change(&i); return RenderPacing.decide(i)
    }

    @Test func occludedIsPausedWhateverElseIsTrue() {
        #expect(decide { $0.occluded = true; $0.animating = true; $0.interacting = true }.decision == .paused)
    }
    @Test func reduceMotionAndHeatAreStill() {
        #expect(decide { $0.reduceMotion = true; $0.animating = true } == Pacing(decision: .staticFrame, detailLevel: 2))
        #expect(decide { $0.thermal = .serious } .decision == .staticFrame)
        #expect(decide { $0.thermal = .critical; $0.interacting = true }.decision == .staticFrame)
    }
    @Test func interactionAndDataAnimationRunAtSixty() {
        #expect(decide { $0.interacting = true } == Pacing(decision: .fps(60), detailLevel: 0))
        // A data animation is never cut short by the idle time-out.
        #expect(decide { $0.animating = true; $0.secondsSinceActivity = 300 } == Pacing(decision: .fps(60), detailLevel: 0))
    }
    @Test func lowPowerAndWarmthLowerRateAndDetail() {
        let low = decide { $0.lowPower = true }
        #expect(low.decision == .fps(15)); #expect(low.detailLevel >= 1)
        #expect(decide { $0.thermal = .fair } == Pacing(decision: .fps(15), detailLevel: 1))
        #expect(decide { $0.lowPower = true; $0.animating = true } == Pacing(decision: .fps(30), detailLevel: 1))
    }
    @Test func idleGoesCalmAfterThirtySeconds() {
        #expect(decide { $0.secondsSinceActivity = 5 }.decision == .fps(30))
        #expect(decide { $0.secondsSinceActivity = RenderPacing.idleAfter + 1 }.decision == .fps(15))
    }
}
