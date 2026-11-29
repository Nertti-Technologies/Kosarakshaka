import Foundation
import KosaCore

/// What runs the app's repeating background work. The system scheduler in
/// use; tests inject one that fires at once.
@MainActor protocol BackgroundScheduling: AnyObject {
    func schedule(every interval: TimeInterval, _ work: @escaping @Sendable (_ shouldDefer: @escaping @Sendable () -> Bool, _ done: @escaping @Sendable () -> Void) -> Void)
    func invalidate()
}

/// NSBackgroundActivityScheduler: the system picks the moment (later on
/// battery or when hot) and may ask the work to stop early.
@MainActor final class SystemScheduler: BackgroundScheduling {
    private let scheduler: NSBackgroundActivityScheduler
    init(identifier: String) { scheduler = NSBackgroundActivityScheduler(identifier: identifier) }
    func schedule(every interval: TimeInterval, _ work: @escaping @Sendable (@escaping @Sendable () -> Bool, @escaping @Sendable () -> Void) -> Void) {
        scheduler.invalidate()
        scheduler.repeats = true
        scheduler.interval = interval
        scheduler.qualityOfService = .utility
        let s = UncheckedBox(scheduler)
        scheduler.schedule { completion in
            work({ s.value.shouldDefer }, { completion(.finished) })
        }
    }
    func invalidate() { scheduler.invalidate() }
}

/// The monitor's scan while the app is running (D-2 c, T-045): at the
/// owner's interval, Monitor.tick measures free space, runs a read-only scan
/// and may notify. While the app is closed the agent does only the
/// free-space check (Monitor.tickLowSpaceOnly), which needs no Full Disk Access.
@MainActor final class BackgroundWork {
    private let scheduler: BackgroundScheduling
    private let services: Services
    private let launchedAt: Date
    private let now: @Sendable () -> Date
    var onChange: (() -> Void)?

    init(services: Services, scheduler: BackgroundScheduling? = nil, launchedAt: Date = Date(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.services = services
        self.scheduler = scheduler ?? SystemScheduler(identifier: "app.kosarakshaka.monitor.scan")
        self.launchedAt = launchedAt
        self.now = now
    }

    /// Whether a scheduled scan may run now. Never before the owner has
    /// finished the welcome window, and never in the first minutes after
    /// launch: the system scheduler can fire at once, and on the owner's Mac
    /// it scanned within a second of the first launch, before monitoring
    /// could be switched off (T-009). The wait is the interval, at most 15
    /// minutes, so an hourly monitor still scans during a long session.
    nonisolated static func mayScan(onboarded: Bool, now: Date, launchedAt: Date, interval: TimeInterval) -> Bool {
        onboarded && now.timeIntervalSince(launchedAt) >= min(interval, 15 * 60)
    }

    /// (Re)starts at the monitor's interval; stops when monitoring is off.
    func update(_ m: MonitorSettings) {
        guard m.enabled else { scheduler.invalidate(); return }
        let s = services, launchedAt = launchedAt, now = now, interval = TimeInterval(m.intervalMinutes * 60)
        scheduler.schedule(every: interval) { [weak self] shouldDefer, done in
            Task {
                // Always completes; if the system asks to defer before work begins, it waits.
                if !shouldDefer(), Self.mayScan(onboarded: Onboarding.done(s.db), now: now(), launchedAt: launchedAt, interval: interval) {
                    _ = await Monitor.tick(s)
                }
                await MainActor.run { self?.onChange?() }
                done()
            }
        }
    }
}
