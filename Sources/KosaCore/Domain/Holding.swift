import Foundation

/// The holding area (T-040, D-3 c): review items are renamed into it instead
/// of deleted, kept for at least `keepFor`, and can be put back. Space is not
/// freed until the owner purges; purging always asks for their password or
/// Touch ID, and nothing purges on its own.
///
/// COUPLED to volume identity: a hold is a rename, which is atomic and exactly
/// restorable only on one volume. An item on another volume than the holding
/// area is never moved; Cleanup.execute removes it as a confirmed delete and
/// says so (VolumeTopology.sameVolume; the other side of this note is there).
public enum Holding {
    public static let keepFor: TimeInterval = 7 * 86400

    public struct Item: Sendable, Equatable, Identifiable {
        public var id: String { runItemId }
        public let runItemId: String, originalPath: String, holdingPath: String, state: String
        public let bytes: Int64
        public let heldAt: String, purgeAfter: String
        init(_ r: Row) {
            runItemId = r.text("run_item_id"); originalPath = r.text("original_path"); holdingPath = r.text("holding_path"); state = r.text("state")
            bytes = r.int("bytes") ?? 0; heldAt = r.text("held_at"); purgeAfter = r.text("purge_after")
        }
        public func isDue(now: Date = Date()) -> Bool { state == "held" && (Stamp.parse(purgeAfter).map { $0 <= now } ?? false) }
    }

    /// Where held items go: inside the home folder, on its volume.
    public static func root(home: String) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/Kosarakshaka/Holding")
    }

    /// Moves `path` into the holding area for this run item. Returns the
    /// holding path, or nil when the item is on another volume (not moved).
    static func hold(_ s: Services, runId: String, runItemId: String, position: Int, path: String, bytes: Int64, now: Date = Date()) throws -> String? {
        let dir = (root(home: s.config.home) as NSString).appendingPathComponent(runId)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard VolumeTopology.sameVolume(path, dir) else { return nil }
        let dest = (dir as NSString).appendingPathComponent("\(position)-\((path as NSString).lastPathComponent)")
        try FileManager.default.moveItem(atPath: path, toPath: dest)   // a rename: never follows links, never copies
        try s.db.run("INSERT INTO holding_items (run_item_id, original_path, holding_path, bytes, held_at, purge_after) VALUES (?, ?, ?, ?, ?, ?)",
                     runItemId, path, dest, max(0, bytes), Stamp.iso(now), Stamp.iso(now.addingTimeInterval(keepFor)))
        return dest
    }

    public static func items(_ db: Database, state: String? = nil) throws -> [Item] {
        if let state { return try db.all("SELECT * FROM holding_items WHERE state = ? ORDER BY held_at", state).map(Item.init) }
        return try db.all("SELECT * FROM holding_items ORDER BY held_at").map(Item.init)
    }

    /// What the holding area keeps now (held, not yet purged or restored).
    public static func heldBytes(_ db: Database) throws -> Int64 {
        try db.one("SELECT COALESCE(SUM(bytes), 0) AS n FROM holding_items WHERE state = 'held'")?.int("n") ?? 0
    }

    /// Puts a held item back where it was. Refused if something now exists at
    /// the original path or its folder is gone.
    public static func restore(_ s: Services, runItemId: String, now: Date = Date()) throws {
        guard let row = try s.db.one("SELECT * FROM holding_items WHERE run_item_id = ?", runItemId).map(Item.init), row.state == "held" else {
            throw KosaError("not_held", "That item is not in the holding area.")
        }
        let fm = FileManager.default
        guard (try? PathSafety.lstat(row.originalPath)) == nil else {
            throw KosaError("restore_occupied", "Something is already at \(PathSafety.display(row.originalPath, home: s.config.home)), so the held copy was left where it is.")
        }
        guard (try? PathSafety.lstat((row.originalPath as NSString).deletingLastPathComponent))?.isDir == true else {
            throw KosaError("restore_no_parent", "The folder it came from no longer exists, so the held copy was left where it is.")
        }
        do { try fm.moveItem(atPath: row.holdingPath, toPath: row.originalPath) } catch {
            try? s.db.run("UPDATE holding_items SET state = 'restore_failed', note = ? WHERE run_item_id = ?", String("\(error)".prefix(300)), runItemId)
            throw KosaError("restore_failed", "It could not be put back: \(error.localizedDescription)")
        }
        try s.db.run("UPDATE holding_items SET state = 'restored', restored_at = ? WHERE run_item_id = ? AND state = 'held'", Stamp.iso(now), runItemId)
        AuditLog.record(s.db, correlation: runItemId, event: "holding.restored", subjectType: "run_item", subjectId: runItemId, home: s.config.home)
    }

    /// Items whose holding time is over: they are only offered for purging.
    public static func due(_ db: Database, now: Date = Date()) throws -> [Item] { try items(db, state: "held").filter { $0.isDue(now: now) } }

    /// Deletes held items for good. Always asks the owner first (there is no
    /// other way to purge). Returns the bytes freed.
    @discardableResult
    public static func purge(_ s: Services, runItemIds: [String], now: Date = Date()) async throws -> Int64 {
        let chosen = try items(s.db, state: "held").filter { runItemIds.contains($0.runItemId) }
        guard !chosen.isEmpty else { return 0 }
        try await s.authenticator.confirm(reason: "permanently delete \(chosen.count) held item\(chosen.count == 1 ? "" : "s") (\(Bytes.format(chosen.reduce(0) { $0 + $1.bytes })))")
        var freed: Int64 = 0
        for it in chosen {
            guard PathSafety.isWithin(root: root(home: s.config.home), it.holdingPath) else { continue }   // only ever inside the holding area
            do {
                try FileManager.default.removeItem(atPath: it.holdingPath)
                try s.db.run("UPDATE holding_items SET state = 'purged', purged_at = ? WHERE run_item_id = ? AND state = 'held'", Stamp.iso(now), it.runItemId)
                freed += it.bytes
            } catch {
                try? s.db.run("UPDATE holding_items SET state = 'purge_failed', note = ? WHERE run_item_id = ?", String("\(error)".prefix(300)), it.runItemId)
            }
        }
        AuditLog.record(s.db, correlation: "purge", event: "holding.purged", subjectType: "holding", subjectId: nil, detail: ["items": "\(chosen.count)", "bytes": "\(freed)"], home: s.config.home)
        return freed
    }
}
