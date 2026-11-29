import Foundation
import Testing
@testable import KosaCore

@Suite("Path safety") struct PathSafetyTests {
    @Test func containmentIsComponentWise() {
        #expect(PathSafety.isWithin(root: "/a/b", "/a/b/c"))
        #expect(PathSafety.isWithin(root: "/a/b", "/a/b"))
        #expect(!PathSafety.isWithin(root: "/a/b", "/a/bc"))
        #expect(!PathSafety.isWithin(root: "/a/b", "/a/b/../c"))
        #expect(!PathSafety.isWithin(root: "/a/b", "/a"))
    }
    @Test func homeExpansionAndDisplay() {
        #expect(PathSafety.expandHome("~/Library/Caches", home: "/Users/x") == "/Users/x/Library/Caches")
        #expect(PathSafety.expandHome("~", home: "/Users/x") == "/Users/x")
        #expect(PathSafety.display("/Users/x/Code/a", home: "/Users/x") == "~/Code/a")
        #expect(PathSafety.display("/opt/y", home: "/Users/x") == "/opt/y")
    }
    @Test func revalidateDetectsMissingAndSwappedPaths() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        let dir = w.path("cache"); try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let real = try PathSafety.realpath(dir)
        #expect((try? PathSafety.revalidate(real, allowedRoot: w.home).get()) == true)
        try FileManager.default.removeItem(atPath: dir)
        if case .failure(let e) = PathSafety.revalidate(real, allowedRoot: w.home) { #expect(e.failure == .missing) } else { Issue.record("expected missing") }
        // Replaced by a link to somewhere else between scan and cleanup.
        try FileManager.default.createSymbolicLink(atPath: dir, withDestinationPath: "/tmp")
        if case .failure(let e) = PathSafety.revalidate(real, allowedRoot: w.home) { #expect(e.failure == .becameSymlink) } else { Issue.record("expected became_symlink") }
    }
    @Test func measureNeverFollowsLinks() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        let dir = w.path("m"); try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(count: 5000).write(to: URL(fileURLWithPath: dir + "/f"))
        try FileManager.default.createSymbolicLink(atPath: dir + "/out", withDestinationPath: "/usr")
        let m = PathSafety.measure(dir, mode: .apparent)
        #expect(m.bytes < 10_000)   // the link is counted as itself, not /usr
    }
    @Test func rootOutsideHomeIsRefused() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        try FileManager.default.createSymbolicLink(atPath: w.path("escape"), withDestinationPath: "/usr")
        if case .failure(let e) = PathSafety.resolveRoot("~/escape", home: w.home) { #expect(e.failure == .rootOutsideHome) } else { Issue.record("expected refusal") }
    }
}

@Suite("Worktree decision rule") struct WorktreeDecisionTests {
    @Test func onlyCleanMergedNonMainBranchIsRemovable() {
        let ok = WorktreeFacts(branch: "feat", ahead: 0, merged: true)
        #expect(Worktrees.decide(ok).verdict == "removable")
        let cases: [(WorktreeFacts, String)] = [
            (WorktreeFacts(isMain: true, branch: "main", ahead: 0, merged: true), "main_worktree"),
            (WorktreeFacts(branch: "f", dirty: 1, ahead: 0, merged: true), "dirty"),
            (WorktreeFacts(branch: "f", untracked: 2, ahead: 0, merged: true), "untracked"),
            (WorktreeFacts(branch: "f", ahead: 3, merged: false), "unpushed"),
            (WorktreeFacts(branch: "f", ahead: 3, merged: false, upstream: "origin/f"), "ahead"),
            (WorktreeFacts(branch: nil, detached: true, ahead: 0, merged: true), "detached"),
            (WorktreeFacts(branch: "f", locked: true, ahead: 0, merged: true), "locked"),
            (WorktreeFacts(branch: "f", ahead: nil, merged: nil), "unverifiable"),
            (WorktreeFacts(branch: "f", error: "timed out"), "unverifiable"),
            (WorktreeFacts(branch: "f", ahead: 0, merged: false), "not_merged"),
        ]
        for (facts, code) in cases {
            let d = Worktrees.decide(facts)
            #expect(d.verdict == "preserved", "\(code) must be preserved")
            #expect(d.reasons.map(\.code).contains(code), "expected reason \(code)")
        }
    }
}

@Suite("Cleanup state machine", .serialized) struct CleanupStateTests {
    @Test func transitions() {
        #expect(Cleanup.canTransition("draft", "confirmed"))
        #expect(Cleanup.canTransition("running", "partial"))
        #expect(!Cleanup.canTransition("draft", "running"))
        #expect(!Cleanup.canTransition("succeeded", "running"))
        #expect(!Cleanup.canTransition("expired", "confirmed"))
    }

    func drafted(_ w: World) async throws -> (scanId: String, runId: String, run: CleanupRun) {
        let scanId = try await w.scan()
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [try w.target(scanId, endingWith: "Library/Caches/Homebrew").id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        return (scanId, runId, try #require(try Cleanup.run(w.db, runId)))
    }

    @Test func confirmRequiresTheReviewedPlanAndIsIdempotent() async throws {
        let w = try World(); defer { w.destroy() }
        let (_, runId, run) = try await drafted(w)
        #expect(throws: KosaError("plan_changed", "The plan you confirmed is not the one on record. Review it again.")) { try Cleanup.confirm(w.s, runId: runId, planHash: "tampered") }
        #expect(try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash).status == "confirmed")
        #expect(try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash).status == "confirmed")   // repeated submit: no-op
    }

    @Test func staleDraftExpires() async throws {
        let w = try World(); defer { w.destroy() }
        let (_, runId, run) = try await drafted(w)
        #expect(throws: KosaError.self) { try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash, now: Date().addingTimeInterval(16 * 60)) }
        #expect(try Cleanup.run(w.db, runId)?.status == "expired")
    }

    @Test func oldScanCannotBeCleaned() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        try w.db.run("UPDATE cleanup_scans SET finished_at = ? WHERE id = ?", Stamp.iso(Date().addingTimeInterval(-25 * 3600)), scanId)
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [try w.target(scanId, endingWith: "Library/Caches/Homebrew").id], selected: true)
        #expect(throws: KosaError.self) { try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key()) }
    }

