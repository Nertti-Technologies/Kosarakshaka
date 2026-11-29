import Foundation
import Testing
@testable import KosaCore

/// The three acceptance scenarios from the product brief.
@Suite("Acceptance", .serialized) struct AcceptanceTests {

    @Test("1. A symlink to Documents inside an allow-listed cache is rejected, labelled protected, and left untouched")
    func symlinkEscape() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let link = try w.target(scanId, endingWith: "Library/Caches/Yarn/clients")
        #expect(link.classification == .protected)
        #expect(link.reasonCode == "symlink_escape")
        #expect(link.linkTarget == "~/Documents/clients")
        // The owner cannot select it, and the database would refuse it even if the app tried.
        #expect(throws: KosaError.self) { try Scanner.setSelected(w.s, scanId: scanId, targetIds: [link.id], selected: true) }
        #expect(throws: DatabaseError.self) { try w.db.run("UPDATE cleanup_targets SET selected = 1 WHERE id = ?", link.id) }
        // Cleaning the cache that contains the link removes the link, never its destination.
        let yarn = try w.target(scanId, endingWith: "Library/Caches/Yarn")
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [yarn.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        let run = try #require(try Cleanup.run(w.db, runId))
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash)
        await Cleanup.execute(w.s, runId: runId)
        #expect(FileManager.default.fileExists(atPath: w.path("Documents/clients/contract.txt")))
        #expect(try String(contentsOfFile: w.path("Documents/clients/contract.txt"), encoding: .utf8).contains("never touch"))
        #expect(try Cleanup.items(w.db, runId: runId).allSatisfy { $0.outcome == "removed" })
    }

    @Test("2. A mix of safe, missing and permission-denied targets: only safe reachable items go, every outcome is recorded, recovery is measured")
    func mixedOutcomes() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        let missing = try w.target(scanId, endingWith: "DerivedData/Tools-klmnopqrst")
        let denied = try w.target(scanId, endingWith: "Library/Caches/pip")
        let docker = try w.target(scanId, endingWith: "Docker build cache")
        let firmware = try w.target(scanId, endingWith: ".ipsw")
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [derived, missing, denied, docker, firmware].map(\.id), selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        let run = try #require(try Cleanup.run(w.db, runId))
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: run.planHash)
        try FileManager.default.removeItem(atPath: missing.canonicalPath)      // gone between review and cleanup
        await Cleanup.execute(w.s, runId: runId)

        let items = Dictionary(uniqueKeysWithValues: try Cleanup.items(w.db, runId: runId).map { ($0.targetId!, $0) })
        #expect(items[derived.id]?.outcome == "removed")
        #expect(items[firmware.id]?.outcome == "removed")
        #expect(items[missing.id]?.outcome == "skipped"); #expect(items[missing.id]?.skipReason == "missing")
        #expect(items[denied.id]?.outcome == "failed"); #expect(items[denied.id]?.errorCode == "permission_denied")
        // Docker is scripted as not running: the scan could not measure it, so it was offered
        // for review only, and cleanup skipped it with a plain reason instead of failing.
        #expect(docker.classification == .review); #expect(docker.reasonCode == "tool_not_running"); #expect(docker.sizeBytes == 0)
        #expect(items[docker.id]?.outcome == "skipped"); #expect(items[docker.id]?.skipReason == "tool_not_running")
        #expect(items[docker.id]?.errorMessage?.contains("isn’t running") == true)
        #expect(!FileManager.default.fileExists(atPath: derived.canonicalPath))
        #expect(!FileManager.default.fileExists(atPath: firmware.canonicalPath))

        let done = try #require(try Cleanup.run(w.db, runId))
        #expect(done.status == "partial")
        // Verified recovery is the measured difference, not the estimate.
        let measured = items.values.compactMap(\.verifiedBytes).reduce(0, +)
        #expect(done.verifiedBytes == measured)
        #expect(done.verifiedBytes == derived.sizeBytes + firmware.sizeBytes)
        #expect(done.verifiedBytes! < done.estimatedBytes)
        #expect(try #require(done.freeAfter) - (try #require(done.freeBefore)) == done.verifiedBytes)
        // Measured as space free now, and recorded as such (migration 0002).
        #expect(done.freeMetric == "available")
        #expect(!done.measuredWithEarlierMethod)
        // Removed items are no longer selected; failed ones stay selected for a retry.
        let after = Dictionary(uniqueKeysWithValues: try Scanner.targets(w.db, scanId: scanId).map { ($0.id, $0.selected) })
        #expect(after[derived.id] == false); #expect(after[firmware.id] == false); #expect(after[denied.id] == true)
    }

    @Test("3. Dirty, clean-unpushed and clean-merged worktrees: only the merged one is removable, after confirmation; branch history stays")
    func worktrees() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await Worktrees.audit(w.s, repos: ["~/Code/kosa"], integrationRef: "origin/main", idempotencyKey: ID.key())
        let audits = try Worktrees.audits(w.db, scanId: scanId)
        let byBranch = Dictionary(uniqueKeysWithValues: audits.map { ($0.branch ?? "(detached)", $0) })
        #expect(byBranch["feature/search-ranking"]?.verdict == "removable")
        #expect(byBranch["fix/billing-rounding"]?.verdict == "preserved")
        #expect(byBranch["fix/billing-rounding"]?.reasons.map(\.code).contains("dirty") == true)
        #expect(byBranch["spike/wasm"]?.verdict == "preserved")
        #expect(byBranch["spike/wasm"]?.reasons.map(\.code).contains("unpushed") == true)
        #expect(byBranch["(detached)"]?.verdict == "preserved")
        #expect(byBranch["main"]?.verdict == "preserved")
        #expect(audits.filter { $0.verdict == "removable" }.count == 1)

        // Preserved work cannot be removed, whatever is typed.
        let dirty = try #require(byBranch["fix/billing-rounding"])
        await #expect(throws: KosaError.self) { _ = try await Worktrees.remove(w.s, auditId: dirty.id, typedBranch: "fix/billing-rounding", idempotencyKey: ID.key()) }
        // Itemised confirmation: the branch name must be typed exactly.
        let merged = try #require(byBranch["feature/search-ranking"])
        await #expect(throws: KosaError.self) { _ = try await Worktrees.remove(w.s, auditId: merged.id, typedBranch: "feature", idempotencyKey: ID.key()) }
        let runId = try await Worktrees.remove(w.s, auditId: merged.id, typedBranch: "feature/search-ranking", idempotencyKey: ID.key())
        #expect(try Cleanup.run(w.db, runId)?.status == "succeeded")
        #expect(!FileManager.default.fileExists(atPath: merged.worktreePath))
        // The branch and its commits remain; the run item records where it pointed.
        let repo = w.path("Code/kosa")
        #expect(try SandboxBuilder.git(repo, "rev-parse", "feature/search-ranking") == merged.headSha)
        let item = try #require(try Cleanup.items(w.db, runId: runId).first)
        #expect(item.branch == "feature/search-ranking"); #expect(item.headSha == merged.headSha)
        #expect(FileManager.default.fileExists(atPath: dirty.worktreePath))
    }

    @Test("Docker: a running cache is offered as safe, an empty one is not offered, and one that stops before cleanup is skipped without running the command")
    func dockerStates() async throws {
        // Running, with a cache: offered as safe and cleaned.
        do {
            let w = try World(); defer { w.destroy() }
            try SandboxStore(home: w.home).update { $0.tools.failures["docker"] = nil }
            let scanId = try await w.scan()
            let docker = try w.target(scanId, endingWith: "Docker build cache")
            #expect(docker.classification == .safe); #expect(docker.sizeBytes > 0)
            try Scanner.setSelected(w.s, scanId: scanId, targetIds: [docker.id], selected: true)
            let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
            _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
            await Cleanup.execute(w.s, runId: runId)
            #expect(try Cleanup.items(w.db, runId: runId).first?.outcome == "removed")
        }
        // Running, with an empty cache: nothing to reclaim, so it is not listed.
        do {
            let w = try World(); defer { w.destroy() }
            try SandboxStore(home: w.home).update { $0.tools.failures["docker"] = nil; $0.tools.dockerBuilderCacheBytes = 0 }
            let scanId = try await w.scan()
            #expect(throws: KosaError.self) { try w.target(scanId, endingWith: "Docker build cache") }
        }
        // Running at the scan, stopped before cleanup: skipped, and the command never runs.
        do {
            let w = try World(); defer { w.destroy() }
            try SandboxStore(home: w.home).update { $0.tools.failures["docker"] = nil }
            let scanId = try await w.scan()
            let docker = try w.target(scanId, endingWith: "Docker build cache")
            try Scanner.setSelected(w.s, scanId: scanId, targetIds: [docker.id], selected: true)
            let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
            _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
            let cacheBefore = try SandboxStore(home: w.home).read().tools.dockerBuilderCacheBytes
            try SandboxStore(home: w.home).update { $0.tools.failures["docker"] = "daemon_not_running" }
            await Cleanup.execute(w.s, runId: runId)
            let item = try #require(try Cleanup.items(w.db, runId: runId).first)
            #expect(item.outcome == "skipped"); #expect(item.skipReason == "tool_not_running")
            #expect(try SandboxStore(home: w.home).read().tools.dockerBuilderCacheBytes == cacheBefore)
        }
    }

    @Test("After a cleanup, what it removed stays done: Select all safe cannot pick it again, and a tool that frees nothing is not reported as removed")
    func settledItemsAndNothingFreed() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.tools.failures["brew"] = "frees_nothing" }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        let brew = try w.target(scanId, endingWith: "Library/Caches/Homebrew")
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [derived.id, brew.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)

        let items = Dictionary(uniqueKeysWithValues: try Cleanup.items(w.db, runId: runId).map { ($0.targetId!, $0) })
        #expect(items[derived.id]?.outcome == "removed")
        #expect(items[brew.id]?.outcome == "skipped"); #expect(items[brew.id]?.skipReason == "nothing_freed")

        let settled = try Cleanup.settled(w.db, scanId: scanId)
        #expect(settled[derived.id] != nil); #expect(settled[brew.id] != nil)
        // Selecting them again (as Select all safe does) changes nothing.
        #expect(try Scanner.setSelected(w.s, scanId: scanId, targetIds: [derived.id, brew.id], selected: true) == 0)
        #expect(try Scanner.targets(w.db, scanId: scanId).filter { [derived.id, brew.id].contains($0.id) }.allSatisfy { !$0.selected })
    }

    @Test("The Mac password is asked for only when a cleanup includes an item marked for review")
    func authenticationOnlyWhenItMatters() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let targets = try Scanner.targets(w.db, scanId: scanId)
        let safe = try #require(targets.first { $0.classification == .safe })
        let review = try #require(targets.first { $0.classification == .review })

        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [safe.id], selected: true)
        let safeOnly = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        #expect(try Cleanup.requiresOwnerAuthentication(w.db, runId: safeOnly) == false)
        try Cleanup.cancel(w.s, runId: safeOnly)

        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [review.id], selected: true)
        let withReview = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        #expect(try Cleanup.requiresOwnerAuthentication(w.db, runId: withReview) == true)
    }

    @Test("A blocked location is reported as not scanned, never as empty: refused by macOS, unreadable by permissions, or partly read")
    func blockedLocationsAreNotScanned() async throws {
        let w = try World(); defer { w.destroy() }
        // macOS's privacy control refuses Homebrew's cache (EPERM can only be scripted).
        try SandboxStore(home: w.home).update { $0.access = ["~/Library/Caches/Homebrew": "eperm"] }
        // Ordinary permissions refuse Cargo's cache (EACCES, real).
        chmod(w.path(".cargo/registry/cache"), 0o000)
        defer { chmod(w.path(".cargo/registry/cache"), 0o755) }
        let scanId = try await w.scan()
        let cov = Dictionary(uniqueKeysWithValues: try Scanner.coverage(w.db, scanId: scanId).map { ($0.rootDisplay, $0) })

        #expect(cov["~/Library/Caches/Homebrew"]?.state == .notScannedFDA)
        #expect(cov["~/.cargo/registry/cache"]?.state == .notReadable)
        #expect(cov["~/Library/Caches/Homebrew"]?.note?.contains("Full Disk Access") == true)
        // Neither appears as a 0-byte river.
        let targets = try Scanner.targets(w.db, scanId: scanId)
        #expect(!targets.contains { $0.displayPath == "~/Library/Caches/Homebrew" })
        #expect(!targets.contains { $0.displayPath == "~/.cargo/registry/cache" })

        // pip's http folder is unreadable inside a readable cache: partly scanned, low confidence.
        let pip = try #require(cov["~/Library/Caches/pip"])
        #expect(pip.state == .partial); #expect(pip.deniedCount == 1)
        #expect(try w.target(scanId, endingWith: "Library/Caches/pip").confidence == .low)
        #expect(cov["~/Code"]?.state == .scanned)
        #expect(cov["~/Library/Caches/Yarn"]?.state == .scanned)

        // Coverage is stored, so a relaunch shows the same gaps.
        let again = try Services.boot(w.s.config)
        #expect(try Scanner.coverage(again.db, scanId: scanId).filter(\.isGap).count == cov.values.filter(\.isGap).count)
    }

    @Test("A project inside iCloud is never offered: it is not walked, and the scan says why")
    func iCloudProjectIsNeverOffered() async throws {
        let w = try World(); defer { w.destroy() }
        let proj = w.path("Library/Mobile Documents/com~apple~CloudDocs/app")
        try FileManager.default.createDirectory(atPath: proj + "/target/debug", withIntermediateDirectories: true)
        try "[package]".write(toFile: proj + "/Cargo.toml", atomically: true, encoding: .utf8)
        try Data(count: 50_000).write(to: URL(fileURLWithPath: proj + "/target/debug/app"))
        // Scanner.create is given the folder directly, as an older setting could have it.
        let scanId = try Scanner.create(w.s, categories: TargetCategory.scannable, projectRoots: ["~/Library/Mobile Documents/com~apple~CloudDocs"], idempotencyKey: ID.key())
        await Scanner.run(w.s, scanId: scanId)
        #expect(try !Scanner.targets(w.db, scanId: scanId).contains { $0.canonicalPath.contains("Mobile Documents") })
        #expect(try Scanner.coverage(w.db, scanId: scanId).contains { $0.state == .skippedCloud })
    }

    @Test("4. Project build folders under git: only a clean, pushed project is offered; work in progress keeps its folders")
    func projectsUnderGit() async throws {
        let w = try World(); defer { w.destroy() }
        // An old project: its files last changed 120 days ago.
        let old = Date().addingTimeInterval(-120 * 86400)
        for f in ["package.json", "package-lock.json", ".gitignore"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: w.path("Code/git/clean/\(f)"))
        }
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: w.path("Code/git/clean"))
        let scanId = try await w.scan()
        func t(_ name: String) throws -> Target { try w.target(scanId, endingWith: "Code/git/\(name)/node_modules") }

        let clean = try t("clean")
        #expect(clean.classification == .review, "the rule's own tier")
        #expect(clean.reasonCode == "rule_match")
        #expect(clean.projectRoot == "~/Code/git/clean")
        #expect((clean.projectIdleDays() ?? 0) >= 119, "staleness ignores node_modules and .git")
        #expect(try t("dirty").reasonCode == "git_uncommitted")
        #expect(try t("ahead").reasonCode == "git_unpushed")
        #expect(try t("ahead").explanation.contains("1 commit not pushed"))
        #expect(try t("local").reasonCode == "git_unpushed_unknown")
        #expect(try t("tracked").reasonCode == "git_tracked")
        #expect(try t("broken").reasonCode == "git_unknown")
        for name in ["dirty", "ahead", "local", "tracked", "broken"] {
            let p = try t(name)
            #expect(p.classification == .protected, "\(name)")
            #expect(throws: (any Error).self) { try Scanner.setSelected(w.s, scanId: scanId, targetIds: [p.id], selected: true) }
            #expect(throws: DatabaseError.self) { try w.db.run("UPDATE cleanup_targets SET selected = 1 WHERE id = ?", p.id) }
        }
        // Outside any repository: offered, with a note; the new project types are found.
        let api = try w.target(scanId, endingWith: "Code/api/target")
        #expect(api.classification == .review)
        #expect(api.explanation.contains("not under version control"))
        for (suffix, cls) in [("Code/swiftpkg/.build", Classification.review), ("Code/android/build", .review), ("Code/ml/.venv", .review), ("Code/ios/Pods", .review), ("Code/site/.nuxt", .safe)] {
            let x = try w.target(scanId, endingWith: suffix)
            #expect(x.classification == cls, "\(suffix)")
            #expect(x.regeneratesOn != nil, "\(suffix)")
        }
    }

    @Test("4b. A git that does not answer in time keeps the project")
    func gitTimeoutKeepsTheProject() async throws {
        let w = try World(); defer { w.destroy() }
        var t = KosaCore.Scanner.NewTarget(canonical: w.path("Code/git/clean/node_modules"), display: "~/Code/git/clean/node_modules", root: w.home, category: "build_artifact", tool: "npm",
                                  cls: .review, conf: .medium, explanation: "x")
        let slow = Services(config: w.s.config, db: w.s.db, volumes: w.s.volumes, tools: w.s.tools, launchd: w.s.launchd, backups: w.s.backups, notifier: w.s.notifier,
                            authenticator: w.s.authenticator, access: w.s.access, snapshots: w.s.snapshots, git: Git(runner: w.s.runner, timeout: 0.000_1), runner: w.s.runner, log: w.s.log)
        var repos: [String: KosaCore.Scanner.RepoFacts] = [:]
        await Scanner.gitGate(slow, &t, project: w.path("Code/git/clean"), artifact: t.canonical, repos: &repos)
        #expect(t.cls == .protected)
        #expect(t.reason == "git_unknown")
    }

    @Test("5. Two numbers: removed now, free space now, and free space once settled; a re-measure writes once")
    func settledRemeasure() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        let lag = derived.sizeBytes * 4 / 10
        try SandboxStore(home: w.home).update { $0.volume.releaseLag = lag }
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [derived.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        let run = try #require(try Cleanup.run(w.db, runId))
        #expect(run.removedBytes == derived.sizeBytes)
        #expect(run.freeDeltaNow == derived.sizeBytes - lag)
        #expect(try Cleanup.remeasures(w.db, runId: runId).map(\.label) == ["settle_short", "settle_day"])

        // Not due yet: nothing is written.
        #expect(await Cleanup.remeasureDue(w.s, now: Date().addingTimeInterval(60)) == 0)
        // macOS returns the space; 46 minutes later it is measured once.
        try SandboxStore(home: w.home).update { $0.volume.releaseLag = 0 }
        let later = Date().addingTimeInterval(46 * 60)
        #expect(await Cleanup.remeasureDue(w.s, now: later) == 1)
        #expect(await Cleanup.remeasureDue(w.s, now: later) == 0, "a second pass writes nothing")
        let measures = try Cleanup.remeasures(w.db, runId: runId)
        // Within a few bytes: the sandbox's own state file is part of its "disk".
        #expect(abs(try #require(Cleanup.settledDelta(run, measures)) - derived.sizeBytes) < 4096)
        // A day-old re-measure more than a week late is skipped, not measured.
        #expect(await Cleanup.remeasureDue(w.s, now: Date().addingTimeInterval(9 * 86400)) == 1)
        #expect(try Cleanup.remeasures(w.db, runId: runId).first { $0.label == "settle_day" }?.status == "skipped")

        // Free space fell short at first: with snapshots present they come first.
        let reasons = Cleanup.shortfallReasons(removed: run.removedBytes, delta: run.freeDeltaNow, snapshotsPresent: true, cloneSharedBytes: 0)
        #expect(reasons.first == .snapshot)
        #expect(Cleanup.shortfallReasons(removed: 100, delta: 90, snapshotsPresent: true, cloneSharedBytes: 0).isEmpty, "no reasons when it nearly matches")
        // The CSV carries all four figures.
        let csv = Cleanup.csv(run, try Cleanup.items(w.db, runId: runId), remeasures: measures)
        for col in ["removed_bytes", "free_delta_now", "settled_short", "settled_day"] { #expect(csv.contains(col)) }
        #expect(csv.contains("settled_short,\(try #require(Cleanup.settledDelta(run, measures)))"))
    }

    @Test("6. Reconciliation in the sandbox; the folder walk never makes anything selectable, stays home and stops when asked")
    func reconciliationAndWalk() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.volume.purgeable = 20_000_000_000; $0.access = ["~/Library/Caches/pip": "eperm"] }
        let scanId = try await w.scan()
        let vol = try await w.s.volumes.primary()
        let targets = try Scanner.targets(w.db, scanId: scanId)
        let list = Reconcile.buckets(volume: vol, accounted: Reconcile.accounted(targets), coverage: try Scanner.coverage(w.db, scanId: scanId),
                                     snapshots: try Scanner.snapshots(w.db, scanId: scanId), walk: nil)
        let byKind = Dictionary(uniqueKeysWithValues: list.map { ($0.kind, $0) })
        #expect(byKind[.purgeable]?.bytes == 20_000_000_000)
        #expect(byKind[.snapshots]?.count == 2)
        #expect(byKind[.notScanned]?.count == 1)
        #expect(byKind[.locations]?.bytes == targets.reduce(0) { $0 + $1.sizeBytes })

        let before = try w.db.one("SELECT COUNT(*) AS n FROM cleanup_targets")?.intValue("n")
        let walkId = try SpaceWalk.start(w.s)
        #expect(throws: KosaError.self) { _ = try SpaceWalk.start(w.s) }
        await SpaceWalk.run(w.s, walkId: walkId)
        #expect(try w.db.one("SELECT COUNT(*) AS n FROM cleanup_targets")?.intValue("n") == before, "a walk writes no targets")
        let entries = try #require(try SpaceWalk.latestEntries(w.db))
        #expect(!entries.isEmpty)
        #expect(entries.allSatisfy { $0.display.hasPrefix("~/") }, "only inside the sandbox home")
        #expect(entries.contains { $0.display == "~/Library" })

        // Cancelled at once: it stops and says so.
        let again = try SpaceWalk.start(w.s)
        let clock = ContinuousClock.now
        await SpaceWalk.run(w.s, walkId: again, cancelled: { true })
        #expect(ContinuousClock.now - clock < .seconds(1))
        #expect(try SpaceWalk.latest(w.db)?.status == "cancelled")
    }

    @Test("7. Tools and locations of T-031 to T-037: tiers, kept items, per-item removal through the tool, and the verify-first gate")
    func toolsAndLocations() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let all = try Scanner.targets(w.db, scanId: scanId)
        func t(_ suffix: String) throws -> Target { try w.target(scanId, endingWith: suffix) }

        // DeviceSupport: the newest per platform is kept, older ones are safe.
        #expect(try t("iOS DeviceSupport/18.6 (22G86)").reasonCode == "newest_kept")
        #expect(try t("iOS DeviceSupport/18.6 (22G86)").classification == .protected)
        for v in ["16.4 (20E247)", "17.0 (21A329)", "17.4 (21E213)"] { #expect(try t("iOS DeviceSupport/\(v)").classification == .safe) }
        #expect(try t("watchOS DeviceSupport/11.0 (22R349)").reasonCode == "newest_kept")
        #expect(try t("watchOS DeviceSupport/10.4 (21T216)").classification == .safe)
        // Protected locations.
        #expect(try t("Library/Developer/Xcode/Archives").classification == .protected)
        #expect(try t("Application Support/JetBrains").classification == .protected)
        #expect(try t(".cache/huggingface/hub").classification == .protected)
        // Safe and review locations.
        #expect(try t("Library/Caches/JetBrains/IntelliJIdea2026.2").classification == .safe)
        #expect(try t("Library/Logs/JetBrains/IntelliJIdea2026.2").classification == .safe)
        #expect(try t(".gradle/wrapper/dists/gradle-8.10-bin").classification == .safe)
        #expect(try t(".cache/huggingface/xet").classification == .safe)
        #expect(try t("ms-playwright/chromium-1140").classification == .review)
        #expect(try t(".cache/uv").classification == .safe)
        // Per-item tool targets: runtimes keep the newest and the one in use.
        let runtimes = all.filter { $0.ruleKey == "xcode.simulator-runtime" }
        #expect(runtimes.count == 3)
        #expect(runtimes.first { $0.toolItem == "iOS-17-0" }?.classification == .review)
        #expect(runtimes.first { $0.toolItem == "iOS-18-0" }?.reasonCode == "newest_kept")
        #expect(runtimes.first { $0.toolItem == "iOS-16-4" }?.reasonCode == "in_use")
        let models = all.filter { $0.ruleKey == "ollama.model" }
        #expect(models.map(\.classification) == [.review, .review])
        #expect(all.contains { $0.ruleKey == "android.avd" && $0.sizeBytes > 0 }, "an AVD is measured from its folder")
        #expect(all.contains { $0.ruleKey == "hf.repo" && $0.classification == .review })
        #expect(!all.contains { $0.ruleKey == "hf.cache-prune" }, "prune waits until its minimum hf version is known")
        let berry = try #require(all.first { $0.ruleKey == "yarn.berry-mirror" })
        #expect(berry.confidence == .low, "unmeasured")
        #expect(!Selection.safeDefaults(all).contains(berry.id), "an unmeasured item is never selected for you")
        #expect(!Selection.safeDefaults(all).contains { id in models.contains { $0.id == id } }, "models are a choice, never a default")

        // Remove one model and the unavailable simulators, through their tools.
        let llama = try #require(models.first { $0.toolItem == "llama3:8b" })
        let sims = try #require(all.first { $0.ruleKey == "xcode.simulators-unavailable" })
        #expect(sims.classification == .safe); #expect(sims.sizeBytes > 0)
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [llama.id, sims.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        let items = try Cleanup.items(w.db, runId: runId)
        #expect(items.contains { $0.argv == ["ollama", "rm", "llama3:8b"] }, "the item is named in the command")
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        let done = try Cleanup.items(w.db, runId: runId)
        #expect(done.allSatisfy { $0.outcome == "removed" }, "\(done.map { "\($0.displayPath): \($0.outcome) \($0.errorMessage ?? "")" })")
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.path("Library/Developer/CoreSimulator/Devices/2F1C7E44-5B6A-4C1D-9E0F-1A2B3C4D5E6F")).isEmpty)

        // Commands never offered.
        for argv in Rules.neverOffered { #expect(!Rules.isAllowListed(argv, in: Rules.v1), "\(argv)") }
        // On the real disk, rules awaiting their check are not used.
        let real = Scanner.offered(Rules.v1, mode: .real)
        #expect(!real.contains { Rules.awaitingVerification.contains($0.key) })
        #expect(real.contains { $0.key == "xcode.device-support" } && real.contains { $0.key == "android.avd" })
        #expect(Scanner.offered(Rules.v1, mode: .sandbox).count == Rules.v1.count)
    }

    @Test("7b. Docker: each kind of space is its own item; volumes only on Docker 23 and later; the context is named")
    func dockerLadder() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update { $0.tools.failures = [:] }
        var scanId = try await w.scan()
        var all = try Scanner.targets(w.db, scanId: scanId)
        func cls(_ key: String) -> Classification? { all.first { $0.ruleKey == key }?.classification }
        #expect(cls("docker.builder-cache") == .safe)
        #expect(cls("docker.images-dangling") == .safe)
        #expect(cls("docker.containers-stopped") == .review)
        #expect(cls("docker.images-unused") == .review)
        #expect(cls("docker.volumes-anonymous") == .review)
        #expect(all.first { $0.ruleKey == "docker.images-dangling" }?.explanation.contains("desktop-linux") == true)
        try SandboxStore(home: w.home).update { $0.tools.docker?.serverVersion = "22.0.4" }
        scanId = try await w.scan()
        all = try Scanner.targets(w.db, scanId: scanId)
        #expect(all.first { $0.ruleKey == "docker.volumes-anonymous" }?.reasonCode == "engine_too_old")
        #expect(cls("docker.volumes-anonymous") == .protected)
    }

    @Test("8. Something has files open: the item is skipped with a plain reason; when it cannot be told, review items wait and safe ones go with a note")
    func inUseItemsAreSkipped() async throws {
        let w = try World(); defer { w.destroy() }
        try SandboxStore(home: w.home).update {
            $0.inUse = ["~/Library/Developer/Xcode/DerivedData/Kosa-abcdefghij": ["XCBBuildService"],
                        "~/Code/api/target": ["?"], "~/Library/Caches/Homebrew": ["?"]]
        }
        let scanId = try await w.scan()
        let derived = try w.target(scanId, endingWith: "DerivedData/Kosa-abcdefghij")
        let review = try w.target(scanId, endingWith: "Code/api/target")
        let safe = try w.target(scanId, endingWith: "DerivedData/Web-uvwxyzabcd")
        try SandboxStore(home: w.home).update { $0.inUse?["~/Library/Developer/Xcode/DerivedData/Web-uvwxyzabcd"] = ["?"] }
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [derived.id, review.id, safe.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        let items = Dictionary(uniqueKeysWithValues: try Cleanup.items(w.db, runId: runId).map { ($0.targetId!, $0) })
        #expect(items[derived.id]?.skipReason == "in_use")
        #expect(items[derived.id]?.errorMessage?.contains("XCBBuildService") == true)
        #expect(FileManager.default.fileExists(atPath: derived.canonicalPath))
        #expect(items[review.id]?.skipReason == "in_use_unknown")
        #expect(items[safe.id]?.outcome == "removed")
        #expect(items[safe.id]?.note?.contains("Could not check") == true)
    }

    @Test("9. Review items are held, can be put back, and are purged only after the owner confirms")
    func holdRestorePurge() async throws {
        let w = try World(); defer { w.destroy() }
        let scanId = try await w.scan()
        let api = try w.target(scanId, endingWith: "Code/api/target")
        let tools = try w.target(scanId, endingWith: "Code/tools/target")
        #expect(api.classification == .review)
        try Scanner.setSelected(w.s, scanId: scanId, targetIds: [api.id, tools.id], selected: true)
        let runId = try Cleanup.createDraft(w.s, scanId: scanId, idempotencyKey: ID.key())
        #expect(try Cleanup.items(w.db, runId: runId).allSatisfy { $0.action == "hold" })
        _ = try Cleanup.confirm(w.s, runId: runId, planHash: try #require(try Cleanup.run(w.db, runId)).planHash)
        await Cleanup.execute(w.s, runId: runId)
        let items = try Cleanup.items(w.db, runId: runId)
        #expect(items.allSatisfy { $0.outcome == "held" })
        #expect(items.allSatisfy { $0.verifiedBytes == 0 }, "held space is not counted as freed")
        #expect(try Cleanup.run(w.db, runId)?.status == "succeeded")
        #expect(!FileManager.default.fileExists(atPath: api.canonicalPath))
        let held = try Holding.items(w.db, state: "held")
        #expect(held.count == 2)
        #expect(held.allSatisfy { FileManager.default.fileExists(atPath: $0.holdingPath) && PathSafety.isWithin(root: Holding.root(home: w.home), $0.holdingPath) })
        #expect(try Holding.heldBytes(w.db) == api.sizeBytes + tools.sizeBytes)

        // Put one back.
        let apiItem = try #require(items.first { $0.targetId == api.id })
        try Holding.restore(w.s, runItemId: apiItem.id)
        #expect(FileManager.default.fileExists(atPath: api.canonicalPath))
        #expect(throws: KosaError.self) { try Holding.restore(w.s, runItemId: apiItem.id) }   // already restored

        // A restore onto an occupied path is refused.
        let toolsItem = try #require(items.first { $0.targetId == tools.id })
        try FileManager.default.createDirectory(atPath: tools.canonicalPath, withIntermediateDirectories: true)
        #expect(throws: KosaError.self) { try Holding.restore(w.s, runItemId: toolsItem.id) }
        try FileManager.default.removeItem(atPath: tools.canonicalPath)

        // Nothing is due before seven days; purge needs the owner's confirmation.
        #expect(try Holding.due(w.db).isEmpty)
        #expect(try Holding.due(w.db, now: Date().addingTimeInterval(8 * 86400)).count == 1)
        try SandboxStore(home: w.home).update { $0.authAllowed = false }
        await #expect(throws: KosaError.self) { try await Holding.purge(w.s, runItemIds: [toolsItem.id]) }
        #expect(try Holding.items(w.db, state: "held").count == 1, "refused confirmation purges nothing")
        try SandboxStore(home: w.home).update { $0.authAllowed = true }
        let freed = try await Holding.purge(w.s, runItemIds: [toolsItem.id])
        #expect(freed == tools.sizeBytes)
        #expect(try Holding.items(w.db, state: "held").isEmpty)
        #expect(try Holding.heldBytes(w.db) == 0)
    }
}
