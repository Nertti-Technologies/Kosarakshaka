import Foundation

public struct CleanupRun: Sendable, Identifiable, Equatable {
    public let id: String, scanId: String, kind: String, status: String, planHash: String
    public let estimatedBytes: Int64
    public let freeBefore: Int64?, freeAfter: Int64?, verifiedBytes: Int64?
    public let createdAt: String, confirmedAt: String?, finishedAt: String?, tzName: String
    public let stopRequested: Bool
    /// Which free-space figure freeBefore/freeAfter hold (migration 0002):
    /// "available" (free now) or "important_usage" (the earlier method).
    public let freeMetric: String
    public var measuredWithEarlierMethod: Bool { freeMetric == "important_usage" && (freeBefore != nil || freeAfter != nil) }
    /// T-014: what the removed files held, and how much free space changed as the run ended.
    public let removedBytes: Int64?, freeDeltaNow: Int64?
    init(_ r: Row) {
        id = r.text("id"); scanId = r.text("scan_id"); kind = r.text("kind"); status = r.text("status"); planHash = r.text("plan_hash")
        estimatedBytes = r.int("estimated_bytes") ?? 0; freeBefore = r.int("free_before"); freeAfter = r.int("free_after"); verifiedBytes = r.int("verified_bytes")
        createdAt = r.text("created_at"); confirmedAt = r.string("confirmed_at"); finishedAt = r.string("finished_at"); tzName = r.text("tz_name"); stopRequested = r.bool("stop_requested")
        freeMetric = r.string("free_metric") ?? "important_usage"
        removedBytes = r.int("removed_bytes"); freeDeltaNow = r.int("free_delta_now")
    }
    public var isFinished: Bool { ["succeeded", "partial", "failed", "interrupted", "expired", "cancelled"].contains(status) }
}

public struct RunItem: Sendable, Identifiable, Equatable {
    public let id: String, runId: String, position: Int
    public let targetId: String?, worktreeAuditId: String?
    public let path: String, displayPath: String, action: String
    public let argv: [String]?
    public let groupKey: String
    public let estimatedBytes: Int64
    public let outcome: String
    public let skipReason: String?, errorCode: String?, errorMessage: String?, note: String?
    public let bytesBefore: Int64?, bytesAfter: Int64?
    public let branch: String?, headSha: String?
    init(_ r: Row) {
        id = r.text("id"); runId = r.text("run_id"); position = r.intValue("position"); targetId = r.string("target_id"); worktreeAuditId = r.string("worktree_audit_id")
        path = r.text("path"); displayPath = r.text("display_path"); action = r.text("action"); argv = JSON.decode(r.string("argv"), as: [String].self); groupKey = r.text("group_key")
        estimatedBytes = r.int("estimated_bytes") ?? 0; outcome = r.text("outcome"); skipReason = r.string("skip_reason"); errorCode = r.string("error_code")
        errorMessage = r.string("error_message"); note = r.string("note"); bytesBefore = r.int("bytes_before"); bytesAfter = r.int("bytes_after"); branch = r.string("branch"); headSha = r.string("head_sha")
    }
    /// Measured recovery for this item: what was there before minus what is left.
    public var verifiedBytes: Int64? { guard let b = bytesBefore, let a = bytesAfter else { return nil }; return max(0, b - a) }
}

/// Cleanup runs: draft → confirmed → running → succeeded | partial | failed.
/// Business rule 3: use the owning tool when available, record a result for
/// every target, carry on only with items that do not depend on a failure, and
/// measure the space again afterwards.
public enum Cleanup {
    /// How long a review stays valid. Fixed in release builds; debug and
    /// Profile builds may shorten it for tests (`-KosaReviewTTL`, AppModel).
    public nonisolated(unsafe) static var draftTTL: TimeInterval = 15 * 60

