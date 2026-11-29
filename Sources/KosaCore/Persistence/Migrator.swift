import Foundation

/// Applies numbered migrations (NNNN_name.up.sql with a matching .down.sql)
/// shipped as resources. Each step runs in a transaction; a backup is taken
/// before any schema change.
public struct Migrator: Sendable {
    public struct Migration: Sendable { public let id: String; public let up: URL; public let down: URL }
    public let directory: URL

    public init(directory: URL = Migrator.bundledDirectory) { self.directory = directory }

    public static var bundledDirectory: URL {
        Bundle(for: BundleToken.self).resourceURL!.appendingPathComponent("Migrations")
    }

    public func migrations() throws -> [Migration] {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".up.sql") }.sorted()
        return try files.map { f in
            let id = String(f.dropLast(".up.sql".count))
            let down = directory.appendingPathComponent(id + ".down.sql")
            guard FileManager.default.fileExists(atPath: down.path) else { throw KosaError("migration_incomplete", "Migration \(id) has no .down.sql") }
            return Migration(id: id, up: directory.appendingPathComponent(f), down: down)
        }
    }

    private func ensureTable(_ db: Database) throws {
        try db.execute("CREATE TABLE IF NOT EXISTS schema_migrations (id TEXT PRIMARY KEY, applied_at TEXT NOT NULL)")
    }

    public func applied(_ db: Database) throws -> [String] {
        try ensureTable(db)
        return try db.all("SELECT id FROM schema_migrations ORDER BY id").map { $0.text("id") }
    }

    public func pending(_ db: Database) throws -> [String] {
        let done = Set(try applied(db))
        return try migrations().map(\.id).filter { !done.contains($0) }
    }

    /// Copies the live database next to it (data/backups) before a schema change.
    @discardableResult
    public func backup(_ db: Database, label: String) throws -> URL? {
        guard db.path != ":memory:" else { return nil }
        let dir = URL(fileURLWithPath: db.path).deletingLastPathComponent().appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Stamp.iso(Date()).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("kosa-\(stamp)-\(label).db")
        try db.execute("VACUUM INTO '\(file.path.replacingOccurrences(of: "'", with: "''"))'")
        return file
    }

    @discardableResult
    public func migrateUp(_ db: Database) throws -> [String] {
        let todo = try pending(db)
        guard !todo.isEmpty else { return [] }
        try backup(db, label: "pre-migrate")
        for m in try migrations() where todo.contains(m.id) {
            do {
                try db.transaction {
                    try db.execute(try String(contentsOf: m.up, encoding: .utf8))
                    try db.run("INSERT INTO schema_migrations (id, applied_at) VALUES (?, ?)", m.id, Stamp.nowIso())
                }
            } catch {
                throw KosaError("migration_failed", "Migration \(m.id) failed and was rolled back: \(error)")
            }
        }
        return todo
    }

    @discardableResult
    public func rollback(_ db: Database, steps: Int = 1) throws -> [String] {
        let all = try migrations()
        let targets = Array(try applied(db).reversed().prefix(steps))
        guard !targets.isEmpty else { return [] }
        try backup(db, label: "pre-rollback")
        for id in targets {
            guard let m = all.first(where: { $0.id == id }) else { throw KosaError("migration_missing", "Applied migration \(id) has no files") }
            try db.transaction {
                try db.execute(try String(contentsOf: m.down, encoding: .utf8))
                try db.run("DELETE FROM schema_migrations WHERE id = ?", id)
            }
        }
        return targets
    }
}

/// Anchors Bundle(for:) to the KosaCore framework.
final class BundleToken {}