    @Test func draftIsIdempotentAndNeedsASelection() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        #expect(throws: KosaError.self) { try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key()) }
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [try w.target(scanId, endingWith: ".npm/_cacache").id], selected: true)
        let key = ID.key()
        #expect(try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: key) == (try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: key)))
    }

    @Test func stopAfterCurrentItemSkipsTheRest() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let ids = try ["Library/Caches/Homebrew", ".npm/_cacache"].map { try w.target(scanId, endingWith: $0).id }
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: ids, selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        try Cleanup.requestStop(w.s, runId: runId)
        await Cleanup.execute(w.s, runId: runId)
        #expect(try Cleanup.items(w.db, runId: runId).allSatisfy { $0.outcome == "skipped" && $0.skipReason == "stopped" })
        #expect(try Cleanup.run(w.db, runId)?.status == "failed")
    }

    @Test func crashRecoveryMarksWorkInterruptedAndNeverResumes() async throws {
        let w = try World(); defer { w.destroy() }
        let (_, runId, run) = try await drafted(w)
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash)
        try w.db.run("UPDATE cleanup_runs SET status = 'running' WHERE id = ?", runId)
        try w.db.run("UPDATE cleanup_run_items SET outcome = 'running' WHERE run_id = ?", runId)
        let r = try Recovery.recoverInterrupted(w.db)
        #expect(r.runs == 1)
        #expect(try Cleanup.run(w.db, runId)?.status == "interrupted")
        #expect(try Cleanup.items(w.db, runId: runId).allSatisfy { $0.outcome == "failed" && $0.errorCode == "interrupted" })
    }

    @Test func csvNeutralisesFormulas() {
        #expect(Cleanup.csvCell("=HYPERLINK(\"x\")") == "\"'=HYPERLINK(\"\"x\"\")\"")
        #expect(Cleanup.csvCell("+1") == "'+1")
        #expect(Cleanup.csvCell("~/Library/Caches") == "~/Library/Caches")
        #expect(Cleanup.csvCell("a,b") == "\"a,b\"")
    }
}

@Suite("Persistence constraints", .serialized) struct PersistenceTests {
    @Test func migrationsRollBackAndReapply() throws {
        let db = try Database(path: ":memory:")
        let m = Migrator()
        let all = try m.migrations().map(\.id)
        #expect(Array(all.prefix(6)) == ["0001_init", "0002_free_metric", "0003_scan_coverage", "0004_dataless", "0005_target_sizes", "0006_rule_regeneration"])
        #expect(all.contains("0012_holding"))
        #expect(try m.migrateUp(db) == all)
        #expect(try m.pending(db).isEmpty)
        #expect(try m.rollback(db, steps: all.count) == all.reversed())
        #expect(try db.all("SELECT name FROM sqlite_master WHERE type = 'table' AND name <> 'schema_migrations'").isEmpty)
        #expect(try m.migrateUp(db) == all)
    }

    /// Rows written before migration 0002 keep the earlier figure and are labelled;
    /// new rows record "available". Rolling 0002 back removes the column only.
    @Test func freeMetricMarksEarlierRows() throws {
        let db = try Database(path: ":memory:")
        let m = Migrator(), first = Migrator(directory: try Self.onlyFirstMigration())
        try first.migrateUp(db)
        try db.run("INSERT INTO cleanup_scans (id, kind, status, scope, idempotency_key, created_at) VALUES ('s', 'cache', 'succeeded', '{}', 'k-legacy-scan', '2026-10-01T00:00:00Z')")
        try db.run("INSERT INTO cleanup_runs (id, scan_id, kind, status, plan_hash, idempotency_key, free_before, free_after, created_at) VALUES ('r', 's', 'cache', 'succeeded', 'h', 'k-legacy-run', 10, 20, '2026-10-01T00:00:00Z')")
        let later = Array(try m.migrations().map(\.id).dropFirst())
        #expect(try m.migrateUp(db) == later)
        let legacy = try #require(try Cleanup.run(db, "r"))
        #expect(legacy.freeMetric == "important_usage")
        #expect(legacy.measuredWithEarlierMethod)
        #expect(throws: (any Error).self) { try db.run("UPDATE cleanup_runs SET free_metric = 'guess' WHERE id = 'r'") }
        #expect(try m.rollback(db, steps: later.count) == later.reversed())
        #expect(try db.one("SELECT free_before FROM cleanup_runs WHERE id = 'r'")?.int("free_before") == 10)
    }

