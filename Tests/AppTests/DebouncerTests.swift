import Foundation
import Testing
@testable import Kosarakshaka
import KosaCore

/// T-087: a run of stepper clicks writes the setting once.
@MainActor @Suite("Debouncer") struct DebouncerTests {
    @Test func aRunOfChangesDeliversOnceWithTheLastValue() async throws {
        var delivered: [Double] = []
        let d = Debouncer<Double>(delay: .milliseconds(100)) { delivered.append($0) }
        for v in [1.0, 2, 3, 4, 5] { d.send(v); try await Task.sleep(for: .milliseconds(10)) }
        #expect(delivered.isEmpty)
        #expect(d.pending == 5)
        try await Task.sleep(for: .milliseconds(300))
        #expect(delivered == [5])
        #expect(d.pending == nil)
    }

    @Test func flushDeliversAtOnceAndOnlyOnce() async throws {
        var delivered: [Double] = []
        let d = Debouncer<Double>(delay: .milliseconds(100)) { delivered.append($0) }
        d.send(7); d.flush()
        #expect(delivered == [7])
        try await Task.sleep(for: .milliseconds(250))
        #expect(delivered == [7])
        d.flush()
        #expect(delivered == [7], "nothing waiting, nothing delivered")
    }
}

/// T-045: the app's background scan runs through its scheduler (injected here).
@MainActor @Suite("Background work") struct BackgroundWorkTests {
    final class Immediate: BackgroundScheduling {
        var interval: TimeInterval = 0, invalidated = false
        func schedule(every interval: TimeInterval, _ work: @escaping @Sendable (@escaping @Sendable () -> Bool, @escaping @Sendable () -> Void) -> Void) {
            self.interval = interval
            work({ false }, {})
        }
        func invalidate() { invalidated = true }
    }

    @Test func runsTheMonitorsTickAtItsInterval() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-bg-" + ID.make())
        try SandboxBuilder.build(root: root, scale: 0.001)
        defer { SandboxBuilder.release(home: (root as NSString).appendingPathComponent("home")); try? FileManager.default.removeItem(atPath: root) }
        let s = try Services.boot(.sandbox(root: root))
        var m = try Monitor.settings(s.db); m.enabled = true; m.intervalMinutes = 360
        try Monitor.save(s.db, m)
        try Onboarding.markDone(s.db)
        let fake = Immediate()
        let work = BackgroundWork(services: s, scheduler: fake, launchedAt: Date().addingTimeInterval(-3600))
        work.update(m)
        #expect(fake.interval == 360 * 60)
        for _ in 0..<100 where (try Monitor.recentRuns(s.db)).isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try Monitor.recentRuns(s.db).count == 1)
        m.enabled = false
        work.update(m)
        #expect(fake.invalidated)
    }

    /// T-009: the system may fire at once; no scan at launch or before onboarding.
    @Test func noScanAtLaunchOrBeforeOnboarding() async throws {
        let launch = Date(timeIntervalSince1970: 1_000_000)
        #expect(!BackgroundWork.mayScan(onboarded: true, now: launch.addingTimeInterval(1), launchedAt: launch, interval: 3600), "at launch")
        #expect(!BackgroundWork.mayScan(onboarded: false, now: launch.addingTimeInterval(7200), launchedAt: launch, interval: 3600), "welcome not finished")
        #expect(BackgroundWork.mayScan(onboarded: true, now: launch.addingTimeInterval(15 * 60), launchedAt: launch, interval: 3600), "15 minutes in")
        #expect(BackgroundWork.mayScan(onboarded: true, now: launch.addingTimeInterval(600), launchedAt: launch, interval: 600), "a shorter interval")

        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-bg-" + ID.make())
        try SandboxBuilder.build(root: root, scale: 0.001)
        defer { SandboxBuilder.release(home: (root as NSString).appendingPathComponent("home")); try? FileManager.default.removeItem(atPath: root) }
        let s = try Services.boot(.sandbox(root: root))
        var m = try Monitor.settings(s.db); m.enabled = true
        try Monitor.save(s.db, m)
        try Onboarding.markDone(s.db)
        let work = BackgroundWork(services: s, scheduler: Immediate())
        work.update(m)
        try await Task.sleep(for: .seconds(1))
        #expect(try Monitor.recentRuns(s.db).isEmpty, "fired at launch, nothing ran")
    }
}

/// T-060: the intents answer from the sandbox's database.
@MainActor @Suite("Intent answers") struct IntentAnswerTests {
    @Test func largestCandidatesAndFreeSpace() async throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-intent-" + ID.make())
        try SandboxBuilder.build(root: root, scale: 0.001)
        defer { SandboxBuilder.release(home: (root as NSString).appendingPathComponent("home")); try? FileManager.default.removeItem(atPath: root) }
        let s = try Services.boot(.sandbox(root: root))
        #expect(try IntentAnswers.largest(s, count: 5).isEmpty, "nothing before a scan")
        let id = try KosaCore.Scanner.create(s, categories: TargetCategory.scannable, projectRoots: ["~/Code"], idempotencyKey: ID.key())
        await KosaCore.Scanner.run(s, scanId: id)
        let top = try IntentAnswers.largest(s, count: 3)
        #expect(top.count == 3)
        #expect(top.allSatisfy { $0.classification != .protected })
        #expect(top.map(\.sizeBytes) == top.map(\.sizeBytes).sorted(by: >))
        #expect(try await IntentAnswers.freeSpace(s).free > 0)
    }
}

