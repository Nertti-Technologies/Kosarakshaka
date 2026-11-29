import Foundation

public struct StartupItem: Sendable, Identifiable, Equatable {
    public let id: String, domain: String, label: String, plistPath: String?, program: String?, signer: String
    public let loaded: Bool, disabled: Bool, actionable: Bool, observedAt: String
    init(_ r: Row) {
        id = r.text("id"); domain = r.text("domain"); label = r.text("label"); plistPath = r.string("plist_path"); program = r.string("program"); signer = r.text("signer")
        loaded = r.bool("loaded"); disabled = r.bool("disabled"); actionable = r.bool("actionable"); observedAt = r.text("observed_at")
    }
}

public struct OptimizationChange: Sendable, Identifiable, Equatable {
    public let id: String, kind: String, subject: String, outcome: String, errorMessage: String?, createdAt: String
    init(_ r: Row) { id = r.text("id"); kind = r.text("kind"); subject = r.text("subject"); outcome = r.text("outcome"); errorMessage = r.string("error_message"); createdAt = r.text("created_at") }
}

/// Optimise: a startup-items audit with reversible disable/enable, and
/// reversible Time Machine / Spotlight exclusions for regenerable folders.
/// Nothing here deletes anything; every change is logged append-only and
/// re-read afterwards.
public enum Optimize {
    public static let monitorLabel = "app.kosarakshaka.monitor"