    static func onlyFirstMigration() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kosa-mig-" + ID.make())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in ["0001_init.up.sql", "0001_init.down.sql"] {
            try FileManager.default.copyItem(at: Migrator.bundledDirectory.appendingPathComponent(f), to: dir.appendingPathComponent(f))
        }
        return dir
    }

    @Test func invariantsLiveInTheDatabase() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        // One active scan at a time.
        try w.db.run("UPDATE cleanup_scans SET status = 'running' WHERE id = ?", scanId)
        #expect(throws: KosaError.self) { _ = try Scanner.create(w.s, categories: [.packageCache], projectRoots: [], idempotencyKey: ID.key()) }
        try w.db.run("UPDATE cleanup_scans SET status = 'succeeded' WHERE id = ?", scanId)
        // Protected rows cannot be selected.
        let raw = try w.target(scanId, endingWith: "Docker.raw")
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE cleanup_targets SET selected = 1 WHERE id = ?", raw.id) }
        // Audit history is append-only.
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE audit_events SET event = 'x'") }
        #expect(throws: DatabaseError.self) { try w.db.run("DELETE FROM audit_events") }
        // A rule a scan has used cannot be edited in place.
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE safety_rules SET classification = 'safe' WHERE rule_key = 'protected.ollama'") }
        // A removable worktree must satisfy the rule in the schema itself.
        #expect(throws: DatabaseError.self) {
            try w.db.run("INSERT INTO worktree_audits (id, scan_id, repo_path, worktree_path, is_main, branch, integration_ref, dirty_tracked, ahead_count, merged, verdict, reasons, audited_at) VALUES ('w', ?, 'r', 'p', 0, 'b', 'origin/main', 3, 0, 1, 'removable', '[]', 'now')", scanId)
        }
    }

    @Test func recordedOutcomesAreFinal() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [try w.target(scanId, endingWith: "Library/Caches/Homebrew").id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE cleanup_run_items SET outcome = 'failed' WHERE run_id = ?", runId) }
    }

    @Test func settingsAreValidated() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        var s = try SettingsStore.load(w.db)
        s.projectRoots = ["/etc"]
        #expect(throws: KosaError.self) { try SettingsStore.save(w.db, s) }
        s.projectRoots = ["~/Code"]; s.integrationRef = "--upload-pack=evil"
        #expect(throws: KosaError.self) { try SettingsStore.save(w.db, s) }
        s.integrationRef = "origin/main"; s.lakeThresholdGB = 0
        #expect(throws: KosaError.self) { try SettingsStore.save(w.db, s) }
        s.lakeThresholdGB = 10
        try SettingsStore.save(w.db, s)
        #expect(try SettingsStore.load(w.db).lakeThresholdGB == 10)
    }

    @Test func pruneKeepsTargetsReferencedByRuns() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        try Scanner.archive(w.s, scanId: scanId)
        try w.db.run("UPDATE cleanup_scans SET archived_at = ? WHERE id = ?", Stamp.iso(Date().addingTimeInterval(-100 * 86400)), scanId)
        #expect(try Scanner.prune(w.db) > 0)
        #expect(try Scanner.targets(w.db, scanId: scanId).isEmpty)
    }
}

@Suite("Formatting") struct FormattingTests {
    @Test func bytes() {
        #expect(Bytes.format(Int64(999)) == "999 B")
        #expect(Bytes.format(Int64(61_200_000_000)) == "61.2 GB")
        #expect(Bytes.format(Int64(494_400_000_000)) == "494 GB")
        #expect(Bytes.format(nil) == "—")
    }
    @Test func instantsKeepTheirZone() {
        let s = formatInstant("2026-10-07T03:30:00.000Z", tz: "Asia/Kolkata"); #expect(s.contains("9:00") && !s.contains("3:30"))
    }
}

@Suite("Access") struct AccessTests {
    let a = "/h/a", b = "/h/b"

    @Test func evaluateTruthTable() {
        #expect(Access.evaluate([.init(path: a, state: .readable), .init(path: b, state: .needsFullDiskAccess)]) == .notGranted(locations: [b]))
        #expect(Access.evaluate([.init(path: a, state: .readable), .init(path: b, state: .missing)]) == .granted)
        #expect(Access.evaluate([.init(path: a, state: .missing), .init(path: b, state: .missing)]) == .unknown)
        #expect(Access.evaluate([]) == .unknown)
        // Permission bits are not the privacy control: EACCES never asks for Full Disk Access.
        #expect(Access.evaluate([.init(path: a, state: .notPermitted)]) == .granted)
        #expect(Access.evaluate([.init(path: a, state: .notPermitted), .init(path: b, state: .missing)]) == .granted)
    }

    @Test func locationsAreTheScannedRootsOnly() {
        let locations = Access.locations(rules: Rules.v1, projectRoots: ["~/Code", "~/Code", "/Volumes/Work/src"], home: "/Users/x")
        #expect(locations.contains("/Users/x/Library/Developer/Xcode/DerivedData"))
        #expect(locations.contains("/Users/x/Code"))
        #expect(locations.contains("/Volumes/Work/src"))
        #expect(locations.filter { $0 == "/Users/x/Code" }.count == 1, "each location is opened once")
        #expect(!locations.contains { $0.hasPrefix("tool:") || $0.hasPrefix("project:") })
        // Another app's container can raise a consent prompt; the scan reports it instead.
        #expect(!locations.contains { $0.contains("/Library/Containers/") })
    }

    @Test func scriptedRefusalIsReported() throws {
        let w = try World(); defer { w.destroy() }
        #expect(Access.check(w.s, projectRoots: ["~/Code"]).status == .granted)
        try SandboxStore(home: w.home).update { $0.access = ["~/Library/Caches/Homebrew": "eperm"] }
        #expect(Access.check(w.s, projectRoots: ["~/Code"]).status == .notGranted(locations: [w.path("Library/Caches/Homebrew")]))
        try SandboxStore(home: w.home).update { $0.access = ["*": "missing"] }
        #expect(Access.check(w.s, projectRoots: ["~/Code"]).status == .unknown)
    }

    /// The privacy database cannot be read on macOS 27 even with the grant, so
    /// no code may depend on it again.
    @Test func noSourceDependsOnThePrivacyDatabase() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { ["swift", "metal"].contains($0.pathExtension) } ?? []
        #expect(!files.isEmpty)
        for f in files { #expect(!(try String(contentsOf: f, encoding: .utf8)).contains("TCC" + ".db"), "\(f.lastPathComponent)") }
    }
}

@Suite("Free space") struct FreeSpaceTests {
    /// The headline is space free now; what macOS could purge is a separate figure.
    @Test func headlineIsFreeNowAndPurgeableIsSecondary() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.volume.purgeable = 20_000_000_000 }
        let v = try await w.s.volumes.primary()
        #expect(v.availableIfPurged == v.free + 20_000_000_000)
        let scanId = try await w.scan()
        #expect(try w.db.one("SELECT free_metric FROM cleanup_scans WHERE id = ?", scanId)?.string("free_metric") == "available")
    }

    @Test func privacyManifestsAreValid() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for rel in ["Sources/App/Resources/PrivacyInfo.xcprivacy", "Sources/KosaCore/Resources/PrivacyInfo.xcprivacy"] {
            let data = try Data(contentsOf: root.appendingPathComponent(rel))
            let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], "\(rel)")
            let types = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
            // Reason codes checked against Apple's list on 2026-10-12 (T-009 step 7).
            func reasons(_ category: String) -> [String] { types.first { $0["NSPrivacyAccessedAPIType"] as? String == category }?["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [] }
            #expect(reasons("NSPrivacyAccessedAPICategoryDiskSpace") == ["85F4.1"], "\(rel)")
            #expect(reasons("NSPrivacyAccessedAPICategoryFileTimestamp") == ["DDA9.1"], "\(rel): lstat and getattrlist show ages to the owner")
        }
        // The framework that reads disk space ships its manifest.
        let bundled = Bundle(for: BundleToken.self).url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
        #expect(bundled != nil)
    }
}

