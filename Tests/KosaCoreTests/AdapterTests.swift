import Foundation
import Testing
@testable import KosaCore

@Suite("Adapters") struct AdapterTests {
    let runner = ProcessRunner(home: NSTemporaryDirectory())

    @Test func success() async throws {
        let r = try await runner.run(["/bin/echo", "hello"], timeout: 5)
        #expect(r.stdout == "hello\n")
    }
    @Test func timeoutKillsTheProcess() async throws {
        let start = Date()
        await #expect(throws: ProcessError.self) { _ = try await runner.run(["/bin/sleep", "10"], timeout: 0.5) }
        #expect(Date().timeIntervalSince(start) < 5)
    }
    @Test func rejectionIsNormalised() async throws {
        do { _ = try await runner.run(["/bin/sh", "-c", "echo boom >&2; exit 3"], timeout: 5); Issue.record("expected failure") }
        catch let e as ProcessError { #expect(e.code == .exitNonZero); #expect(e.exitCode == 3); #expect(e.message.contains("boom")) }
        do { _ = try await runner.run(["definitely-not-a-tool-kosa"], timeout: 5); Issue.record("expected not found") }
        catch let e as ProcessError { #expect(e.code == .notFound) }
    }
    @Test func noShellInterpretation() async throws {
        let r = try await runner.run(["/bin/echo", "$(whoami); rm -rf /"], timeout: 5)
        #expect(r.stdout == "$(whoami); rm -rf /\n")
    }
    @Test func readOnlyRetriesOnce() async throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-retry-" + ID.make())
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let counter = dir + "/n"
        // Fails the first time, succeeds the second.
        let script = "if [ -f \(counter) ]; then echo ok; else touch \(counter); exit 1; fi"
        let r = try await runner.runReadOnly(["/bin/sh", "-c", script], timeout: 5)
        #expect(r.stdout == "ok\n")
    }
    @Test func environmentIsScrubbed() async throws {
        setenv("KOSA_SECRET_TEST", "leak", 1)
        let r = try await runner.run(["/usr/bin/env"], timeout: 5)
        #expect(!r.stdout.contains("KOSA_SECRET_TEST"))
    }
    @Test func dockerSizeParsing() {
        #expect(RealTools.parseSize("11.8GB") == 11_800_000_000)
        #expect(RealTools.parseSize("512MB (40%)") == 512_000_000)
        #expect(RealTools.parseSize("") == 0)
    }
    @Test func fakeToolFailuresAreScripted() async throws {
        let w = try World(); defer { w.destroy() }
        await #expect(throws: ProcessError.self) { try await w.s.tools.run(["docker", "builder", "prune", "-f"], target: "tool://docker/builder-cache") }
        await #expect(throws: ProcessError.self) { try await w.s.tools.run(["go", "clean", "-cache"], target: w.home) }
    }
    @Test func gitAdapterReadsRealRepositories() async throws {
        let w = try World(); defer { w.destroy() }
        let list = try await w.s.git.worktrees(w.path("Code/kosa"))
        #expect(list.count == 5)
        #expect(list.contains { $0.detached })
        #expect(await w.s.git.revParse(w.path("Code/kosa"), "origin/main") != nil)
        #expect(await w.s.git.revParse(w.path("Code/kosa"), "origin/nope") == nil)
    }
    @Test func authenticatorRefusalStopsDestructiveWork() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.authAllowed = false }
        await #expect(throws: KosaError.self) { try await w.s.authenticator.confirm(reason: "test") }
    }
}

