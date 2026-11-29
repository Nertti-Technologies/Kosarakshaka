import Foundation
import Observation
import Testing

/// T-072 item 3: does @Observable notify when a property is assigned an equal
/// value? The answer decides whether AppModel's assign-on-change guards (T-069,
/// T-070) are needed; this test records what this macOS does.
@Observable fileprivate final class Box { var n = 1 }

@Suite("Observation") struct ObservationTests {
    fileprivate func notifies(_ change: (Box) -> Void) -> Bool {
        let box = Box()
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = box.n } onChange: { flag.fired = true }
        change(box)
        return flag.fired
    }

    @Test func aDifferentValueNotifies() { #expect(notifies { $0.n = 2 }) }

    /// Recorded on macOS 27.0 (2026-10-11): an equal assignment does NOT notify.
    /// AppModel's assign-on-change guards stay anyway (ADR-0002, T-069/T-070):
    /// they hold for non-Equatable types and if this behaviour ever changes, and
    /// this test fails to say that it did.
    @Test func anEqualValueDoesNotNotify() { #expect(!notifies { $0.n = 1 }) }
}