@Suite("iCloud placeholders") struct DatalessTests {
    static func fake(_ dataless: Set<String>) -> (String) -> PathSafety.Stat? {
        { path in
            guard var st = try? PathSafety.lstat(path) else { return nil }
            if dataless.contains((path as NSString).lastPathComponent) { st.flags |= UInt32(SF_DATALESS) }
            return st
        }
    }

    @Test func datalessFilesCountNoBytesAndProtectTheTarget() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        let dir = w.path("cache"); try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(count: 4000).write(to: URL(fileURLWithPath: dir + "/local.bin"))
        try Data(count: 9000).write(to: URL(fileURLWithPath: dir + "/cloud.bin"))
        let m = PathSafety.measure(dir, mode: .apparent, stat: Self.fake(["cloud.bin"]))
        #expect(m.bytes == 4000); #expect(m.files == 1); #expect(m.datalessFiles == 1)

        let rule = Rules.v1.first { $0.key == "pip.cache" }!
        let t = Scanner.fromRule(rule, dir, root: dir, home: w.home, m)
        #expect(t.cls == .protected); #expect(t.reason == "cloud_placeholder"); #expect(t.dataless == 1)
        #expect(t.explanation.contains("iCloud"))
        // A target without placeholders keeps its rule's classification.
        #expect(Scanner.fromRule(rule, dir, root: dir, home: w.home, PathSafety.measure(dir, mode: .apparent)).cls == rule.classification)
    }

    @Test func cloudFoldersAreRefusedAsProjectFolders() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        var settings = try SettingsStore.load(w.db)
        for bad in ["~/Library/Mobile Documents/x", "~/Library/CloudStorage/Dropbox/code"] {
            settings.projectRoots = ["~/Code", bad]
            do { try SettingsStore.save(w.db, settings); Issue.record("expected bad_roots for \(bad)") } catch let e as KosaError { #expect(e.code == "bad_roots") }
        }
        #expect(PathSafety.isInsideFileProvider("/Users/x/Library/Mobile Documents/com~apple~CloudDocs/a"))
        #expect(!PathSafety.isInsideFileProvider("/Users/x/Library/Caches/Mobile Documents"))
        if case .failure(let e) = PathSafety.revalidate("/Users/x/Library/CloudStorage/Box/a", allowedRoot: "/Users/x") { #expect(e.failure == .cloudStorage) }
        else { Issue.record("expected cloud_storage") }
    }
}

@Suite("Volume topology") struct VolumeTopologyTests {
    @Test func firmlinksParseAndUnknownLinesAreTolerated() {
        let t = VolumeTopology(parsing: "/Users\tUsers\n/pkg\tpkg\n# not a line\nnot a firmlink\n/usr/local\tusr/local\n/bad\t/absolute\n")
        #expect(t.firmlinks.map(\.path) == ["/Users", "/pkg", "/usr/local"])
        #expect(t.isFirmlinked("/pkg/x")); #expect(!t.isFirmlinked("/usr/bin"))
        #expect(t.dataVolumeTwin("/Users/x/Code") == "/System/Volumes/Data/Users/x/Code")
        #expect(t.dataVolumeTwin("/usr/local/bin") == "/System/Volumes/Data/usr/local/bin")
        #expect(VolumeTopology(file: "/nonexistent/firmlinks").firmlinks.isEmpty)
    }

    @Test func sameVolumeComparesDevices() throws {
        let w = try World(sandbox: false); defer { w.destroy() }
        let a = w.path("a"), b = w.path("b")
        try FileManager.default.createDirectory(atPath: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: b, withIntermediateDirectories: true)
        #expect(VolumeTopology.sameVolume(a, b))
        // /dev is a separate file system. (The System and Data volumes are not a
        // usable fixture: on macOS 27 they report one device; see VolumeTopology.)
        #expect(!VolumeTopology.sameVolume(a, "/dev"))
    }

    /// A second rule reaching the same folder through a link inside home yields one target.
    @Test func twoRulesReachingOneFolderGiveOneTarget() async throws {
        let w = try World(); defer { w.destroy() }
        try FileManager.default.createSymbolicLink(atPath: w.path("Library/Caches/pip-alias"), withDestinationPath: w.path("Library/Caches/pip"))
        try w.db.run("""
            INSERT INTO safety_rules (id, rule_key, version, category, owner_tool, root_template, match_kind, classification, confidence, explanation, created_at)
            VALUES ('test-alias', 'zz.pip-alias', 1, 'package_cache', 'pip', '~/Library/Caches/pip-alias', 'root', 'safe', 'high', 'Alias of pip', ?)
            """, Stamp.nowIso())
        let scanId = try await w.scan()
        let pip = try Scanner.targets(w.db, scanId: scanId).filter { $0.ownerTool == "pip" && !$0.displayPath.contains("http") }
        #expect(pip.count == 1, "\(pip.map(\.displayPath))")
        #expect(try Scanner.coverage(w.db, scanId: scanId).contains { $0.note?.hasPrefix("duplicate_of pip.cache") == true })
    }
}

/// T-015: what each rule promises, and what "Select all safe" may pick.
@Suite("Rule promises") struct RulePromiseTests {
    @Test func everyRemovableRuleSaysWhenItComesBack() {
        for r in Rules.v1 where r.classification != .protected {
            #expect(r.regeneratesOn?.isEmpty == false, "\(r.key)")
            #expect(r.costHint?.isEmpty == false, "\(r.key)")
        }
    }

