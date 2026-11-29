import Foundation
import KosaCore

/// Measures free space again after a cleanup, once macOS has had time to
/// return the space (T-014). The system scheduler decides exactly when (about
/// every 15 minutes, later on battery), so "after 45 minutes" is a target.
///
/// COUPLED (no visible seam, migration 0009): the background agent also
/// completes these re-measures from Monitor.tick when the app is closed. Both
/// write through the same database; the rows' UNIQUE key and status guard mean
/// whichever measures first wins and the other writes nothing.
@MainActor
final class SettleScheduler {
    private let scheduler = NSBackgroundActivityScheduler(identifier: "app.kosarakshaka.remeasure")
    private let services: Services
    /// Called on the main actor after a pass that wrote something.
    var onChange: (() -> Void)?

    init(services: Services) {
        self.services = services
        scheduler.repeats = true
        scheduler.interval = 15 * 60
        scheduler.qualityOfService = .utility
    }

    func start() {
        let s = services
        scheduler.schedule { [weak self] done in
            Task {
                let n = await Cleanup.remeasureDue(s)
                if n > 0 { await MainActor.run { self?.onChange?() } }
                done(.finished)
            }
        }
        // Once now as well: a run that settled while the app was closed shows at once.
        Task { if await Cleanup.remeasureDue(s) > 0 { onChange?() } }
    }

    func stop() { scheduler.invalidate() }
}