    public static func auditStartupItems(_ s: Services) async throws -> String {
        let items = try await s.launchd.list()
        let auditId = ID.make()
        try s.db.transaction {
            for i in items {
                // Only the owner's own, non-Apple agents can be switched; the app's monitor is managed on its own screen.
                let actionable = i.domain == "user_agent" && i.signer != "apple" && !i.label.hasPrefix("com.apple.") && i.label != monitorLabel
                try s.db.run("INSERT OR IGNORE INTO startup_items (id, audit_id, domain, label, plist_path, program, signer, loaded, disabled, actionable, observed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                             ID.make(), auditId, i.domain, i.label, i.plist.map { PathSafety.display($0, home: s.config.home) }, i.program, i.signer, i.loaded, i.disabled, actionable, Stamp.nowIso())
            }
        }
        return auditId
    }

    public static func latestStartupItems(_ db: Database) throws -> [StartupItem] {
        guard let last = try db.one("SELECT audit_id FROM startup_items ORDER BY observed_at DESC LIMIT 1") else { return [] }
        return try db.all("SELECT * FROM startup_items WHERE audit_id = ? ORDER BY domain, label", last.text("audit_id")).map(StartupItem.init)
    }

    /// Disables or re-enables a user agent. Repeating the same change is a recorded no-op.
    @discardableResult
    public static func toggle(_ s: Services, itemId: String, disable: Bool, idempotencyKey: String) async throws -> String {
        guard let row = try s.db.one("SELECT * FROM startup_items WHERE id = ?", itemId) else { throw KosaError("not_found", "That startup item is not in the latest audit.") }
        let item = StartupItem(row)
        guard item.actionable else { throw KosaError("not_actionable", "This item needs administrator rights or belongs to macOS, so Kośarakṣaka does not change it.") }
        if let dup = try s.db.one("SELECT id FROM optimization_changes WHERE idempotency_key = ?", idempotencyKey) { return dup.text("id") }
        var outcome = "applied", err: String? = nil, argv: [String]? = nil, verified: String? = nil
        if try await s.launchd.isDisabled(item.label) == disable { outcome = "skipped" }
        else {
            do { argv = try await s.launchd.setDisabled(item.label, disable); verified = try await s.launchd.isDisabled(item.label) ? "disabled" : "enabled" }
            catch { outcome = "failed"; err = String(error.localizedDescription.prefix(300)) }
        }
        let prev = try s.db.one("SELECT id FROM optimization_changes WHERE subject = ? AND outcome = 'applied' ORDER BY created_at DESC LIMIT 1", item.label)
        let id = ID.make()
        try s.db.run("INSERT INTO optimization_changes (id, kind, subject, argv, outcome, error_message, reverts_change_id, verified_state, idempotency_key, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                     id, disable ? "launchd_disable" : "launchd_enable", item.label, argv.map { JSON.encode($0) }, outcome, err, disable ? nil : prev?.string("id"), verified, idempotencyKey, Stamp.nowIso())
        if outcome == "applied" { try s.db.run("UPDATE startup_items SET disabled = ?, loaded = ? WHERE id = ?", disable, !disable, item.id) }
        AuditLog.record(s.db, correlation: id, event: disable ? "startup.disable" : "startup.enable", subjectType: "startup_item", subjectId: item.label, detail: ["outcome": outcome], home: s.config.home)
        if outcome == "failed" { throw KosaError("launchctl_failed", "launchctl could not change \(item.label): \(err ?? "")") }
        return id
    }

    public struct ExclusionResult: Sendable, Equatable { public let path: String; public let outcome: String; public let reason: String? }

    /// Applies or reverts Time Machine and Spotlight exclusions for regenerable targets from a scan.
    public static func setExclusions(_ s: Services, targetIds: [String], exclude: Bool, idempotencyKey: String) async throws -> [ExclusionResult] {
        var results: [ExclusionResult] = []
        for (n, tid) in targetIds.prefix(200).enumerated() {
            guard let row = try s.db.one("SELECT t.*, NULL AS cleanup_argv, NULL AS rule_key, NULL AS rule_version FROM cleanup_targets t WHERE t.id = ? AND t.target_type = 'path' AND t.classification IN ('safe','review')", tid) else {
                throw KosaError("not_found", "Only regenerable folders from a scan can be excluded.")
            }
            let t = Target(row)
            let key = "\(idempotencyKey)-\(n)"
            if try s.db.one("SELECT 1 FROM optimization_changes WHERE idempotency_key = ?", key + "-tm") != nil { continue }
            guard case .success(let isDir) = PathSafety.revalidate(t.canonicalPath, allowedRoot: t.allowedRoot) else { results.append(.init(path: t.displayPath, outcome: "skipped", reason: "missing or changed")); continue }
            var tm = "applied", tmErr: String? = nil, tmArgv: [String]? = nil
            do { tmArgv = try await s.backups.setExcluded(t.canonicalPath, exclude); if try await s.backups.isExcluded(t.canonicalPath) != exclude { tm = "failed" } }
            catch { tm = "failed"; tmErr = String(error.localizedDescription.prefix(300)) }
            // Spotlight: a marker file this app creates and later removes. Folders only.
            var sp = "skipped", spErr: String? = nil
            if isDir {
                let marker = (t.canonicalPath as NSString).appendingPathComponent(".metadata_never_index")
                do { if exclude { try Data().write(to: URL(fileURLWithPath: marker)) } else if FileManager.default.fileExists(atPath: marker) { try FileManager.default.removeItem(atPath: marker) }; sp = "applied" }
                catch { sp = "failed"; spErr = String(error.localizedDescription.prefix(300)) }
            }
            try s.db.run("INSERT INTO optimization_changes (id, kind, subject, argv, outcome, error_message, verified_state, idempotency_key, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                         ID.make(), exclude ? "tm_exclude" : "tm_include", t.canonicalPath, tmArgv.map { JSON.encode($0) }, tm, tmErr, exclude ? "excluded" : "included", key + "-tm", Stamp.nowIso())
            try s.db.run("INSERT INTO optimization_changes (id, kind, subject, outcome, error_message, idempotency_key, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         ID.make(), exclude ? "spotlight_exclude" : "spotlight_include", t.canonicalPath, sp, spErr, key + "-sp", Stamp.nowIso())
            results.append(.init(path: t.displayPath, outcome: tm == "applied" ? "applied" : "failed", reason: tmErr ?? spErr))
        }
        AuditLog.record(s.db, correlation: idempotencyKey, event: exclude ? "exclusions.applied" : "exclusions.reverted", detail: ["count": "\(results.count)"], home: s.config.home)
        return results
    }

    /// Paths currently excluded, derived from the latest applied change per path (no status column to drift).
    /// Insertion order (rowid) decides "latest": two changes can share a millisecond timestamp.
    public static func excludedPaths(_ db: Database) throws -> Set<String> {
        let rows = try db.all("""
            SELECT c.subject, c.kind FROM optimization_changes c
            WHERE c.kind IN ('tm_exclude','tm_include') AND c.outcome = 'applied'
              AND c.rowid = (SELECT MAX(rowid) FROM optimization_changes x WHERE x.subject = c.subject AND x.kind IN ('tm_exclude','tm_include') AND x.outcome = 'applied')
            """)
        return Set(rows.filter { $0.text("kind") == "tm_exclude" }.map { $0.text("subject") })
    }

    public static func recentChanges(_ db: Database, limit: Int = 30) throws -> [OptimizationChange] {
        try db.all("SELECT * FROM optimization_changes ORDER BY created_at DESC LIMIT ?", limit).map(OptimizationChange.init)
    }
}