    @Test func thePromiseIsStoredAndFrozenOnceUsed() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        #expect(derived.regeneratesOn == "the next build of the project")
        #expect(derived.costHint == "a slower first build")
        #expect(derived.ruleVersion == 2)
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE safety_rules SET regenerates_on = 'never' WHERE rule_key = 'xcode.derived-data' AND version = 2") }
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE safety_rules SET cost_hint = 'nothing' WHERE rule_key = 'xcode.derived-data' AND version = 2") }
        // Older versions stay stored beside the new ones.
        #expect(try w.db.one("SELECT COUNT(*) AS n FROM safety_rules WHERE rule_key = 'xcode.derived-data'")?.intValue("n") ?? 0 >= 1)
    }

    @Test func safeDefaultsSkipEverythingUnmeasured() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let targets = try Scanner.targets(w.db, scanId: scanId)
        let picked = Set(Selection.safeDefaults(targets))
        #expect(!picked.isEmpty)
        for t in targets where picked.contains(t.id) {
            #expect(t.classification == .safe)
            #expect(t.confidence != .low)
            #expect(t.sizeBytes > 0)
            #expect(!Selection.unmeasuredReasons.contains(t.reasonCode))
        }
        // pip has an unreadable folder, so its size is a low estimate: not picked.
        let pip = try w.target(scanId, endingWith: "Library/Caches/pip")
        #expect(pip.confidence == .low)
        #expect(!picked.contains(pip.id))
        // Docker could not be measured: never picked.
        let docker = try w.target(scanId, endingWith: "Docker build cache")
        #expect(!picked.contains(docker.id))
        // Settled items are left alone.
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        #expect(!Selection.safeDefaults(targets, settled: [derived.id]).contains(derived.id))
    }
}

/// T-012: the reconciliation never invents figures and never goes below zero.
@Suite("Reconciliation") struct ReconcileTests {
    func vol(total: Int64 = 1000, free: Int64 = 200, purge: Int64? = 260) -> VolumeInfo {
        VolumeInfo(name: "Disk", mount: "/", total: total, free: free, writable: true, availableIfPurged: purge)
    }
    func b(_ list: [Reconcile.Bucket], _ k: Reconcile.Bucket.Kind) -> Reconcile.Bucket? { list.first { $0.kind == k } }

    @Test func residualIsWhatNothingExplains() {
        let list = Reconcile.buckets(volume: vol(), accounted: (300, 400), coverage: [], snapshots: [], walk: nil)
        #expect(b(list, .locations)?.bytes == 400); #expect(b(list, .locations)?.low == 300)
        #expect(b(list, .purgeable)?.bytes == 60); #expect(b(list, .purgeable)?.isEstimate == true)
        #expect(b(list, .unexplained)?.bytes == Int64(800 - 400 - 60))
        #expect(b(list, .measured) == nil, "no walk, no bucket")
    }

    @Test func neverNegativeAndSaysWhy() {
        let list = Reconcile.buckets(volume: vol(), accounted: (900, 900), coverage: [], snapshots: [], walk: nil)
        #expect(b(list, .unexplained)?.bytes == 0)
        #expect(b(list, .unexplained)?.note?.contains("overlap") == true)
    }

    @Test func unknownsStayUnknown() {
        let snaps = [LocalSnapshot(name: "a", date: nil, creator: .timeMachine), LocalSnapshot(name: "b", date: nil, creator: .timeMachine)]
        let gap = Coverage(ruleKey: "pip.cache", ruleVersion: 2, rootDisplay: "~/x", state: .notScannedFDA)
        let list = Reconcile.buckets(volume: vol(purge: nil), accounted: (0, 0), coverage: [gap], snapshots: snaps, walk: nil)
        #expect(b(list, .snapshots)?.count == 2); #expect(b(list, .snapshots)?.bytes == nil)
        #expect(b(list, .purgeable)?.bytes == nil)
        #expect(b(list, .notScanned)?.count == 1); #expect(b(list, .notScanned)?.bytes == nil)
        let unlisted = Reconcile.buckets(volume: vol(), accounted: (0, 0), coverage: [], snapshots: nil, walk: nil)
        #expect(b(unlisted, .snapshots)?.count == nil); #expect(b(unlisted, .snapshots)?.note == "Could not be listed.")
    }

    @Test func anEmptyScanStillGivesBuckets() {
        let list = Reconcile.buckets(volume: vol(), accounted: (0, 0), coverage: [], snapshots: nil, walk: nil)
        #expect(list.map(\.kind) == [.locations, .snapshots, .purgeable, .notScanned, .unexplained])
    }

    @Test func aWalkReplacesLocationsInTheSum() {
        let walk = [Reconcile.WalkEntry(display: "~/Library", bytes: 500), Reconcile.WalkEntry(display: "~/Code", bytes: 100, truncated: true)]
        let list = Reconcile.buckets(volume: vol(), accounted: (300, 400), coverage: [], snapshots: [], walk: walk)
        #expect(b(list, .measured)?.bytes == 600)
        #expect(b(list, .measured)?.note != nil, "a truncated folder makes it low")
        #expect(b(list, .unexplained)?.bytes == Int64(800 - 600 - 60))
    }
}