@Suite("Monitor", .serialized) struct MonitorTests {
    @Test func slotsAreStableAndDeduplicated() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.intervalMinutes = 60; try Monitor.save(w.db, m)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(Monitor.slotKey(intervalMinutes: 60, now: now) == Monitor.slotKey(intervalMinutes: 60, now: now.addingTimeInterval(59)))
        let first = await Monitor.tick(w.s, now: now)
        if case .succeeded = first {} else { Issue.record("expected success, got \(first)") }
        #expect(await Monitor.tick(w.s, now: now.addingTimeInterval(30)) == .duplicate)
        // Read-only: the monitor never creates a cleanup run.
        #expect(try w.db.one("SELECT COUNT(*) AS n FROM cleanup_runs")?.intValue("n") == 0)
    }
    @Test func quietHoursWrapMidnight() {
        let m = MonitorSettings(enabled: true, intervalMinutes: 60, lowSpaceBytes: 1, quietStart: "22:00", quietEnd: "07:00", tzName: "UTC", armed: true)
        let f = ISO8601DateFormatter()
        #expect(Monitor.inQuietHours(m, now: f.date(from: "2026-10-07T23:30:00Z")!, zone: .gmt))
        #expect(Monitor.inQuietHours(m, now: f.date(from: "2026-10-07T06:59:00Z")!, zone: .gmt))
        #expect(!Monitor.inQuietHours(m, now: f.date(from: "2026-10-07T12:00:00Z")!, zone: .gmt))
    }
    @Test func notifiesOncePerCrossingWithHysteresis() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.intervalMinutes = 60; m.lowSpaceBytes = 100_000_000_000
        m.quietStart = "00:00"; m.quietEnd = "00:00"; m.tzName = "UTC"; try Monitor.save(w.db, m)   // sandbox free is 61.2 GB: below the threshold
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(await Monitor.tick(w.s, now: t0) == .succeeded(notified: true))
        #expect(await Monitor.tick(w.s, now: t0.addingTimeInterval(3600)) == .succeeded(notified: false))
        #expect(try SandboxStore(home: w.home).read().notifications.count == 1)
    }
    @Test func skipsWhileTheOwnersScanRuns() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; try Monitor.save(w.db, m)
        _ = try Scanner.create(w.s, categories: [.packageCache], projectRoots: [], idempotencyKey: ID.key())   // queued, not run
        #expect(await Monitor.tick(w.s) == .skipped)
    }
    @Test func failuresRetryWithBackoffThenFail() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.intervalMinutes = 60; try Monitor.save(w.db, m)
        try FileManager.default.removeItem(atPath: w.path(".kosa-sandbox.json"))   // the volume can no longer be read
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(await Monitor.tick(w.s, now: t0) == .retrying)
        #expect(await Monitor.tick(w.s, now: t0.addingTimeInterval(30)) == .duplicate)            // not due yet
        #expect(await Monitor.tick(w.s, now: t0.addingTimeInterval(61)) == .retrying)
        #expect(await Monitor.tick(w.s, now: t0.addingTimeInterval(61 + 241)) == .retrying)
        #expect(await Monitor.tick(w.s, now: t0.addingTimeInterval(61 + 241 + 961)) == .failed)
        #expect(try Monitor.recentRuns(w.db).first?.status == "failed")
    }
    @Test func settingsAreValidated() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        var m = try Monitor.settings(w.db)
        m.intervalMinutes = 5; #expect(throws: KosaError.self) { try Monitor.save(w.db, m) }
        m.intervalMinutes = 60; m.quietStart = "25:00"; #expect(throws: KosaError.self) { try Monitor.save(w.db, m) }
        m.quietStart = "22:00"; m.tzName = "Mars/Base"; #expect(throws: KosaError.self) { try Monitor.save(w.db, m) }
    }
}