    /// Legal transitions. Anything else is refused.
    public static let transitions: [String: Set<String>] = [
        "draft": ["confirmed", "expired", "cancelled"],
        "confirmed": ["running"],
        "running": ["succeeded", "partial", "failed", "interrupted"],
    ]
    public static func canTransition(_ from: String, _ to: String) -> Bool { transitions[from]?.contains(to) ?? false }

    struct PlannedItem { let position: Int; let targetId: String; let path: String; let display: String; let action: String; let argv: [String]?; let group: String; let bytes: Int64 }

    /// What the owner reviewed, item by item, in order. Confirming a different plan is impossible.
    static func planHash(_ items: [(Int, String, String, [String]?)]) -> String {
        sha256(items.map { "\($0.0)|\($0.1)|\($0.2)|\($0.3?.joined(separator: " ") ?? "")" }.joined(separator: "\n"))
    }

    static func plan(_ t: Target, _ position: Int) -> PlannedItem {
        if var argv = t.cleanupArgv {
            // T-030: a per-item command names its item, taken from the target (tool://<tool>/<item>).
            if argv.contains(Rules.itemToken) { argv = Rules.argv(argv, item: t.toolItem ?? "") }
            return PlannedItem(position: position, targetId: t.id, path: t.canonicalPath, display: t.displayPath, action: "tool_command", argv: argv, group: "tool:" + argv[0], bytes: t.sizeBytes)
        }
        // T-040 (D-3 c): an item for the owner's judgement is held, not deleted, so it can be put back.
        let action = t.classification == .review ? "hold" : (t.isSingleFile ? "remove_file" : "remove_tree")
        return PlannedItem(position: position, targetId: t.id, path: t.canonicalPath, display: t.displayPath, action: action, argv: nil, group: "path:" + t.id, bytes: t.sizeBytes)
    }