/// T-028: what changed between two scans.
@Suite("Scan diff") struct ScanDiffTests {
    @Test func newGrownShrunkAndGone() async throws {
        let w = try World(); defer { w.destroy() }
        let first = try await w.scan()
        // Between the scans: one folder appears, one grows, one shrinks, one goes.
        let fm = FileManager.default
        try fm.createDirectory(atPath: w.path("Library/Developer/Xcode/DerivedData/New-zzzzzzzzzz"), withIntermediateDirectories: true)
        func sparse(_ rel: String, _ n: UInt64) throws {
            fm.createFile(atPath: w.path(rel), contents: nil)
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: w.path(rel))); try h.truncate(atOffset: n); try h.close()
        }
        try sparse("Library/Developer/Xcode/DerivedData/New-zzzzzzzzzz/a.bin", 80_000_000)
        try sparse("Library/Caches/Homebrew/grow.bin", 120_000_000)
        try fm.removeItem(atPath: w.path("Code/api/target"))
        let second = try await w.scan()
        let d = try KosaCore.Scanner.diff(w.db, from: first, to: second)
        let after = Dictionary(uniqueKeysWithValues: try KosaCore.Scanner.targets(w.db, scanId: second).map { ($0.id, $0.displayPath) })
        let before = Dictionary(uniqueKeysWithValues: try KosaCore.Scanner.targets(w.db, scanId: first).map { ($0.id, $0.displayPath) })
        #expect(d.new.compactMap { after[$0] } == ["~/Library/Developer/Xcode/DerivedData/New-zzzzzzzzzz"])
        #expect(d.grown.compactMap { after[$0] } == ["~/Library/Caches/Homebrew"])
        #expect(d.gone.compactMap { before[$0] } == ["~/Code/api/target"])
        #expect(d.shrunk.isEmpty)
        #expect(try KosaCore.Scanner.previous(w.db, before: second)?.id == first)
        #expect(try KosaCore.Scanner.previous(w.db, before: first) == nil)
        // T-041: the comparison lists growth first and the loss last.
        let changes = try KosaCore.Scanner.compare(w.db, from: first, to: second)
        #expect(changes.first?.kind == .grown)
        #expect(changes.last?.kind == .gone)
        #expect(changes.map(\.growth) == changes.map(\.growth).sorted(by: >))
        #expect(changes.first { $0.kind == .new }?.before == nil)
    }
}

/// T-030: one parameter in a command, never a shell, never an option.
@Suite("Parameterised commands") struct ItemArgvTests {
    let rule = SafetyRule(key: "t.item", version: 1, category: .devTool, ownerTool: "tool", rootTemplate: "tool:tool", match: .tool(target: "item"),
                          classification: .review, confidence: .medium, cleanupArgv: ["tool", "rm", "{item}"], explanation: "x", itemPattern: "[A-Za-z0-9._:/-]+")

    @Test func refusalTable() {
        for bad in ["-rf", "--all", "a b", "$(x)", "`x`", "a\nb", "", String(repeating: "a", count: 201), "a\tb", "x;y"] {
            #expect(!Rules.isAllowListed(["tool", "rm", bad], in: [rule]), "\(bad)")
        }
        #expect(Rules.isAllowListed(["tool", "rm", "llama3:8b"], in: [rule]))
        #expect(Rules.isAllowListed(["tool", "rm", String(repeating: "a", count: 200)], in: [rule]))
        #expect(!Rules.isAllowListed(["tool", "rm", "x", "extra"], in: [rule]), "same length only")
        #expect(!Rules.isAllowListed(["tool", "delete", "x"], in: [rule]), "other tokens must match")
        #expect(!Rules.isAllowListed(["tool", "rm", "{item}"], in: [rule]), "the template itself is not a command")
    }

    @Test func exactRulesStillMatch() {
        #expect(Rules.isAllowListed(["brew", "cleanup", "--prune=all", "-s"], in: Rules.v1))
        #expect(!Rules.isAllowListed(["brew", "cleanup"], in: Rules.v1))
    }

    @Test func theItemPatternIsFrozenOnceUsed() async throws {
        let w = try World(); defer { w.destroy() }
        _ = try await w.scan()
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE safety_rules SET item_pattern = '.*' WHERE rule_key = 'xcode.derived-data' AND version = 2") }
    }
}

/// T-040: the holding migration rebuilds a table; rolling it back keeps the data.
@Suite("Holding migration") struct HoldingMigrationTests {
    @Test func rollbackKeepsRunItems() throws {
        let db = try Database(path: ":memory:")
        let m = Migrator()
        try m.migrateUp(db)
        try db.run("INSERT INTO cleanup_scans (id, kind, status, scope, idempotency_key, created_at) VALUES ('s', 'cache', 'succeeded', '{}', 'k-scan-0001', '2026-10-01T00:00:00Z')")
        try db.run("INSERT INTO cleanup_targets (id, scan_id, target_type, canonical_path, display_path, allowed_root, category, owner_tool, classification, confidence, reason_code, explanation, created_at) VALUES ('t', 's', 'path', '/x', '~/x', '/', 'build_artifact', 'x', 'review', 'medium', 'rule_match', 'x', 'now')")
        try db.run("INSERT INTO cleanup_runs (id, scan_id, kind, status, plan_hash, idempotency_key, created_at) VALUES ('r', 's', 'cache', 'succeeded', 'h', 'k-run-0001', 'now')")
        try db.run("INSERT INTO cleanup_run_items (id, run_id, position, target_id, path, display_path, action, group_key, outcome) VALUES ('i1', 'r', 0, 't', '/x', '~/x', 'hold', 'g', 'held')")
        try db.run("INSERT INTO cleanup_run_items (id, run_id, position, target_id, path, display_path, action, group_key, outcome) VALUES ('i2', 'r', 1, 't', '/y', '~/y', 'remove_tree', 'g', 'removed')")
        #expect(throws: DatabaseError.self) { try db.run("UPDATE cleanup_run_items SET outcome = 'removed' WHERE id = 'i1'") }   // held is final
        let applied = try m.applied(db)
        let steps = applied.count - (applied.firstIndex(of: "0012_holding") ?? applied.count)
        try m.rollback(db, steps: steps)
        let rows = try db.all("SELECT id, action, outcome, skip_reason FROM cleanup_run_items ORDER BY id")
        #expect(rows.count == 2)
        #expect(rows[0].text("action") == "remove_tree" && rows[0].text("outcome") == "skipped" && rows[0].string("skip_reason") == "held")
        #expect(rows[1].text("outcome") == "removed")
        try m.migrateUp(db)
        #expect(try db.all("SELECT id FROM cleanup_run_items").count == 2)
    }
}

