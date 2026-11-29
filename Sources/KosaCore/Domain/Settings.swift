import Foundation

public enum ExplanationLevel: String, Sendable, CaseIterable, Codable { case plain, detailed, raw }

public struct AppSettings: Sendable, Equatable {
    public var explanationLevel: ExplanationLevel
    public var projectRoots: [String]
    public var integrationRef: String
    public var lakeThresholdGB: Double
    public var tzName: String
    public init(explanationLevel: ExplanationLevel, projectRoots: [String], integrationRef: String, lakeThresholdGB: Double, tzName: String) {
        self.explanationLevel = explanationLevel; self.projectRoots = projectRoots; self.integrationRef = integrationRef; self.lakeThresholdGB = lakeThresholdGB; self.tzName = tzName
    }
}

public enum SettingsStore {
    public static func ensure(_ db: Database) throws {
        try db.run("INSERT OR IGNORE INTO settings (id, tz_name, updated_at) VALUES (1, ?, ?)", TimeZone.current.identifier, Stamp.nowIso())
        try db.run("INSERT OR IGNORE INTO monitor_settings (id, tz_name, updated_at) VALUES (1, ?, ?)", TimeZone.current.identifier, Stamp.nowIso())
    }

    public static func load(_ db: Database) throws -> AppSettings {
        guard let r = try db.one("SELECT * FROM settings WHERE id = 1") else { throw KosaError("no_settings", "Settings are missing.") }
        return AppSettings(explanationLevel: ExplanationLevel(rawValue: r.text("explanation_level")) ?? .detailed,
                           projectRoots: JSON.decode(r.string("project_roots"), as: [String].self) ?? ["~/Code"],
                           integrationRef: r.text("integration_ref"), lakeThresholdGB: r.double("lake_threshold_gb") ?? 5, tzName: r.text("tz_name"))
    }

    /// Validates on the way in; the CHECK constraints back this up.
    public static func save(_ db: Database, _ s: AppSettings) throws {
        let roots = s.projectRoots.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard roots.count <= 20, roots.allSatisfy({ ($0.hasPrefix("~/") || $0 == "~") && $0.count <= 300 && !$0.contains("..") }) else {
            throw KosaError("bad_roots", "Project folders must be inside your home folder, written like ~/Code, without “..”.")
        }
        if let cloud = roots.first(where: { r in PathSafety.fileProviderRoots.contains { PathSafety.isWithin(root: $0, r) } }) {
            throw KosaError("bad_roots", "\(cloud) is kept in iCloud or a cloud storage app. Its files may exist only in the cloud, where removing them would delete them, so it cannot be a project folder.")
        }
        let ref = s.integrationRef.trimmingCharacters(in: .whitespaces)
        guard !ref.isEmpty, ref.count <= 200, ref.range(of: #"^[\w./-]+$"#, options: .regularExpression) != nil, !ref.hasPrefix("-") else {
            throw KosaError("bad_ref", "The integration branch must be a git ref like origin/main.")
        }
        guard (0.5...500).contains(s.lakeThresholdGB) else { throw KosaError("bad_threshold", "The lake size must be between 0.5 and 500 GB.") }
        guard TimeZone.isValidIdentifier(s.tzName) else { throw KosaError("bad_tz", "Choose a valid time zone.") }
        try db.run("UPDATE settings SET explanation_level = ?, project_roots = ?, integration_ref = ?, lake_threshold_gb = ?, tz_name = ?, updated_at = ? WHERE id = 1",
                   s.explanationLevel.rawValue, JSON.encode(roots), ref, s.lakeThresholdGB, s.tzName, Stamp.nowIso())
    }
}

/// The welcome window (T-044): shown until the owner finishes or skips it.
public enum Onboarding {
    public static func done(_ db: Database) -> Bool { (try? db.one("SELECT onboarded_at FROM settings WHERE id = 1"))??.string("onboarded_at") != nil }
    public static func markDone(_ db: Database, now: Date = Date()) throws {
        try db.run("UPDATE settings SET onboarded_at = COALESCE(onboarded_at, ?) WHERE id = 1", Stamp.iso(now))
    }
}

/// Append-only history (the table rejects UPDATE and DELETE).
public enum AuditLog {
    public static func record(_ db: Database, correlation: String, event: String, subjectType: String? = nil, subjectId: String? = nil, detail: [String: String] = [:], home: String) {
        let clean = detail.mapValues { $0.replacingOccurrences(of: home, with: "~") }
        _ = try? db.run("INSERT INTO audit_events (correlation_id, event, subject_type, subject_id, detail, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                        correlation, event, subjectType, subjectId, clean.isEmpty ? nil : JSON.encode(clean), Stamp.nowIso())
    }
}

public enum Recovery {
    /// After a crash nothing resumes on its own: running work is marked interrupted for the owner to review.
    public static func recoverInterrupted(_ db: Database) throws -> (runs: Int, scans: Int) {
        let at = Stamp.nowIso()
        return try db.transaction {
            try db.run("UPDATE cleanup_run_items SET outcome = 'failed', error_code = 'interrupted', error_message = 'The app stopped while this item was being processed. Check it and scan again.', finished_at = ? WHERE outcome = 'running'", at)
            try db.run("UPDATE cleanup_run_items SET outcome = 'skipped', skip_reason = 'interrupted', finished_at = ? WHERE outcome = 'pending' AND run_id IN (SELECT id FROM cleanup_runs WHERE status IN ('running','confirmed'))", at)
            let runs = try db.run("UPDATE cleanup_runs SET status = 'interrupted', finished_at = ? WHERE status IN ('running','confirmed')", at)
            let scans = try db.run("UPDATE cleanup_scans SET status = 'interrupted', finished_at = ?, error_code = 'interrupted', error_message = 'The app stopped during this scan.' WHERE status IN ('queued','running')", at)
            return (runs, scans)
        }
    }
}