@Suite("Optimise", .serialized) struct OptimizeTests {
    @Test func onlyOwnNonAppleAgentsCanBeToggledAndChangesAreReversible() async throws {
        let w = try World(); defer { w.destroy() }
        _ = try await Optimize.auditStartupItems(w.s)
        let items = try Optimize.latestStartupItems(w.db)
        let sync = try #require(items.first { $0.label == "com.example.sync-agent" })
        let daemon = try #require(items.first { $0.domain == "daemon" })
        let apple = try #require(items.first { $0.label.hasPrefix("com.apple.") })
        #expect(sync.actionable); #expect(!daemon.actionable); #expect(!apple.actionable)
        await #expect(throws: KosaError.self) { try await Optimize.toggle(w.s, itemId: daemon.id, disable: true, idempotencyKey: ID.key()) }
        let key = ID.key()
        let c1 = try await Optimize.toggle(w.s, itemId: sync.id, disable: true, idempotencyKey: key)
        #expect(try await Optimize.toggle(w.s, itemId: sync.id, disable: true, idempotencyKey: key) == c1)   // same submission
        #expect(try await w.s.launchd.isDisabled("com.example.sync-agent"))
        try await Optimize.toggle(w.s, itemId: sync.id, disable: false, idempotencyKey: ID.key())
        #expect(try await !w.s.launchd.isDisabled("com.example.sync-agent"))
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE optimization_changes SET outcome = 'failed'") }
    }
    @Test func exclusionsApplyAndRevert() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        let r = try await Optimize.setExclusions(w.s, targetIds: [derived.id], exclude: true, idempotencyKey: ID.key())
        #expect(r.first?.outcome == "applied")
        #expect(FileManager.default.fileExists(atPath: derived.canonicalPath + "/.metadata_never_index"))
        #expect(try Optimize.excludedPaths(w.db).contains(derived.canonicalPath))
        _ = try await Optimize.setExclusions(w.s, targetIds: [derived.id], exclude: false, idempotencyKey: ID.key())
        #expect(!FileManager.default.fileExists(atPath: derived.canonicalPath + "/.metadata_never_index"))
        #expect(try !Optimize.excludedPaths(w.db).contains(derived.canonicalPath))
        // Protected locations can never be excluded through this path.
        let ollama = try w.target(scanId, endingWith: ".ollama/models")
        await #expect(throws: KosaError.self) { _ = try await Optimize.setExclusions(w.s, targetIds: [ollama.id], exclude: true, idempotencyKey: ID.key()) }
    }

    @Test func accessProbeOpensWithoutReading() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-access-" + ID.make())
        let locked = dir + "/locked", file = dir + "/file"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        chmod(locked, 0o000)
        defer { chmod(locked, 0o755); try? FileManager.default.removeItem(atPath: dir) }
        let r = RealAccessProbe().probe([dir, file, locked, dir + "/missing"])
        #expect(r.map(\.state) == [.readable, .readable, .notPermitted, .missing])
        #expect(r.map(\.path) == [dir, file, locked, dir + "/missing"])
    }
    @Test func accessCheckProbesEachLocationOnce() throws {
        final class Spy: AccessProbe, @unchecked Sendable {
            var calls: [[String]] = []
            func probe(_ paths: [String]) -> [AccessResult] { calls.append(paths); return paths.map { AccessResult(path: $0, state: .readable) } }
        }
        let w = try World(); defer { w.destroy() }
        let spy = Spy()
        let s = Services(config: w.s.config, db: w.s.db, volumes: w.s.volumes, tools: w.s.tools, launchd: w.s.launchd, backups: w.s.backups, notifier: w.s.notifier,
                         authenticator: w.s.authenticator, access: spy, snapshots: w.s.snapshots, git: w.s.git, runner: w.s.runner, log: w.s.log)
        _ = Access.check(s, projectRoots: ["~/Code", "~/Code"])
        #expect(spy.calls.count == 1)
        #expect(Set(spy.calls[0]).count == spy.calls[0].count)
    }

    /// After boot this process never downloads an iCloud-only file by reading it.
    @Test func bootStopsDatalessFilesMaterialising() throws {
        let w = try World(); defer { w.destroy() }
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }

    /// Real hard links and APFS clones in a temp folder (allocated sizes).
    @Test func hardLinksAndClonesAreCountedOnce() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-links-" + ID.make())
        let target = dir + "/target", outside = dir + "/outside"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var bytes = [UInt8](repeating: 0, count: 2_000_000); for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31) }
        FileManager.default.createFile(atPath: target + "/a", contents: Data(bytes))
        let one = PathSafety.measure(target, mode: .allocated).bytes
        // 1. A hard link inside the target: counted once.
        #expect(link(target + "/a", target + "/a-link") == 0)
        let inside = PathSafety.measure(target, mode: .allocated)
        #expect(inside.bytes == one); #expect(inside.lowBytes == one); #expect(inside.hardlinkBytes == one)
        // 2. A third link outside: removing the target would not free the file.
        #expect(link(target + "/a", outside + "/a-elsewhere") == 0)
        let shared = PathSafety.measure(target, mode: .allocated)
        #expect(shared.bytes == one); #expect(shared.lowBytes == 0)
        // 3. An APFS clone: its blocks are shared, so almost nothing is private.
        let clones = dir + "/clones"; try FileManager.default.createDirectory(atPath: clones, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/original", contents: Data(bytes))
        #expect(clonefile(dir + "/original", clones + "/copy", 0) == 0)
        let c = PathSafety.measure(clones, mode: .allocated, privateSize: { PathSafety.privateSize($0) })
        #expect(c.bytes > 0)
        #expect((c.privateBytes ?? .max) < c.bytes / 10, "a fresh clone shares its blocks: \(String(describing: c.privateBytes)) of \(c.bytes)")
        // Without the measurement, clone sharing is unknown rather than zero.
        #expect(PathSafety.measure(clones, mode: .allocated).privateBytes == nil)
    }
    /// One ledger per scan: a file reached by two targets is counted by the first only.
    @Test func ledgerCountsAFileOnceAcrossTargets() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-ledger-" + ID.make())
        try FileManager.default.createDirectory(atPath: dir + "/x", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dir + "/y", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        FileManager.default.createFile(atPath: dir + "/x/f", contents: Data(count: 100_000))
        #expect(link(dir + "/x/f", dir + "/y/f") == 0)
        let ledger = PathSafety.InodeLedger()
        let x = PathSafety.measure(dir + "/x", mode: .apparent, ledger: ledger), y = PathSafety.measure(dir + "/y", mode: .apparent, ledger: ledger)
        #expect(x.bytes == 100_000); #expect(y.bytes == 0)
    }
}

