import Foundation
import SQLite3

/// A value bound to or read from SQLite.
public enum SQLValue: Sendable, Equatable {
    case null, int(Int64), real(Double), text(String)

    public var string: String? { if case .text(let s) = self { return s }; return nil }
    public var int: Int64? {
        switch self { case .int(let v): return v; case .real(let d): return Int64(d); case .text(let s): return Int64(s); case .null: return nil }
    }
    public var double: Double? {
        switch self { case .real(let d): return d; case .int(let v): return Double(v); case .text(let s): return Double(s); case .null: return nil }
    }
    public var bool: Bool { (int ?? 0) != 0 }
}

public protocol SQLBindable { var sqlValue: SQLValue { get } }
extension String: SQLBindable { public var sqlValue: SQLValue { .text(self) } }
extension Int: SQLBindable { public var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLBindable { public var sqlValue: SQLValue { .int(self) } }
extension Double: SQLBindable { public var sqlValue: SQLValue { .real(self) } }
extension Bool: SQLBindable { public var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension Optional: SQLBindable where Wrapped: SQLBindable { public var sqlValue: SQLValue { self?.sqlValue ?? .null } }
extension SQLValue: SQLBindable { public var sqlValue: SQLValue { self } }

/// One result row, addressed by column name.
public struct Row: Sendable {
    public let values: [String: SQLValue]
    public subscript(_ key: String) -> SQLValue { values[key] ?? .null }
    public func string(_ k: String) -> String? { self[k].string }
    public func text(_ k: String) -> String { self[k].string ?? "" }
    public func int(_ k: String) -> Int64? { self[k].int }
    public func intValue(_ k: String) -> Int { Int(self[k].int ?? 0) }
    public func double(_ k: String) -> Double? { self[k].double }
    public func bool(_ k: String) -> Bool { self[k].bool }
}

public struct DatabaseError: Error, CustomStringConvertible, Sendable {
    public let code: Int32
    public let message: String
    public let sql: String
    /// Constraint violations: unique, check, foreign key, and the RAISE(ABORT) triggers.
    public var isConstraint: Bool { code == SQLITE_CONSTRAINT || (code & 0xff) == SQLITE_CONSTRAINT }
    public var description: String { "SQLite error \(code): \(message)" }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A single SQLite connection. All access is serialised through a lock, so one
/// instance can be shared by the app's actors.
///
/// NOTE (coupling, deliberate): the app and the Kośarakṣaka Monitor login item are two
/// processes that share this database file. They coordinate only through it:
/// WAL mode and busy_timeout let both write, and the one-active-scan index
/// stops them from starting overlapping scans.
public final class Database: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    public let path: String

    /// Read-only (T-065): opens an existing database without creating,
    /// migrating or writing anything. The kosa command-line tool uses only this.
    ///
    /// COUPLED: the app, the agent and the tool share this file. The tool's
    /// read-only handle can never block the app's writes for long (WAL mode
    /// lets readers and one writer run together); see Sources/CLI/main.swift.
    public init(readOnlyPath path: String) throws {
        self.path = path
        var h: OpaquePointer?
        guard sqlite3_open_v2(path, &h, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let h else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(h)
            throw DatabaseError(code: SQLITE_CANTOPEN, message: msg, sql: "open read-only")
        }
        handle = h
        sqlite3_busy_timeout(h, 5000)
    }

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var h: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &h, flags, nil) == SQLITE_OK, let h else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(h)
            throw DatabaseError(code: SQLITE_CANTOPEN, message: msg, sql: "open")
        }
        handle = h
        sqlite3_busy_timeout(h, 5000)
        try execute("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL;")
        if path != ":memory:" { chmod(path, 0o600) }
    }

    deinit { sqlite3_close_v2(handle) }

    private func error(_ code: Int32, _ sql: String) -> DatabaseError {
        DatabaseError(code: sqlite3_extended_errcode(handle), message: String(cString: sqlite3_errmsg(handle)), sql: sql)
    }

    /// Runs one or more statements without results.
    public func execute(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "error"
            sqlite3_free(err)
            throw DatabaseError(code: sqlite3_extended_errcode(handle), message: message, sql: sql)
        }
    }

    private func prepare(_ sql: String, _ params: [SQLBindable]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error(0, sql) }
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p.sqlValue {
            case .null: sqlite3_bind_null(stmt, idx)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .real(let d): sqlite3_bind_double(stmt, idx, d)
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            }
        }
        return stmt
    }

    /// Runs a statement; returns the number of rows changed.
    @discardableResult
    public func run(_ sql: String, _ params: SQLBindable...) throws -> Int { try run(sql, params) }

    @discardableResult
    public func run(_ sql: String, _ params: [SQLBindable]) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw error(rc, sql) }
        return Int(sqlite3_changes(handle))
    }

    public func all(_ sql: String, _ params: SQLBindable...) throws -> [Row] { try all(sql, params) }

    public func all(_ sql: String, _ params: [SQLBindable]) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc, sql) }
            var values: [String: SQLValue] = [:]
            for c in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, c))
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: values[name] = .int(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: values[name] = .real(sqlite3_column_double(stmt, c))
                case SQLITE_TEXT: values[name] = .text(String(cString: sqlite3_column_text(stmt, c)))
                default: values[name] = .null
                }
            }
            rows.append(Row(values: values))
        }
        return rows
    }

    public func one(_ sql: String, _ params: SQLBindable...) throws -> Row? { try all(sql, params).first }

    /// BEGIN IMMEDIATE … COMMIT; rolls back on any thrown error.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let out = try body()
            try execute("COMMIT")
            return out
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