/// T-045: the agent only reads free space, and never runs as a stale copy.
@Suite("Agent") struct AgentTests {
    @Test func theAgentNeverScans() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true
        try Monitor.save(w.db, m)
        let scansBefore = try w.db.one("SELECT COUNT(*) AS n FROM cleanup_scans")?.intValue("n")
        let r = await Monitor.tickLowSpaceOnly(w.s)
        if case .succeeded = r {} else { Issue.record("\(r)") }
        #expect(try w.db.one("SELECT COUNT(*) AS n FROM cleanup_scans")?.intValue("n") == scansBefore)
        #expect(await Monitor.tickLowSpaceOnly(w.s) == .duplicate, "one check per slot")
    }

    @Test func itNotifiesOncePerCrossing() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.lowSpaceBytes = 2_000_000_000_000; m.quietStart = "03:00"; m.quietEnd = "03:01"
        try Monitor.save(w.db, m)
        let noon = ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")!
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon) == .succeeded(notified: true))
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon.addingTimeInterval(8 * 86400)) == .succeeded(notified: false), "not again until free space recovers")
        #expect(try SandboxStore(home: w.home).read().notifications.count == 1)
    }

    @Test func alertsAreCriticalOnlyBelowHalfAndRespectSnooze() async throws {
        #expect(Monitor.level(free: 20, threshold: 100) == .timeSensitive)
        #expect(Monitor.level(free: 60, threshold: 100) == .active)
        #expect(Monitor.level(free: 50, threshold: 100) == .active, "exactly half is not critical")
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.lowSpaceBytes = 2_000_000_000_000; m.quietStart = "03:00"; m.quietEnd = "03:01"
        try Monitor.save(w.db, m)
        let noon = ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")!
        try Monitor.snooze(w.db, until: noon.addingTimeInterval(86400))
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon) == .succeeded(notified: false), "snoozed")
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon.addingTimeInterval(2 * 86400)) == .succeeded(notified: true), "after the snooze")
        let levels = try SandboxStore(home: w.home).read().notificationLevels ?? []
        #expect(levels == ["timeSensitive"], "far below half the threshold: critical")
    }

    /// T-009: an alert macOS will not show is recorded as such, and stays armed.
    @Test func alertsThatCannotBeShownAreNotRecordedAsSent() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.lowSpaceBytes = 2_000_000_000_000; m.quietStart = "03:00"; m.quietEnd = "03:01"
        try Monitor.save(w.db, m)
        try SandboxStore(home: w.home).update { $0.notificationsOff = true }
        let noon = ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")!
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon) == .succeeded(notified: false))
        var run = try #require(try Monitor.recentRuns(w.db).first)
        #expect(run.notifiedAt == nil && run.errorCode == "notifications_off")
        #expect(try Monitor.settings(w.db).armed, "still armed: nobody saw it")
        #expect(await Monitor.tick(w.s, now: noon.addingTimeInterval(7200)) == .succeeded(notified: false), "the app's check too")
        run = try #require(try Monitor.recentRuns(w.db).first)
        #expect(run.errorCode == "notifications_off" && run.status == "succeeded", "not retried as a failure")
        try SandboxStore(home: w.home).update { $0.notificationsOff = nil }
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon.addingTimeInterval(2 * 86400)) == .succeeded(notified: true), "shown once allowed (a later slot)")
    }

    /// T-045: the menu's "Check Free Space Now" never scans and has its own slot.
    @Test func checkFreeSpaceNowNeverScans() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.lowSpaceBytes = 1_000_000_000; m.quietStart = "03:00"; m.quietEnd = "03:01"
        try Monitor.save(w.db, m)
        let noon = ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")!
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon) == .succeeded(notified: false))
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: noon) == .duplicate, "same hourly slot")
        #expect(await Monitor.tickLowSpaceOnly(w.s, manual: true, now: noon) == .succeeded(notified: false), "on demand")
        let runs = try Monitor.recentRuns(w.db)
        #expect(runs.count == 2 && runs.contains { $0.trigger == "manual" && $0.slotKey.hasPrefix("lowmanual:") })
        #expect(try Scanner.history(w.db).isEmpty, "no scan")
    }

    /// T-009: a check that died mid-run ("running" for over 30 minutes) no longer blocks its slot.
    @Test func anAbandonedCheckDoesNotBlockItsSlot() async throws {
        let w = try World(); defer { w.destroy() }
        var m = try Monitor.settings(w.db); m.enabled = true; m.intervalMinutes = 60
        try Monitor.save(w.db, m)
        let now = Date()
        let slot = "low:" + Monitor.slotKey(intervalMinutes: 60, now: now)
        try w.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, created_at) VALUES ('dead', ?, 'schedule', 'running', ?)", slot, Stamp.iso(now.addingTimeInterval(-10)))
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: now) == .duplicate, "a check still running is left alone")
        try w.db.run("UPDATE monitor_runs SET created_at = ? WHERE id = 'dead'", Stamp.iso(now.addingTimeInterval(-31 * 60)))
        #expect(await Monitor.tickLowSpaceOnly(w.s, now: now) == .succeeded(notified: false), "taken over")
        let run = try #require(try Monitor.recentRuns(w.db).first { $0.id == "dead" })
        #expect(run.status == "succeeded" && run.freeBytes != nil)
    }

    /// T-045: what "Check Free Space Now" says.
    @Test func manualCheckSaysWhatItFound() throws {
        let w = try World(); defer { w.destroy() }
        func run(free: Int64, notified: Bool = false, error: String? = nil) throws -> MonitorRun {
            try w.db.run("DELETE FROM monitor_runs")
            try w.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, created_at, free_bytes, notified_at, error_code, error_message) VALUES ('r', 'lowmanual:x', 'manual', 'succeeded', '2026-10-12T12:00:00.000Z', ?, ?, ?, ?)",
                         free, notified ? "2026-10-12T12:00:01.000Z" : nil, error, error.map { _ in "Alert not shown: notifications are off." })
            return try #require(try Monitor.recentRuns(w.db).first)
        }
        let gb: Int64 = 1_000_000_000, t = 250 * gb
        #expect(MonitorStatus.manualCheckText(run: try run(free: 900 * gb), threshold: t, wasArmed: true, paused: false, quiet: false).contains("above your"))
        #expect(MonitorStatus.manualCheckText(run: try run(free: 100 * gb, notified: true), threshold: t, wasArmed: true, paused: false, quiet: false).contains("Focus"))
        #expect(MonitorStatus.manualCheckText(run: try run(free: 100 * gb), threshold: t, wasArmed: false, paused: false, quiet: false).contains("already sent"))
        #expect(MonitorStatus.manualCheckText(run: try run(free: 100 * gb), threshold: t, wasArmed: true, paused: true, quiet: false).contains("paused"))
        #expect(MonitorStatus.manualCheckText(run: try run(free: 100 * gb), threshold: t, wasArmed: true, paused: false, quiet: true).contains("quiet hours"))
        #expect(MonitorStatus.manualCheckText(run: try run(free: 100 * gb, error: "notifications_off"), threshold: t, wasArmed: true, paused: false, quiet: false).contains("notifications are off"))
        #expect(MonitorStatus.manualCheckText(run: nil, threshold: t, wasArmed: true, paused: false, quiet: false).contains("did not finish"))
    }

    /// T-045: the monitor menu's alert line.
    @Test func monitorMenuStatus() throws {
        let m = MonitorSettings(enabled: true, intervalMinutes: 60, lowSpaceBytes: 250_000_000_000, quietStart: "22:00", quietEnd: "07:00", tzName: "UTC", armed: true)
        var off = m; off.enabled = false
        var sent = m; sent.armed = false
        let until = ISO8601DateFormatter().date(from: "2026-10-13T12:00:00Z")!
        #expect(MonitorStatus.alerts(settings: off, pausedUntil: until, lastCheck: nil) == .off)
        #expect(MonitorStatus.alerts(settings: m, pausedUntil: until, lastCheck: nil) == .paused(until: until))
        #expect(MonitorStatus.alerts(settings: m, pausedUntil: nil, lastCheck: nil) == .armed)
        #expect(MonitorStatus.alerts(settings: sent, pausedUntil: nil, lastCheck: nil) == .sent)
        let w = try World(); defer { w.destroy() }
        try w.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, created_at, error_code, error_message) VALUES ('r', 'low:x', 'schedule', 'succeeded', '2026-10-12T12:00:00.000Z', 'notifications_off', 'Alert not shown.')")
        let blocked = try #require(try Monitor.recentRuns(w.db).first)
        #expect(MonitorStatus.alerts(settings: m, pausedUntil: nil, lastCheck: blocked) == .blocked("Alert not shown."))
        let status = MonitorStatus(volume: nil, threshold: 250_000_000_000, lastCheck: blocked, alerts: .armed, safeBytes: nil, lastScanAt: nil)
        #expect(status.alertText(tz: "UTC").contains("below"))
        #expect(status.lastCheckText(tz: "UTC").hasPrefix("Last check"))
    }

    @Test func aStaleAgentDoesNothing() throws {
        #expect(Monitor.agentMayRun(recorded: nil, agentBuild: "5"))
        #expect(Monitor.agentMayRun(recorded: "5", agentBuild: "5"))
        #expect(!Monitor.agentMayRun(recorded: "6", agentBuild: "5"))
        #expect(!Monitor.agentMayRun(recorded: "6", agentBuild: nil))
        // The monitor login item finds the main app around it; never from a relative path (T-009).
        #expect(Monitor.mainApp(aroundHelper: URL(fileURLWithPath: "/Applications/K.app/Contents/Library/LoginItems/K Monitor.app"))?.path == "/Applications/K.app")
        #expect(Monitor.mainApp(aroundHelper: URL(string: "Contents/Library/LoginItems/K%20Monitor.app")!) == nil, "relative")
        #expect(Monitor.mainApp(aroundHelper: URL(fileURLWithPath: "/Applications/K Monitor.app")) == nil, "not inside an app")
        let w = try World(sandbox: false); defer { w.destroy() }
        Monitor.recordAppBuild(w.s.config, build: "7")
        #expect(Monitor.recordedAppBuild(w.s.config) == "7")
    }
}