/// T-011: local snapshots are listed, never deleted.
/// T-009: xcrun finds simctl only in an Xcode, not in the Command Line Tools.
@Suite("Developer directory") struct DeveloperDirectoryTests {
    let clt = "/Library/Developer/CommandLineTools"
    let xcodes: [(developer: String, version: String)] = [("/Applications/Xcode-beta.app/Contents/Developer", "27.1"), ("/Applications/Xcode.app/Contents/Developer", "27.0"), ("/Applications/Xcode-old.app/Contents/Developer", "26.4")]

    @Test func usesTheSelectionWhenItHasSimctl() {
        let x = "/Applications/Xcode.app/Contents/Developer"
        #expect(DeveloperDirectory.resolve(selected: x, installed: xcodes, hasSimctl: { $0 != clt }) == nil)
    }
    @Test func picksTheNewestXcodeWhenTheCommandLineToolsAreSelected() {
        #expect(DeveloperDirectory.resolve(selected: clt, installed: xcodes, hasSimctl: { $0 != clt }) == "/Applications/Xcode-beta.app/Contents/Developer")
        #expect(DeveloperDirectory.resolve(selected: nil, installed: xcodes, hasSimctl: { $0.contains("Xcode.app") }) == "/Applications/Xcode.app/Contents/Developer", "only one has simctl")
    }
    @Test func nothingWithoutAnXcode() {
        #expect(DeveloperDirectory.resolve(selected: clt, installed: [], hasSimctl: { $0 != clt }) == nil)
    }
}

