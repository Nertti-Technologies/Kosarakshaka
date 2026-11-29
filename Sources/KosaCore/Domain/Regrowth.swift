import Foundation

/// Regrowth (T-063): a cache that grows back soon after it was cleaned is of
/// little value to clean again. Measured from two points: just after the last
/// cleanup of the same rule and path, and the latest scan.
public enum Regrowth {
    public struct Estimate: Sendable, Equatable {
        /// Bytes per day it grows back.
        public let perDay: Double
        /// Days from the cleanup until it is back to 80% of its size before it.
        public let daysTo80: Int
    }

    /// One cleanup and one later measurement give an estimate; nothing else does.
    public static func estimate(before: Int64, after: Int64, cleanedAt: Date, now: Int64, measuredAt: Date) -> Estimate? {
        let days = measuredAt.timeIntervalSince(cleanedAt) / 86400
        guard days > 0.04, before > 0, now > after else { return nil }   // at least about an hour apart, and it grew
        let perDay = Double(now - after) / days
        let target = 0.8 * Double(before) - Double(after)
        guard target > 0 else { return nil }
        return Estimate(perDay: perDay, daysTo80: max(1, Int((target / perDay).rounded(.up))))
    }

    /// For each target of a scan that was cleaned before (same rule and path)
    /// and has grown since, its estimate, by target id.
    public static func estimates(_ db: Database, scan: Scan) throws -> [String: Estimate] {
        guard let measuredAt = Stamp.parse(scan.finishedAt) else { return [:] }
        let rows = try db.all("""
            SELECT r.rule_key, t.canonical_path, i.bytes_before, i.bytes_after, i.finished_at
            FROM cleanup_run_items i JOIN cleanup_targets t ON t.id = i.target_id LEFT JOIN safety_rules r ON r.id = t.rule_id
            WHERE i.outcome = 'removed' AND i.finished_at IS NOT NULL AND i.finished_at < ?
            ORDER BY i.finished_at
            """, scan.finishedAt ?? "")
        var last: [String: (before: Int64, after: Int64, at: Date)] = [:]
        for r in rows {
            guard let at = Stamp.parse(r.string("finished_at")), let before = r.int("bytes_before") else { continue }
            last["\(r.string("rule_key") ?? "?")|\(r.text("canonical_path"))"] = (before, r.int("bytes_after") ?? 0, at)
        }
        var out: [String: Estimate] = [:]
        for t in try Scanner.targets(db, scanId: scan.id) {
            guard let c = last["\(t.ruleKey ?? "?")|\(t.canonicalPath)"],
                  let e = estimate(before: c.before, after: c.after, cleanedAt: c.at, now: t.sizeBytes, measuredAt: measuredAt) else { continue }
            out[t.id] = e
        }
        return out
    }
}
