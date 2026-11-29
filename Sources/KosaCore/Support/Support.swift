import Foundation
import CryptoKit
import os

/// A domain error with a stable machine code and a sentence the owner can act on.
public struct KosaError: Error, LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

public enum Stamp {
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let lock = NSLock()
    public static func iso(_ d: Date) -> String { lock.lock(); defer { lock.unlock() }; return formatter.string(from: d) }
    public static func nowIso() -> String { iso(Date()) }
    public static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        lock.lock(); defer { lock.unlock() }
        return formatter.date(from: s)
    }
}

/// Time-sortable 26-character identifiers (ULID).
public enum ID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static func make(_ date: Date = Date()) -> String {
        var t = UInt64(date.timeIntervalSince1970 * 1000)
        var time = ""
        for _ in 0..<10 { time = String(alphabet[Int(t % 32)]) + time; t /= 32 }
        var rand = ""
        for _ in 0..<16 { rand.append(alphabet[Int.random(in: 0..<32)]) }
        return time + rand
    }
    /// A fresh idempotency key for one user action.
    public static func key() -> String { "k-" + make() }
}

public func sha256(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

public enum Bytes {
    /// Decimal units, as Finder shows them.
    public static func format(_ n: Int64?) -> String {
        guard let n else { return "—" }
        let abs = Double(n.magnitude)
        if abs < 1000 { return "\(n) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var v = abs, u = -1
        repeat { v /= 1000; u += 1 } while v >= 1000 && u < units.count - 1
        let num = v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)
        return (n < 0 ? "−" : "") + num + " " + units[u]
    }
    public static func format(_ n: Int) -> String { format(Int64(n)) }
}

/// Structured logging through the unified log. Paths inside the home folder
/// are shown as "~"; keys that look like secrets are dropped.
public struct Log: Sendable {
    private let logger: Logger
    private let correlation: String
    private let home: String
    public init(category: String, correlation: String = "-", home: String = NSHomeDirectory()) {
        logger = Logger(subsystem: "app.kosarakshaka", category: category)
        self.correlation = correlation
        self.home = home
    }
    public func with(correlation: String) -> Log { Log(category: "domain", correlation: correlation, home: home) }
    public func redact(_ s: String) -> String {
        var out = s.replacingOccurrences(of: home, with: "~")
        let real = (try? PathSafety.realpath(home)) ?? home
        if real != home { out = out.replacingOccurrences(of: real, with: "~") }
        return out.count > 2000 ? String(out.prefix(2000)) + "…" : out
    }
    private func line(_ msg: String, _ fields: [String: String]) -> String {
        let clean = fields.filter { !$0.key.lowercased().contains("password") && !$0.key.lowercased().contains("token") && !$0.key.lowercased().contains("secret") }
        let parts = clean.sorted { $0.key < $1.key }.map { "\($0.key)=\(redact($0.value))" }.joined(separator: " ")
        return "[\(correlation)] \(msg)\(parts.isEmpty ? "" : " " + parts)"
    }
    public func info(_ msg: String, _ fields: [String: String] = [:]) { let l = line(msg, fields); logger.info("\(l, privacy: .public)") }
    public func warn(_ msg: String, _ fields: [String: String] = [:]) { let l = line(msg, fields); logger.warning("\(l, privacy: .public)") }
    public func error(_ msg: String, _ fields: [String: String] = [:]) { let l = line(msg, fields); logger.error("\(l, privacy: .public)") }
}

public extension TimeZone {
    static func isValidIdentifier(_ id: String) -> Bool { id.count <= 64 && TimeZone(identifier: id) != nil }
}

public func formatInstant(_ iso: String?, tz: String) -> String {
    guard let d = Stamp.parse(iso) else { return "—" }
    let f = DateFormatter()
    f.dateStyle = .medium; f.timeStyle = .short
    f.timeZone = TimeZone(identifier: tz) ?? .gmt
    return f.string(from: d)
}

/// JSON helpers for small arrays stored in TEXT columns.
public enum JSON {
    public static func encode<T: Encodable>(_ v: T) -> String { (try? String(data: JSONEncoder().encode(v), encoding: .utf8)) ?? "null" }
    public static func decode<T: Decodable>(_ s: String?, as: T.Type) -> T? { s.flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) } }
}