/// T-009: tool listings as macOS 27.0.1 printed them on the owner's Mac.
@Suite("Tool listings") struct ToolListingTests {
    @Test func simulatorRuntimesKeepTheNewestTheUsedAndTheUndeletable() {
        func image(_ id: String, _ platform: String, _ runtime: String, _ version: String, _ size: Int64, deletable: Bool = true) -> String {
            #"""
            "\#(id)": {"build": "24A434", "deletable": \#(deletable), "identifier": "\#(id)", "kind": "Disk Image", "lastUsedAt": "2026-09-17T19:08:05Z",
            "platformIdentifier": "\#(platform)", "runtimeIdentifier": "\#(runtime)", "sizeBytes": \#(size), "state": "Ready", "version": "\#(version)"}
            """#
        }
        let ios = "com.apple.platform.iphonesimulator"
        let a = "AAAAAAAA-0000-0000-0000-000000000001", b = "BBBBBBBB-0000-0000-0000-000000000002", c = "CCCCCCCC-0000-0000-0000-000000000003", d = "DDDDDDDD-0000-0000-0000-000000000004"
        let runtimes = "{" + [image(a, ios, "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "27.0", 8_067_000_161),
                              image(b, ios, "com.apple.CoreSimulator.SimRuntime.iOS-26-5", "26.5", 7_000_000_000),
                              image(c, ios, "com.apple.CoreSimulator.SimRuntime.iOS-26-0", "26.0", 6_000_000_000),
                              image(d, ios, "com.apple.CoreSimulator.SimRuntime.iOS-25-0", "25.0", 5_000_000_000, deletable: false)].joined(separator: ",") + "}"
        let devices = #"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [{"udid": "X", "name": "iPhone"}], "com.apple.CoreSimulator.SimRuntime.iOS-26-5": []}}"#
        let items = Dictionary(uniqueKeysWithValues: RealTools.parseSimctlRuntimes(runtimes, devices: devices).map { ($0.name, $0) })
        #expect(items.count == 4)
        #expect(items[a]?.keep == "newest_kept")
        #expect(items[b]?.keep == nil && items[b]?.bytes == 7_000_000_000 && items[b]?.note == "iOS 26.5 (24A434)", "offered")
        #expect(items[c]?.keep == "in_use")
        #expect(items[d]?.keep == "not_deletable")
        #expect(RealTools.parseSimctlRuntimes("not json", devices: devices).isEmpty)
        #expect(Rules.itemAllowed(b, pattern: Rules.v1.first { $0.key == "xcode.simulator-runtime" }!.itemPattern!), "the UUID passes the item pattern")
    }

    @Test func ollamaCloudModelsHaveNoLocalSize() {
        let out = "NAME                       ID              SIZE    MODIFIED    \ndeepseek-v4-flash:cloud    d3f1c8744721    -       8 weeks ago    \nllama3:8b    365c0bd3c000    4.7 GB    3 days ago\n"
        let items = RealTools.parseOllamaList(out)
        #expect(items.map(\.name) == ["llama3:8b"], "the cloud model occupies nothing here")
    }

    @Test func nugetLocalsAsPrinted() {
        let out = "http-cache: /Users/x/.local/share/NuGet/http-cache\nglobal-packages: /Users/x/.nuget/packages/\ntemp: /var/folders/9b/T/NuGetScratch\nplugins-cache: /Users/x/.local/share/NuGet/plugin-cache\n"
        #expect(RealTools.parseNugetLocals(out).map(\.name) == ["http-cache", "global-packages", "temp", "plugins-cache"])
    }
}

@Suite("Snapshots") struct SnapshotTests {
    @Test func parsesTimeMachineForeignAndGarbage() {
        #expect(RealSnapshots.parse("").isEmpty)
        #expect(RealSnapshots.parse("Snapshots for disk /:\n").isEmpty)
        let two = RealSnapshots.parse("Snapshots for disk /:\ncom.apple.TimeMachine.2026-10-10-221530.local\ncom.apple.TimeMachine.2026-10-11-091002.local\n")
        #expect(two.count == 2)
        #expect(two.allSatisfy { $0.creator == .timeMachine && $0.date != nil && $0.bytes == nil })
        let mixed = RealSnapshots.parse("Snapshots for disk /:\ncom.apple.os.update-6E1F0A2B\nthis is not a snapshot\n???\n\ncom.example.backup.2026.local\n")
        #expect(mixed.map(\.name) == ["com.apple.os.update-6E1F0A2B", "com.example.backup.2026.local"])
        #expect(mixed.allSatisfy { if case .other = $0.creator { return true }; return false })
    }

    @Test func aScanRecordsTheSnapshotsItSaw() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let snaps = try #require(try KosaCore.Scanner.snapshots(w.db, scanId: scanId))
        #expect(snaps.count == 2)
        #expect(snaps.allSatisfy { $0.creator == .timeMachine })
    }

    @Test func aFailedListingIsUnknownNotNone() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.snapshotFailure = "timeout" }
        let scanId = try await w.scan()
        #expect(try KosaCore.Scanner.snapshots(w.db, scanId: scanId) == nil)
        try SandboxStore(home: w.home).update { $0.snapshotFailure = nil; $0.snapshots = [] }
        let again = try await w.scan()
        #expect(try KosaCore.Scanner.snapshots(w.db, scanId: again) == [])
    }

    @Test func noSnapshotCommandIsEverAllowed() {
        for argv in [["/usr/bin/tmutil", "deletelocalsnapshots", "/"], ["tmutil", "deletelocalsnapshots", "2026-10-10-221530"], ["tmutil", "thinlocalsnapshots", "/", "999999999999", "4"]] {
            #expect(!Rules.isAllowListed(argv, in: Rules.v1))
        }
        #expect(!Rules.v1.contains { $0.cleanupArgv?.first?.hasSuffix("tmutil") == true })
    }
}

/// T-030: an item reaches the tool as exactly one argument, never through a shell.
@Suite("Runner arguments") struct RunnerArgumentTests {
    @Test func anItemWithShellCharactersIsOneArgument() async throws {
        let r = ProcessRunner(home: NSTemporaryDirectory())
        let out = try await r.run(["/bin/echo", "a;b $(c) `d`"], timeout: 5).stdout
        #expect(out == "a;b $(c) `d`\n")
    }
}

/// T-039: the real probe sees a file this process holds open, and lets go.
@Suite("In-use probe") struct InUseProbeTests {
    @Test func seesAnOpenFileAndItsRelease() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-inuse-" + ID.make())
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = (dir as NSString).appendingPathComponent("held.bin")
        FileManager.default.createFile(atPath: file, contents: Data(count: 10))
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        let held = RealInUseProbe().holders(of: dir, tool: "test")
        if case .inUse(let pids, _) = held { #expect(pids.contains(getpid())) }
        else { #expect(held == .unknown, "never .free while held: \(held)") }
        try handle.close()
        let after = RealInUseProbe().holders(of: dir, tool: "test")
        if case .inUse(let pids, _) = after { #expect(!pids.contains(getpid())) }
    }
}

/// T-065: the read-only tool's JSON, and the tool itself against a sandbox.
@Suite("kosa tool") struct CLITests {
    @Test func reportsAreStableAndReadOnly() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let t = try CLIReport.targets(w.db)
        #expect(t.scan?.id == scanId)
        #expect(t.targets.count == (try Scanner.targets(w.db, scanId: scanId)).count)
        #expect(t.targets.allSatisfy { $0.id.hasPrefix(($0.ruleKey ?? "unknown") + ":") })
        #expect(try CLIReport.targets(w.db, tier: .protected).targets.allSatisfy { $0.tier == "protected" })
        let json = CLIReport.json(t)
        #expect(json.contains("\"certain_bytes\""))
        #expect(try JSONSerialization.jsonObject(with: Data(json.utf8)) is [String: Any])
        // A read-only handle cannot write.
        let ro = try Database(readOnlyPath: w.s.config.databasePath)
        #expect(throws: DatabaseError.self) { try ro.run("UPDATE settings SET tz_name = 'UTC'") }
    }

    @Test func theBuiltToolAnswersAndRefusesToWrite() async throws {
        let products = URL(fileURLWithPath: Bundle(for: BundleProbe.self).bundlePath).deletingLastPathComponent()
        let tool = products.appendingPathComponent("Kosarakshaka.app/Contents/Helpers/kosa").path
        try #require(FileManager.default.isExecutableFile(atPath: tool), "built with the app: \(tool)")
        let w = try World(); defer { w.destroy() }
        _ = try await w.scan()
        func run(_ args: [String]) throws -> (Int32, String) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
            p.environment = ["KOSA_SANDBOX_ROOT": w.root]
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let (code, out) = try run(["targets", "--json"])
        #expect(code == 0)
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        #expect((obj["targets"] as? [Any])?.isEmpty == false)
        #expect(obj["schema"] as? Int == 1)
        #expect(try run(["status", "--json"]).0 == 0)
        #expect(try run(["report", "no-such-run"]).0 == 65)
        #expect(try run(["clean"]).0 == 64, "there is no command that changes anything")
        #expect(try run([]).0 == 64)
    }
}

private final class BundleProbe {}