/// T-063: regrowth needs a cleanup and a later measurement.
@Suite("Regrowth") struct RegrowthTests {
    let t0 = ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z")!
    @Test func rateAndDaysToEightyPercent() {
        // 10 GB before, 0 after, 4 GB two days later: 2 GB a day, 80% (8 GB) in 4 days.
        let e = Regrowth.estimate(before: 10_000_000_000, after: 0, cleanedAt: t0, now: 4_000_000_000, measuredAt: t0.addingTimeInterval(2 * 86400))
        #expect(e?.perDay == 2_000_000_000)
        #expect(e?.daysTo80 == 4)
    }
    @Test func noEstimateWithoutGrowthOrTime() {
        #expect(Regrowth.estimate(before: 10, after: 0, cleanedAt: t0, now: 0, measuredAt: t0.addingTimeInterval(86400)) == nil, "no growth")
        #expect(Regrowth.estimate(before: 10, after: 0, cleanedAt: t0, now: 5, measuredAt: t0) == nil, "no time between")
    }
    @Test func seededHistoryGivesAnEstimate() async throws {
        let w = try World(); defer { w.destroy() }
        let first = try await w.scan()
        let homebrew = try w.target(first, endingWith: "Library/Caches/Homebrew")
        try Scanner.setSelected(w.s, scanId: first, targetIds: [homebrew.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: first, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        // Back-date the cleanup by two days, let the cache grow back, scan again.
        try w.db.run("UPDATE cleanup_run_items SET finished_at = ? WHERE run_id = ?", Stamp.iso(Date().addingTimeInterval(-2 * 86400)), runId)
        try FileManager.default.createDirectory(atPath: homebrew.canonicalPath, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: homebrew.canonicalPath + "/regrown.bin", contents: nil)
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: homebrew.canonicalPath + "/regrown.bin")); try h.truncate(atOffset: UInt64(homebrew.sizeBytes / 2)); try h.close()
        let second = try await w.scan()
        let scan = try #require(try Scanner.scan(w.db, second))
        let estimates = try Regrowth.estimates(w.db, scan: scan)
        let again = try w.target(second, endingWith: "Library/Caches/Homebrew")
        let e = try #require(estimates[again.id])
        #expect((3...5).contains(e.daysTo80), "half back in two days: 80% in about 3–4 days, got \(e.daysTo80)")
        #expect(estimates.count == 1, "only what was cleaned before")
    }
}

