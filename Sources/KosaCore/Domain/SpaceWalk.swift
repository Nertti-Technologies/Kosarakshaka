import Foundation

/// The owner-started folder measurement (T-012, D-6 b). Read-only and sizes
/// only: it measures the top-level folders of the home folder (and, outside
/// the sandbox, /Applications and /Library). It never offers anything for
/// removal and never writes cleanup_targets. A file is counted once however
/// many folders reach it; iCloud-only files count as zero; the sealed System
/// volume is not measured.
public enum SpaceWalk {
    public struct Walk: Sendable, Equatable, Identifiable {
        public let id: String, status: String, progress: String?, totalBytes: Int64?, startedAt: String, finishedAt: String?
        init(_ r: Row) {
            id = r.text("id"); status = r.text("status"); progress = r.string("progress"); totalBytes = r.int("total_bytes")
            startedAt = r.text("started_at"); finishedAt = r.string("finished_at")
        }
    }

    /// The places measured. In the sandbox, only its own home.
    public static func roots(_ s: Services) -> [String] {
        s.config.mode == .sandbox ? [s.config.home] : [s.config.home, "/Applications", "/Library"]
    }

    /// Starts a walk; refuses a second while one runs.
    public static func start(_ s: Services) throws -> String {
        let id = ID.make()
        do { try s.db.run("INSERT INTO space_walks (id, status, started_at) VALUES (?, 'running', ?)", id, Stamp.nowIso()) }
        catch let e as DatabaseError where e.isConstraint { throw KosaError("walk_in_progress", "Folders are already being measured.") }
        return id
    }

    /// Measures, writing each folder as it is done. `cancelled` is checked
    /// between folders and inside each walk, so a cancel lands within a second.
    public static func run(_ s: Services, walkId: String, cancelled: @escaping @Sendable () -> Bool = { false }) async {
        let home = s.config.home
        let ledger = PathSafety.InodeLedger()
        var seen = Set<VolumeTopology.Identity>()
        var total: Int64 = 0
        var stopped = false
        outer: for root in roots(s) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
            for name in names {
                if cancelled() { stopped = true; break outer }
                let path = (root as NSString).appendingPathComponent(name)
                // Never into iCloud or other cloud storage, and never through a link.
                guard let st = try? PathSafety.lstat(path), !st.isSymlink, !PathSafety.isInsideFileProvider(path) else { continue }
                guard let id = VolumeTopology.identity(path), seen.insert(id).inserted else { continue }
                let display = PathSafety.display(path, home: home)
                _ = try? s.db.run("UPDATE space_walks SET progress = ? WHERE id = ? AND status = 'running'", "Measuring \(display)", walkId)
                let m = PathSafety.measure(path, mode: s.config.sizeMode, entryCap: s.config.scanEntryCap, cancelled: cancelled, ledger: ledger)
                if cancelled() { stopped = true; break outer }
                total += m.bytes
                _ = try? s.db.run("INSERT OR REPLACE INTO space_walk_entries (id, walk_id, display, bytes, files, dataless, denied, truncated) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                                  ID.make(), walkId, display, m.bytes, m.files, m.datalessFiles, m.denied, m.truncated)
                await Task.yield()
            }
        }
        _ = try? s.db.run("UPDATE space_walks SET status = ?, finished_at = ?, total_bytes = ?, progress = NULL WHERE id = ? AND status = 'running'",
                          stopped ? "cancelled" : "succeeded", Stamp.nowIso(), total, walkId)
    }

    public static func latest(_ db: Database) throws -> Walk? {
        try db.one("SELECT * FROM space_walks ORDER BY started_at DESC LIMIT 1").map(Walk.init)
    }

    /// The newest finished walk's folders, largest first; nil when none finished.
    public static func latestEntries(_ db: Database) throws -> [Reconcile.WalkEntry]? {
        guard let w = try db.one("SELECT id FROM space_walks WHERE status = 'succeeded' ORDER BY started_at DESC LIMIT 1") else { return nil }
        return try db.all("SELECT * FROM space_walk_entries WHERE walk_id = ? ORDER BY bytes DESC, display", w.text("id")).map {
            Reconcile.WalkEntry(display: $0.text("display"), bytes: $0.int("bytes") ?? 0, files: $0.intValue("files"), dataless: $0.intValue("dataless"),
                                denied: $0.intValue("denied"), truncated: $0.bool("truncated"))
        }
    }

    /// A walk interrupted by a quit is marked failed at the next start.
    public static func recover(_ db: Database) throws {
        try db.run("UPDATE space_walks SET status = 'failed', finished_at = ?, progress = NULL WHERE status = 'running'", Stamp.nowIso())
    }
}