    public static func createDraft(_ s: Services, scanId: String, idempotencyKey: String) throws -> String {
        guard idempotencyKey.range(of: #"^[\w-]{8,64}$"#, options: .regularExpression) != nil else { throw KosaError("bad_request", "Something went wrong preparing the review. Try again.") }
        if let dup = try s.db.one("SELECT id FROM cleanup_runs WHERE idempotency_key = ?", idempotencyKey) { return dup.text("id") }
        guard let scan = try Scanner.scan(s.db, scanId) else { throw KosaError("not_found", "That scan no longer exists.") }
        guard scan.isFresh() else { throw KosaError("scan_expired", "This scan is more than a day old. Scan again so the review shows what is on disk now.") }
        let chosen = try Scanner.targets(s.db, scanId: scanId).filter { $0.selected && $0.classification != .protected }
        guard !chosen.isEmpty else { throw KosaError("nothing_selected", "Select at least one river or lake to review.") }
        let items = chosen.enumerated().map { plan($1, $0) }
        let id = ID.make()
        try s.db.transaction {
            try s.db.run("INSERT INTO cleanup_runs (id, scan_id, kind, status, plan_hash, idempotency_key, estimated_bytes, created_at, tz_name, free_metric) VALUES (?, ?, 'cache', 'draft', ?, ?, ?, ?, ?, 'available')",
                         id, scanId, planHash(items.map { ($0.position, $0.action, $0.path, $0.argv) }), idempotencyKey, items.reduce(0) { $0 + $1.bytes }, Stamp.nowIso(), TimeZone.current.identifier)
            for it in items {
                try s.db.run("INSERT INTO cleanup_run_items (id, run_id, position, target_id, path, display_path, action, argv, group_key, estimated_bytes) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                             ID.make(), id, it.position, it.targetId, it.path, it.display, it.action, it.argv.map { JSON.encode($0) }, it.group, it.bytes)
            }
        }
        AuditLog.record(s.db, correlation: id, event: "run.drafted", subjectType: "run", subjectId: id, detail: ["items": "\(items.count)"], home: s.config.home)
        return id
    }

    public static func run(_ db: Database, _ id: String) throws -> CleanupRun? { try db.one("SELECT * FROM cleanup_runs WHERE id = ?", id).map(CleanupRun.init) }
    public static func items(_ db: Database, runId: String) throws -> [RunItem] { try db.all("SELECT * FROM cleanup_run_items WHERE run_id = ? ORDER BY position", runId).map(RunItem.init) }

    /// Whether confirming this run needs the owner's Mac password or Touch ID.
    /// Owner decision, 2026-10-11: not for runs made only of "safe" items, which
    /// are regenerable (rebuilt or downloaded again), so the itemised review and
    /// Confirm are enough. A run with any "review" item does. Protected items can
    /// never be in a run. Worktree removal always asks (AppModel.removeWorktree).
    public static func requiresOwnerAuthentication(_ db: Database, runId: String) throws -> Bool {
        let row = try db.one("""
            SELECT COUNT(*) AS n FROM cleanup_run_items i JOIN cleanup_targets t ON t.id = i.target_id
            WHERE i.run_id = ? AND t.classification <> 'safe'
            """, runId)
        return (row?.int("n") ?? 1) > 0
    }

    /// Targets of a scan that a cleanup has already dealt with, keyed by target
    /// id: removed, already gone, or the owning tool freed nothing. Their sizes
    /// in the scan are out of date, so they cannot be selected again
    /// (Scanner.setSelected) until a new scan measures them afresh.
    public static func settled(_ db: Database, scanId: String) throws -> [String: RunItem] {
        let rows = try db.all("""
            SELECT i.* FROM cleanup_run_items i JOIN cleanup_runs r ON r.id = i.run_id
            WHERE r.scan_id = ? AND i.target_id IS NOT NULL
              AND (i.outcome IN ('removed', 'held') OR (i.outcome = 'skipped' AND i.skip_reason IN ('missing', 'nothing_freed')))
            ORDER BY i.finished_at
            """, scanId)
        return Dictionary(rows.map(RunItem.init).compactMap { i in i.targetId.map { ($0, i) } }, uniquingKeysWith: { _, last in last })
    }

    /// Marks a stale draft expired and returns the current run.
    public static func expireIfStale(_ db: Database, _ run: CleanupRun, now: Date = Date()) throws -> CleanupRun {
        guard run.status == "draft", let created = Stamp.parse(run.createdAt), now.timeIntervalSince(created) > draftTTL else { return run }
        try db.run("UPDATE cleanup_runs SET status = 'expired' WHERE id = ? AND status = 'draft'", run.id)
        return try self.run(db, run.id) ?? run
    }

    /// Confirms exactly the plan that was reviewed. Repeated confirmation is a no-op.
    public static func confirm(_ s: Services, runId: String, planHash submitted: String, now: Date = Date()) throws -> CleanupRun {
        guard var run = try run(s.db, runId) else { throw KosaError("not_found", "That cleanup no longer exists.") }
        run = try expireIfStale(s.db, run, now: now)
        if ["confirmed", "running", "succeeded", "partial", "failed"].contains(run.status) { return run }
        if run.status == "expired" { throw KosaError("draft_expired", "This review is more than 15 minutes old. Review the selection again so the paths are current.") }
        guard run.status == "draft" else { throw KosaError("bad_state", "This cleanup is \(run.status) and cannot be confirmed.") }
        let items = try items(s.db, runId: runId)
        guard submitted == run.planHash, planHash(items.map { ($0.position, $0.action, $0.path, $0.argv) }) == run.planHash else {
            throw KosaError("plan_changed", "The plan you confirmed is not the one on record. Review it again.")
        }
        guard let scan = try Scanner.scan(s.db, run.scanId), scan.isFresh(now: now) else { throw KosaError("scan_expired", "The scan behind this review is out of date. Scan again.") }
        do {
            try s.db.run("UPDATE cleanup_runs SET status = 'confirmed', confirmed_at = ? WHERE id = ? AND status = 'draft' AND plan_hash = ?", Stamp.nowIso(), runId, submitted)
        } catch let e as DatabaseError where e.isConstraint {
            throw KosaError("run_in_progress", "Another cleanup is still running. Wait for it to finish.")
        }
        AuditLog.record(s.db, correlation: runId, event: "run.confirmed", subjectType: "run", subjectId: runId, detail: ["plan_hash": submitted], home: s.config.home)
        return try self.run(s.db, runId)!
    }

    public static func cancel(_ s: Services, runId: String) throws {
        guard try s.db.run("UPDATE cleanup_runs SET status = 'cancelled' WHERE id = ? AND status = 'draft'", runId) > 0 else {
            throw KosaError("bad_state", "Only a cleanup that has not started can be cancelled.")
        }
    }

    /// "Stop after the current item": recorded on the run; the executor checks it between items.
    public static func requestStop(_ s: Services, runId: String) throws {
        try s.db.run("UPDATE cleanup_runs SET stop_requested = 1 WHERE id = ? AND status IN ('confirmed','running')", runId)
    }

    /// Executes a confirmed cache run. Each outcome is committed before the next item starts.
    public static func execute(_ s: Services, runId: String) async {
        guard let run = try? run(s.db, runId), run.status == "confirmed" else { return }
        let log = s.log.with(correlation: runId)
        let freeBefore = try? await s.volumes.primary().free
        _ = try? s.db.run("UPDATE cleanup_runs SET status = 'running', started_at = ?, free_before = ? WHERE id = ? AND status = 'confirmed'", Stamp.nowIso(), freeBefore, runId)
        let rules = (try? Rules.active(s.db)) ?? []
        var failedGroups = Set<String>()
        let home = s.config.home
        func finish(_ id: String, _ outcome: String, skip: String? = nil, code: String? = nil, message: String? = nil, note: String? = nil, before: Int64? = nil, after: Int64? = nil) {
            _ = try? s.db.run("""
                UPDATE cleanup_run_items SET outcome = ?, skip_reason = ?, error_code = ?, error_message = ?, note = ?, bytes_before = ?, bytes_after = ?, finished_at = ?
                WHERE id = ? AND outcome IN ('pending','running')
                """, outcome, skip, code, message.map { $0.replacingOccurrences(of: home, with: "~") }, note, before, after, Stamp.nowIso(), id)
        }

        for it in (try? items(s.db, runId: runId)) ?? [] {
            if (try? self.run(s.db, runId))?.stopRequested == true { finish(it.id, "skipped", skip: "stopped", message: "You stopped the cleanup before this item."); continue }
            _ = try? s.db.run("UPDATE cleanup_run_items SET outcome = 'running', started_at = ? WHERE id = ? AND outcome = 'pending'", Stamp.nowIso(), it.id)
            if failedGroups.contains(it.groupKey) { finish(it.id, "skipped", skip: "depends_on_failed", message: "An earlier item using the same tool failed, so this one was not attempted."); continue }
            guard let row = try? s.db.one("SELECT t.*, r.cleanup_argv, r.rule_key, r.version AS rule_version FROM cleanup_targets t LEFT JOIN safety_rules r ON r.id = t.rule_id WHERE t.id = ?", it.targetId ?? ""),
                  case let target = Target(row), target.classification != .protected else { finish(it.id, "skipped", skip: "protected", message: "Protected items are never removed."); continue }
            do {
                if target.targetType == "tool" {
                    guard let argv = it.argv, Rules.isAllowListed(argv, in: rules) else { throw KosaError("not_allowlisted", "That command is not on the allow-list.") }
                    // Measured again immediately before acting: if the tool stopped (or
                    // the item went) since the scan, nothing is run and the item is
                    // skipped with a plain reason. Measured again after, so "removed"
                    // always means the tool's own figure went down or the item is gone.
                    guard let before = await toolBytes(s, target) else {
                        finish(it.id, "skipped", skip: "tool_not_running", code: "tool_not_running",
                               message: "\(target.ownerTool) isn’t running (or didn’t answer), so this was left alone. Start \(target.ownerTool), then scan and clean again.",
                               before: 0, after: 0)
                        continue
                    }
                    try await s.tools.run(argv, target: target.canonicalPath)
                    let after = await toolBytes(s, target)
                    if let after, before > 0, after >= before {
                        finish(it.id, "skipped", skip: "nothing_freed", code: "nothing_freed",
                               message: "\(target.ownerTool) ran its own cleanup but kept these, so nothing was freed.", before: before, after: after)
                        continue
                    }
                    finish(it.id, "removed", before: before, after: after)
                    continue
                }
                switch PathSafety.revalidate(target.canonicalPath, allowedRoot: target.allowedRoot) {
                case .failure(let e) where e.failure == .missing:
                    finish(it.id, "skipped", skip: "missing", code: "missing", message: "It was already gone when cleanup reached it.", before: 0, after: 0); continue
                case .failure(let e) where e.failure == .cloudStorage:
                    finish(it.id, "skipped", skip: "cloud_storage", code: "cloud_storage", message: "It is inside iCloud or a cloud storage app, where removing a file deletes it from the cloud, so it was left alone."); continue
                case .failure(let e) where e.failure == .needsFullDiskAccess:
                    failedGroups.insert(it.groupKey)
                    finish(it.id, "failed", code: "needs_full_disk_access", message: "macOS denied access. Give Kośarakṣaka Full Disk Access in System Settings › Privacy & Security, then retry."); continue
                case .failure(let e) where e.failure == .permissionDenied:
                    failedGroups.insert(it.groupKey)
                    finish(it.id, "failed", code: "permission_denied", message: "The folder’s permissions do not let you change it. Full Disk Access would not help; check its owner and permissions in Finder’s Get Info."); continue
                case .failure(let e):
                    finish(it.id, "skipped", skip: e.failure.rawValue, code: e.failure.rawValue, message: "The path changed since the scan, so it was left alone. Scan again to review it."); continue
                case .success: break
                }
                // T-039: nothing may have files open here. COUPLED to a private
                // API through RealInUseProbe (System.swift), which answers
                // .unknown rather than guessing when it cannot tell.
                var note: String? = nil
                switch s.inUse.holders(of: target.canonicalPath, tool: target.ownerTool) {
                case .inUse(_, let names):
                    finish(it.id, "skipped", skip: "in_use", code: "in_use",
                           message: "\(names.prefix(3).joined(separator: ", ")) has files open here. Try again after it finishes.")
                    continue
                case .unknown where target.classification == .review:
                    finish(it.id, "skipped", skip: "in_use_unknown", code: "in_use_unknown",
                           message: "Kośarakṣaka could not check whether anything has files open here, so this item for your judgement was left alone.")
                    continue
                case .unknown:
                    note = "Could not check whether anything had files open here."
                case .free: break
                }
                let before = s.measure(target.canonicalPath).bytes
                if it.action == "tool_command", let argv = it.argv {
                    guard Rules.isAllowListed(argv, in: rules) else { throw KosaError("not_allowlisted", "That command is not on the allow-list.") }
                    if await s.tools.available(argv[0]) { try await s.tools.run(argv, target: target.canonicalPath) }
                    else { try FileManager.default.removeItem(atPath: target.canonicalPath); note = [note, "\(argv[0]) is not installed, so the cache folder was removed directly."].compactMap { $0 }.joined(separator: " ") }
                } else if it.action == "hold" {
                    // T-040: renamed into the holding area (same volume only; see
                    // the COUPLED note on Holding). Held bytes are not freed yet,
                    // so they are not counted as freed (after = before).
                    if try Holding.hold(s, runId: runId, runItemId: it.id, position: it.position, path: target.canonicalPath, bytes: before) != nil {
                        finish(it.id, "held", note: [note, "Held for 7 days; space is not freed until you purge it."].compactMap { $0 }.joined(separator: " "), before: before, after: before)
                        continue
                    }
                    try FileManager.default.removeItem(atPath: target.canonicalPath)
                    note = [note, "It is on another volume than the holding area, so it was removed instead of held."].compactMap { $0 }.joined(separator: " ")
                } else {
                    // removeItem never follows symbolic links: a link inside the tree is removed, its destination is not touched.
                    try FileManager.default.removeItem(atPath: target.canonicalPath)
                }
                let after: Int64 = FileManager.default.fileExists(atPath: target.canonicalPath) ? s.measure(target.canonicalPath).bytes : 0
                // A tool's own cleanup can succeed and still keep everything (it decides
                // what is reclaimable). That is reported as such, never as "removed".
                if it.action == "tool_command", note == nil, before > 0, after >= before {
                    finish(it.id, "skipped", skip: "nothing_freed", code: "nothing_freed",
                           message: "\(target.ownerTool) ran its own cleanup but kept these files, so nothing was freed.", before: before, after: after)
                    continue
                }
                finish(it.id, "removed", note: note, before: before, after: after)
            } catch {
                failedGroups.insert(it.groupKey)
                let ns = error as NSError
                let underlying = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
                let privacy = underlying == Int(EPERM)
                let denied = privacy || ns.code == NSFileWriteNoPermissionError || ns.code == NSFileReadNoPermissionError || underlying == Int(EACCES)
                let after: Int64? = target.targetType == "path" && FileManager.default.fileExists(atPath: target.canonicalPath) ? s.measure(target.canonicalPath).bytes : nil
                let code = privacy ? "needs_full_disk_access" : denied ? "permission_denied" : ((error as? ProcessError)?.code.rawValue ?? (error as? KosaError)?.code ?? "error")
                let message = privacy ? "macOS denied access to part of this folder. Give Kośarakṣaka Full Disk Access in System Settings › Privacy & Security, then retry."
                    : denied ? "Part of this folder’s permissions do not let you remove it. Full Disk Access would not help; check its owner and permissions in Finder’s Get Info."
                    : error.localizedDescription
                finish(it.id, "failed", code: code, message: String(message.prefix(500)), before: target.sizeBytes, after: after.map { $0 } ?? target.sizeBytes)
                log.warn("item failed", ["item": it.id, "code": code])
            }
        }
        let done = (try? items(s.db, runId: runId)) ?? []
        let removed = done.filter { $0.outcome == "removed" || $0.outcome == "held" }.count
        let verified = done.reduce(Int64(0)) { $0 + ($1.verifiedBytes ?? 0) }
        let freeAfter = try? await s.volumes.primary().free
        let status = removed == done.count ? "succeeded" : removed > 0 ? "partial" : "failed"
        let delta = freeAfter.flatMap { a in freeBefore.map { a - $0 } }
        let finished = Date()
        _ = try? s.db.transaction {
            try s.db.run("UPDATE cleanup_runs SET status = ?, finished_at = ?, free_after = ?, verified_bytes = ?, removed_bytes = ?, free_delta_now = ? WHERE id = ? AND status = 'running'",
                         status, Stamp.iso(finished), freeAfter, verified, verified, delta, runId)
            // Two later measurements of free space (T-014), once macOS has had time to settle.
            if removed > 0 {
                for (label, after) in Self.settleDelays {
                    try s.db.run("INSERT OR IGNORE INTO run_remeasures (id, run_id, label, due_at) VALUES (?, ?, ?, ?)", ID.make(), runId, label, Stamp.iso(finished.addingTimeInterval(after)))
                }
            }
            // What was removed can no longer be selected; failed items stay selected so a retry is one step.
            try s.db.run("UPDATE cleanup_targets SET selected = 0 WHERE id IN (SELECT target_id FROM cleanup_run_items WHERE run_id = ? AND outcome IN ('removed','skipped','held'))", runId)
        }
        AuditLog.record(s.db, correlation: runId, event: "run.finished", subjectType: "run", subjectId: runId, detail: ["status": status, "verified": "\(verified)", "removed": "\(removed)", "total": "\(done.count)"], home: home)
        log.info("run finished", ["status": status, "verified": "\(verified)"])
    }

    /// What a tool target holds now, from the tool's own report: Docker's
    /// figure for its kind, one listed item's size (0 once it is gone), or the
    /// whole listing's total. Nil when the tool did not answer.
    static func toolBytes(_ s: Services, _ t: Target) async -> Int64? {
        if t.canonicalPath.hasPrefix("tool://docker/") {
            guard let u = try? await s.tools.dockerUsage() else { return nil }
            return Scanner.dockerBytes(u, t.ruleKey) ?? 0
        }
        guard let key = t.ruleKey, let items = try? await s.tools.items(key) else { return nil }
        let home = s.config.home
        func size(_ it: ToolItem) -> Int64 {
            it.bytes ?? it.path.flatMap { PathSafety.isWithin(root: home, $0) ? s.measure($0).bytes : nil } ?? 0
        }
        if let item = t.toolItem, t.cleanupArgv?.contains(Rules.itemToken) == true {
            return items.first { $0.name == item }.map(size) ?? 0
        }
        return items.map(size).reduce(0, +)
    }

    // MARK: Settling (T-014)

    /// When free space is measured again after a run: a target, not a promise
    /// (background work is deferred on battery, and the Mac may sleep).
    public static let settleDelays: [(label: String, after: TimeInterval)] = [("settle_short", 45 * 60), ("settle_day", 24 * 3600)]
    /// A measurement more than this late is skipped: it would say nothing about the run.
    public static let settleGiveUp: TimeInterval = 7 * 86400

    public struct Remeasure: Sendable, Equatable {
        public let label: String, status: String
        public let dueAt: String, measuredAt: String?, freeBytes: Int64?
        init(_ r: Row) { label = r.text("label"); status = r.text("status"); dueAt = r.text("due_at"); measuredAt = r.string("measured_at"); freeBytes = r.int("free_bytes") }
    }

    /// Every run's re-measures, by run (the table is small: two rows per run).
    public static func remeasuresByRun(_ db: Database) throws -> [String: [Remeasure]] {
        Dictionary(grouping: try db.all("SELECT * FROM run_remeasures ORDER BY due_at").map { ($0.text("run_id"), Remeasure($0)) }, by: \.0).mapValues { $0.map(\.1) }
    }

    public static func remeasures(_ db: Database, runId: String) throws -> [Remeasure] {
        try db.all("SELECT * FROM run_remeasures WHERE run_id = ? ORDER BY due_at", runId).map(Remeasure.init)
    }

    /// Free space change once settled: the first completed re-measure minus free space before the run.
    public static func settledDelta(_ run: CleanupRun, _ measures: [Remeasure], label: String = "settle_short") -> Int64? {
        guard let before = run.freeBefore, let m = measures.first(where: { $0.label == label && $0.status == "done" }), let free = m.freeBytes else { return nil }
        return free - before
    }

    /// Measures free space for every re-measure that is due and marks it done;
    /// one too late is skipped. Safe to call any number of times, from the app
    /// or the background agent (see migration 0009): each row is written once.
    /// Returns how many rows this call wrote.
    @discardableResult
    public static func remeasureDue(_ s: Services, now: Date = Date()) async -> Int {
        guard let due = try? s.db.all("SELECT * FROM run_remeasures WHERE status = 'pending' AND due_at <= ? ORDER BY due_at", Stamp.iso(now)), !due.isEmpty else { return 0 }
        var written = 0
        var free: Int64?
        for row in due {
            let id = row.text("id")
            if let d = Stamp.parse(row.text("due_at")), now.timeIntervalSince(d) > settleGiveUp {
                written += (try? s.db.run("UPDATE run_remeasures SET status = 'skipped' WHERE id = ? AND status = 'pending'", id)) ?? 0
                continue
            }
            if free == nil { free = try? await s.volumes.primary().free }
            guard let free else { return written }
            written += (try? s.db.run("UPDATE run_remeasures SET status = 'done', measured_at = ?, free_bytes = ? WHERE id = ? AND status = 'pending'", Stamp.iso(now), free, id)) ?? 0
        }
        return written
    }

    /// Why the free space grew by less than what was removed, most likely first
    /// (T-014). Only asked when the change is under 80% of what was removed.
    public enum ShortfallReason: String, Sendable, CaseIterable { case snapshot, clones, openFiles = "open_files", trash }
    public static func shortfallReasons(removed: Int64?, delta: Int64?, snapshotsPresent: Bool?, cloneSharedBytes: Int64?) -> [ShortfallReason] {
        guard let removed, removed > 0, let delta, Double(delta) < 0.8 * Double(removed) else { return [] }
        var out: [ShortfallReason] = []
        if snapshotsPresent == true { out.append(.snapshot) }
        if (cloneSharedBytes ?? 0) > 0 { out.append(.clones) }
        // Whether files were open is not known until the in-use probe exists (T-039).
        out.append(.openFiles)
        out.append(.trash)
        return out
    }

    public static func history(_ db: Database, limit: Int = 100) throws -> [CleanupRun] {
        try db.all("SELECT * FROM cleanup_runs WHERE status NOT IN ('draft','cancelled','expired') ORDER BY created_at DESC LIMIT ?", limit).map(CleanupRun.init)
    }
    public static func active(_ db: Database) throws -> CleanupRun? {
        try db.one("SELECT * FROM cleanup_runs WHERE status IN ('confirmed','running') ORDER BY created_at DESC LIMIT 1").map(CleanupRun.init)
    }

    /// CSV report. Cells a spreadsheet would treat as a formula are neutralised.
    public static func csvCell(_ v: String?) -> String {
        var s = v ?? ""
        if let f = s.first, "=+-@\t\r".contains(f) { s = "'" + s }
        return s.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }
    public static func csv(_ run: CleanupRun, _ items: [RunItem], remeasures: [Remeasure] = []) -> String {
        var rows = [["position", "path", "action", "outcome", "reason", "estimated_bytes", "bytes_before", "bytes_after", "verified_bytes", "message"]]
        for i in items {
            rows.append(["\(i.position + 1)", i.displayPath, i.action, i.outcome, i.skipReason ?? i.errorCode ?? "", "\(i.estimatedBytes)", i.bytesBefore.map { "\($0)" } ?? "",
                         i.bytesAfter.map { "\($0)" } ?? "", i.verifiedBytes.map { "\($0)" } ?? "", i.errorMessage ?? i.note ?? ""])
        }
        rows.append([])
        rows.append(["run", run.id, "status", run.status, "free_before", run.freeBefore.map { "\($0)" } ?? "", "free_after", run.freeAfter.map { "\($0)" } ?? "", "verified_bytes", run.verifiedBytes.map { "\($0)" } ?? ""])
        rows.append(["removed_bytes", run.removedBytes.map { "\($0)" } ?? "", "free_delta_now", run.freeDeltaNow.map { "\($0)" } ?? "",
                     "settled_short", settledDelta(run, remeasures, label: "settle_short").map { "\($0)" } ?? "",
                     "settled_day", settledDelta(run, remeasures, label: "settle_day").map { "\($0)" } ?? ""])
        return rows.map { $0.map(csvCell).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
}
