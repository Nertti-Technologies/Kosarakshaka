import Foundation

/// What the read-only `kosa` tool prints as JSON (T-065). Pure encoders over
/// queries, so the shapes are tested here. Stable ids are the rule key plus
/// the display path, which survive rescans (target ids do not).
public enum CLIReport {
    public static let schema = 1

    public struct Status: Codable, Equatable {
        public var schema = CLIReport.schema
        public var volume: String?, freeNow: Int64?, availableIfPurged: Int64?, total: Int64?
        public var lastScan: ScanInfo?
    }
    public struct ScanInfo: Codable, Equatable { public var id: String, status: String, finishedAt: String? }
    public struct TargetInfo: Codable, Equatable {
        public var id: String, ruleKey: String?, path: String, tier: String, confidence: String
        public var bytes: Int64, certainBytes: Int64, regenerates: String?, explanation: String
    }
    public struct Targets: Codable, Equatable { public var schema = CLIReport.schema; public var scan: ScanInfo?; public var targets: [TargetInfo] }
    public struct ItemInfo: Codable, Equatable { public var path: String, action: String, outcome: String, reason: String?, estimatedBytes: Int64, verifiedBytes: Int64? }
    public struct Report: Codable, Equatable {
        public var schema = CLIReport.schema
        public var id: String, status: String, finishedAt: String?, removedBytes: Int64?, freeDeltaNow: Int64?, verifiedBytes: Int64?, items: [ItemInfo]
    }
    public struct CoverageInfo: Codable, Equatable { public var rule: String, location: String, state: String, note: String? }
    public struct CoverageList: Codable, Equatable { public var schema = CLIReport.schema; public var scan: ScanInfo?; public var gaps: [CoverageInfo] }

    static func info(_ s: Scan?) -> ScanInfo? { s.map { ScanInfo(id: $0.id, status: $0.status, finishedAt: $0.finishedAt) } }

    public static func status(_ db: Database, volume: VolumeInfo?) throws -> Status {
        Status(volume: volume?.name, freeNow: volume?.free, availableIfPurged: volume?.availableIfPurged, total: volume?.total, lastScan: info(try Scanner.latestSucceeded(db)))
    }

    public static func targets(_ db: Database, tier: Classification? = nil) throws -> Targets {
        let scan = try Scanner.latestSucceeded(db)
        let list = try scan.map { try Scanner.targets(db, scanId: $0.id, classification: tier) } ?? []
        return Targets(scan: info(scan), targets: list.map {
            TargetInfo(id: "\($0.ruleKey ?? "unknown"):\($0.displayPath)", ruleKey: $0.ruleKey, path: $0.displayPath, tier: $0.classification.rawValue, confidence: $0.confidence.rawValue,
                       bytes: $0.sizeBytes, certainBytes: $0.certainBytes, regenerates: $0.regeneratesOn, explanation: $0.explanation)
        })
    }

    public static func report(_ db: Database, runId: String) throws -> Report? {
        guard let r = try Cleanup.run(db, runId) else { return nil }
        return Report(id: r.id, status: r.status, finishedAt: r.finishedAt, removedBytes: r.removedBytes, freeDeltaNow: r.freeDeltaNow, verifiedBytes: r.verifiedBytes,
                      items: try Cleanup.items(db, runId: runId).map { ItemInfo(path: $0.displayPath, action: $0.action, outcome: $0.outcome, reason: $0.skipReason ?? $0.errorCode,
                                                                               estimatedBytes: $0.estimatedBytes, verifiedBytes: $0.verifiedBytes) })
    }

    public static func coverage(_ db: Database) throws -> CoverageList {
        let scan = try Scanner.latestSucceeded(db)
        let gaps = try scan.map { try Scanner.coverage(db, scanId: $0.id).filter(\.isGap) } ?? []
        return CoverageList(scan: info(scan), gaps: gaps.map { CoverageInfo(rule: $0.ruleKey, location: $0.rootDisplay, state: $0.state.rawValue, note: $0.note) })
    }

    public static func json<T: Encodable>(_ v: T) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.keyEncodingStrategy = .convertToSnakeCase
        return String(decoding: (try? e.encode(v)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
