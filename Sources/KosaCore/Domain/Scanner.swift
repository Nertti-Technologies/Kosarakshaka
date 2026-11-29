import Foundation

/// What a scan could and could not look at, for one location (migration 0003).
public struct Coverage: Sendable, Identifiable, Equatable {
    public enum State: String, Sendable { case scanned, notScannedFDA = "not_scanned_fda", notReadable = "not_readable", missing, partial, skippedCloud = "skipped_cloud", skippedGit = "skipped_git" }
    public var id: String { ruleKey + "|" + rootDisplay }
    public let ruleKey: String, ruleVersion: Int, rootDisplay: String
    public let state: State
    public let deniedCount: Int
    public var note: String?
    /// The locations the owner should hear about: refused, unreadable or partly read.
    public var isGap: Bool { state == .notScannedFDA || state == .notReadable || state == .partial }
    init(ruleKey: String, ruleVersion: Int, rootDisplay: String, state: State, deniedCount: Int = 0, note: String? = nil) {
        self.ruleKey = ruleKey; self.ruleVersion = ruleVersion; self.rootDisplay = rootDisplay; self.state = state; self.deniedCount = deniedCount; self.note = note
    }
    init(_ r: Row) {
        self.init(ruleKey: r.text("rule_key"), ruleVersion: r.intValue("rule_version"), rootDisplay: r.text("root_display"),
                  state: State(rawValue: r.text("state")) ?? .notReadable, deniedCount: r.intValue("denied_count"), note: r.string("note"))
    }
}

public struct Scan: Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: String, trigger: String, status: String
    public let progress: String?
    public let errorMessage: String?
    public let createdAt: String, finishedAt: String?
    public let volumeFree: Int64?, volumeTotal: Int64?
    public let tzName: String
    init(_ r: Row) {
        id = r.text("id"); kind = r.text("kind"); trigger = r.text("trigger"); status = r.text("status"); progress = r.string("progress")
        errorMessage = r.string("error_message"); createdAt = r.text("created_at"); finishedAt = r.string("finished_at")
        volumeFree = r.int("volume_free"); volumeTotal = r.int("volume_total"); tzName = r.text("tz_name")
    }
    public var isActive: Bool { status == "queued" || status == "running" }
    /// A scan older than a day cannot be cleaned: the review must show what is on disk now.
    public func isFresh(now: Date = Date()) -> Bool {
        guard status == "succeeded", let f = Stamp.parse(finishedAt) else { return false }
        return now.timeIntervalSince(f) < Scanner.ttl
    }
}

public struct Target: Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let scanId: String
    public let targetType: String
    public let canonicalPath: String, displayPath: String, allowedRoot: String
    public let category: TargetCategory
    public let ownerTool: String
    public let classification: Classification
    public let confidence: Confidence
    public let reasonCode: String
    public let explanation: String
    public let isSingleFile: Bool
    /// The upper bound: what the folders hold. Map and totals use it.
    public let sizeBytes: Int64
    /// What removal certainly frees (hard links elsewhere excluded); nil for older scans.
    public let sizeBytesLow: Int64?
    public let hardlinkBytes: Int64
    /// Bytes shared with APFS clones elsewhere; nil when not measured.
    public let cloneSharedBytes: Int64?
    /// The smallest amount removal is sure to free.
    public var certainBytes: Int64 { max(0, min(sizeBytesLow ?? sizeBytes, sizeBytes - (cloneSharedBytes ?? 0))) }
    public let fileCount: Int
    public let newestMtime: String?
    public let linkTarget: String?
    public let selected: Bool
    public let cleanupArgv: [String]?
    public let ruleKey: String?, ruleVersion: Int?
    /// The rule's promise (T-015): when it comes back, and what that costs.
    public let regeneratesOn: String?, costHint: String?
    /// Project build output (T-016): the project's folder, and its newest change
    /// outside the build folder and .git. Nil for everything else.
    public let projectRoot: String?, projectLastActivity: String?
    /// Days since the project last changed; nil when unknown or not a project.
    public func projectIdleDays(now: Date = Date()) -> Int? {
        Stamp.parse(projectLastActivity).map { Int(now.timeIntervalSince($0) / 86400) }
    }
    init(_ r: Row) {
        id = r.text("id"); scanId = r.text("scan_id"); targetType = r.text("target_type"); canonicalPath = r.text("canonical_path"); displayPath = r.text("display_path")
        allowedRoot = r.text("allowed_root"); category = TargetCategory(rawValue: r.text("category")) ?? .protected; ownerTool = r.text("owner_tool")
        classification = Classification(rawValue: r.text("classification")) ?? .protected; confidence = Confidence(rawValue: r.text("confidence")) ?? .low
        reasonCode = r.text("reason_code"); explanation = r.text("explanation"); isSingleFile = r.bool("is_single_file"); sizeBytes = r.int("size_bytes_est") ?? 0
        sizeBytesLow = r.int("size_bytes_low"); hardlinkBytes = r.int("hardlink_bytes") ?? 0; cloneSharedBytes = r.int("clone_shared_bytes")
        fileCount = r.intValue("file_count"); newestMtime = r.string("newest_mtime"); linkTarget = r.string("link_target"); selected = r.bool("selected")
        cleanupArgv = JSON.decode(r.string("cleanup_argv"), as: [String].self); ruleKey = r.string("rule_key"); ruleVersion = r.int("rule_version").map(Int.init)
        regeneratesOn = r.string("regenerates_on"); costHint = r.string("cost_hint")
        projectRoot = r.string("project_root"); projectLastActivity = r.string("project_last_activity")
    }
    public var isRejectedLink: Bool { reasonCode == "symlink_escape" }
    /// For a per-item tool target (T-030), the item: tool://<tool>/<item>.
    public var toolItem: String? {
        guard targetType == "tool", canonicalPath.hasPrefix("tool://") else { return nil }
        let rest = canonicalPath.dropFirst("tool://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let item = String(rest[rest.index(after: slash)...])
        return item.isEmpty ? nil : item
    }
    /// The short name shown on the map and in lists.
    public var shortName: String {
        if targetType == "tool" { return displayPath }
        let last = (displayPath as NSString).lastPathComponent
        if ["_cacache", "cache", "Caches", "store", "caches"].contains(last) { return ownerTool }
        if ["target", ".next", "node_modules"].contains(last) { return ((displayPath as NSString).deletingLastPathComponent as NSString).lastPathComponent + "/" + last }
        return last.count > 28 ? String(last.prefix(26)) + "…" : last
    }
}

/// Targeted scans of allow-listed locations (business rules 1 and 2).
public enum Scanner {
    public static let ttl: TimeInterval = 24 * 3600
    private static let skipDirs: Set<String> = [".git", "node_modules", "target", ".next", "Pods", "build", "dist", "vendor", ".venv"]

    /// Creates a queued scan. A repeated submission returns the original.
    public static func create(_ s: Services, categories: [TargetCategory], projectRoots: [String], idempotencyKey: String, trigger: String = "user") throws -> String {
        guard idempotencyKey.range(of: #"^[\w-]{8,64}$"#, options: .regularExpression) != nil else { throw KosaError("bad_request", "Something went wrong preparing the scan. Try again.") }
        if let dup = try s.db.one("SELECT id FROM cleanup_scans WHERE idempotency_key = ?", idempotencyKey) { return dup.text("id") }
        let cats = Array(Set(categories.filter { TargetCategory.scannable.contains($0) })).sorted { $0.rawValue < $1.rawValue }
        guard !cats.isEmpty else { throw KosaError("empty_scope", "Choose at least one kind of location to scan.") }
        let id = ID.make()
        let scope = JSON.encode(["categories": cats.map(\.rawValue), "projectRoots": projectRoots])
        do {
            try s.db.run("INSERT INTO cleanup_scans (id, kind, trigger, status, scope, idempotency_key, created_at, tz_name, free_metric) VALUES (?, 'cache', ?, 'queued', ?, ?, ?, ?, 'available')",
                         id, trigger, scope, idempotencyKey, Stamp.nowIso(), TimeZone.current.identifier)
        } catch let e as DatabaseError where e.isConstraint {
            throw KosaError("scan_in_progress", "A scan is already running. Wait for it to finish.")
        }
        AuditLog.record(s.db, correlation: id, event: "scan.created", subjectType: "scan", subjectId: id, detail: ["trigger": trigger, "categories": cats.map(\.rawValue).joined(separator: ",")], home: s.config.home)
        return id
    }

    private static func progress(_ s: Services, _ id: String, _ text: String) { _ = try? s.db.run("UPDATE cleanup_scans SET progress = ? WHERE id = ? AND status = 'running'", text, id) }

    struct NewTarget { var ruleId: String?; var type = "path"; var canonical: String; var display: String; var root: String; var category: String; var tool: String
        var cls: Classification; var conf: Confidence; var reason = "rule_match"; var explanation: String; var single = false; var bytes: Int64 = 0; var files = 0; var newest: String? = nil; var link: String? = nil; var dataless = 0
        var low: Int64? = nil; var hardlink: Int64 = 0; var cloneShared: Int64? = nil
        var projectRoot: String? = nil; var lastActivity: String? = nil }

    /// Runs a queued scan. Every target is written in one transaction with the status change.
    public static func run(_ s: Services, scanId: String) async {
        guard let row = try? s.db.one("SELECT * FROM cleanup_scans WHERE id = ? AND status = 'queued'", scanId) else { return }
        _ = try? s.db.run("UPDATE cleanup_scans SET status = 'running', started_at = ?, progress = 'Starting' WHERE id = ?", Stamp.nowIso(), scanId)
        let log = s.log.with(correlation: scanId)
        do {
            let scope = JSON.decode(row.string("scope"), as: [String: [String]].self) ?? [:]
            let categories = Set((scope["categories"] ?? []).compactMap(TargetCategory.init(rawValue:)))
            let rules = try Rules.active(s.db)
            // Rules still awaiting their check on this Mac are never offered on the
            // real disk (Rules.awaitingVerification); the sandbox exercises them.
            let wanted = offered(rules.filter { $0.category == .protected || categories.contains($0.category) }, mode: s.config.mode)
            var out: [NewTarget] = []
            var coverage: [Coverage] = []
            let home = s.config.home
            // COUPLING: one ledger for the whole scan, so a file is counted once
            // however many targets reach it; the first target to reach it keeps
            // the bytes. That makes sizes depend on order, so the order is fixed:
            // rules by key (Rules.active sorts them), entries by name.
            let ledger = PathSafety.InodeLedger()
            let measureFor: (SafetyRule, String) -> PathSafety.Measurement = { (rule: SafetyRule, p: String) -> PathSafety.Measurement in
                let priv: ((String) -> Int64?)? = Rules.cloneAwareKeys.contains(rule.key) ? { PathSafety.privateSize($0) } : nil
                return PathSafety.measure(p, mode: s.config.sizeMode, entryCap: s.config.scanEntryCap, ledger: ledger, privateSize: priv)
            }
            let projectRoots = scope["projectRoots"] ?? []
            // COUPLING: Access.locations is the one list of places Kośarakṣaka
            // reads; the Full Disk Access check (Access.check) probes the same
            // list. Every root walked below is also probed here first, so a
            // location macOS refuses is recorded as not scanned, never as empty.
            let probed = Dictionary(s.access.probe(Access.locations(rules: wanted, projectRoots: projectRoots, home: home)).map { ($0.path, $0.state) }, uniquingKeysWith: { a, _ in a })
            for rule in wanted {
                progress(s, scanId, "Checking \(rule.ownerTool)")
                switch rule.match {
                case .tool(let t): await scanTool(s, rule, t, &out); continue
                case .sentinel: continue
                default: break
                }
                let declared = PathSafety.expandHome(rule.rootTemplate, home: home)
                let shown = PathSafety.display(declared, home: home)
                if let refused = probed[declared].flatMap(Self.coverageState) {
                    coverage.append(Coverage(ruleKey: rule.key, ruleVersion: rule.version, rootDisplay: shown, state: refused, note: Self.note(refused, declared, home: home)))
                    continue
                }
                let root: PathSafety.Root
                switch PathSafety.resolveRoot(rule.rootTemplate, home: home) {
                case .success(let r): root = r
                case .failure(let e):
                    if e.failure == .rootOutsideHome { out.append(escape(rule, declared, dest: nil, root: home, home: home)) }
                    else {
                        let state: Coverage.State = e.failure == .missing ? .missing : e.failure == .needsFullDiskAccess ? .notScannedFDA : .notReadable
                        coverage.append(Coverage(ruleKey: rule.key, ruleVersion: rule.version, rootDisplay: shown, state: state, note: Self.note(state, declared, home: home)))
                    }
                    continue
                }
                var denied = 0, deniedFDA = 0
                let measure: (String) -> PathSafety.Measurement = { p in let m = measureFor(rule, p); denied += m.denied; deniedFDA += m.deniedFDA; return m }
                switch rule.match {
                case .root:
                    out.append(fromRule(rule, root.real, root: root.real, home: home, measure(root.real)))
                    rejectEscapingLinks(rule, root.real, home: home, &out)
                case .children, .files:
                    let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.real)) ?? []).sorted()
                    for name in names where !name.hasPrefix(".") {
                        let abs = (root.real as NSString).appendingPathComponent(name)
                        guard let entry = try? PathSafety.inspect(abs, allowedRoot: root.real) else { continue }
                        switch (rule.match, entry) {
                        case (_, .symlink(let escapes, let dest)) where escapes: out.append(escape(rule, abs, dest: dest, root: root.real, home: home))
                        case (.children, .dir): out.append(fromRule(rule, abs, root: root.real, home: home, measure(abs)))
                        case (.files(let glob), .file(let st)) where matches(glob, name):
                            _ = st   // matched as a regular file; measure() re-reads it with the scan's ledger
                            var t = fromRule(rule, abs, root: root.real, home: home, measure(abs))
                            t.single = true; out.append(t)
                        default: break
                        }
                    }
                default: break
                }
                coverage.append(Coverage(ruleKey: rule.key, ruleVersion: rule.version, rootDisplay: shown, state: denied > 0 ? .partial : .scanned, deniedCount: denied,
                                         note: denied > 0 ? Self.partialNote(denied: denied, fda: deniedFDA) : nil))
            }
            let projectRules = wanted.filter { if case .sentinel = $0.match { return true }; return false }
            if !projectRules.isEmpty { await scanProjects(s, scanId, roots: projectRoots, rules: projectRules, probed: probed, measure: measureFor, &out, &coverage) }

            keepNewestDeviceSupport(&out, rules: wanted)
            dedupe(&out, &coverage, rules: wanted)
            progress(s, scanId, "Listing local snapshots")
            let snaps: [LocalSnapshot]? = try? await s.snapshots.list(volume: "/")
            let vol = try? await s.volumes.primary()
            try s.db.transaction {
                for t in out {
                    try s.db.run("""
                        INSERT OR IGNORE INTO cleanup_targets (id, scan_id, rule_id, target_type, canonical_path, display_path, allowed_root, category, owner_tool, classification, confidence,
                          reason_code, explanation, is_single_file, size_bytes_est, file_count, newest_mtime, link_target, selected, created_at, dataless_files,
                          size_bytes_low, hardlink_bytes, clone_shared_bytes, project_root, project_last_activity)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
                        """, ID.make(), scanId, t.ruleId, t.type, t.canonical, t.display, t.root, t.category, t.tool, t.cls.rawValue, t.conf.rawValue,
                        t.reason, t.explanation, t.single, max(0, t.bytes), t.files, t.newest, t.link, Stamp.nowIso(), t.dataless,
                        t.low.map { max(0, $0) }, max(0, t.hardlink), t.cloneShared.map { max(0, $0) }, t.projectRoot, t.lastActivity)
                }
                for snap in snaps ?? [] {
                    try s.db.run("INSERT OR IGNORE INTO snapshot_observations (id, scan_id, observed_at, name, snapshot_date, creator, bytes) VALUES (?, ?, ?, ?, ?, ?, ?)",
                                 ID.make(), scanId, Stamp.nowIso(), snap.name, snap.date.map(Stamp.iso), Snapshot.creatorText(snap.creator), snap.bytes)
                }
                try s.db.run("UPDATE cleanup_scans SET snapshot_state = ? WHERE id = ?", snaps == nil ? "unknown" : "listed", scanId)
                for c in coverage {
                    try s.db.run("INSERT OR REPLACE INTO scan_coverage (scan_id, rule_key, rule_version, root_display, state, denied_count, note) VALUES (?, ?, ?, ?, ?, ?, ?)",
                                 scanId, c.ruleKey, c.ruleVersion, c.rootDisplay, c.state.rawValue, c.deniedCount, c.note)
                }
                try s.db.run("UPDATE cleanup_scans SET status = 'succeeded', finished_at = ?, rules_digest = ?, volume_free = ?, volume_total = ?, progress = NULL WHERE id = ? AND status = 'running'",
                             Stamp.nowIso(), Rules.digest(rules), vol?.free, vol?.total, scanId)
            }
            AuditLog.record(s.db, correlation: scanId, event: "scan.succeeded", subjectType: "scan", subjectId: scanId, detail: ["targets": "\(out.count)"], home: home)
            log.info("scan finished", ["targets": "\(out.count)"])
        } catch {
            log.error("scan failed", ["error": "\(error)"])
            _ = try? s.db.run("UPDATE cleanup_scans SET status = 'failed', finished_at = ?, error_code = 'scan_error', error_message = ?, progress = NULL WHERE id = ? AND status = 'running'",
                              Stamp.nowIso(), String("\(error)".prefix(500)), scanId)
            AuditLog.record(s.db, correlation: scanId, event: "scan.failed", subjectType: "scan", subjectId: scanId, detail: ["error": "\(error)"], home: s.config.home)
        }
    }

    /// The rules a scan may use: on the real disk, never one still awaiting its
    /// check on this Mac (Rules.awaitingVerification).
    public static func offered(_ rules: [SafetyRule], mode: KosaConfig.Mode) -> [SafetyRule] {
        mode == .real ? rules.filter { !Rules.awaitingVerification.contains($0.key) } : rules
    }

    /// Two rules can reach one folder (say, through a link inside home). Only the
    /// first is kept as a target, by (volume, inode) rather than by path, so
    /// its bytes are never counted twice; the later rule's coverage says why.
    static func dedupe(_ out: inout [NewTarget], _ coverage: inout [Coverage], rules: [SafetyRule]) {
        let keyOf = Dictionary(rules.map { ($0.id, $0.key) }, uniquingKeysWith: { a, _ in a })
        var seen: [VolumeTopology.Identity: String] = [:]
        out = out.filter { t in
            guard t.type == "path", let id = VolumeTopology.identity(t.canonical) else { return true }
            guard let first = seen[id] else { seen[id] = t.ruleId.flatMap { keyOf[$0] } ?? "?"; return true }
            let key = t.ruleId.flatMap { keyOf[$0] } ?? "?"
            let note = "duplicate_of \(first): \(t.display) is the same folder, counted once."
            if let i = coverage.firstIndex(where: { $0.ruleKey == key && $0.rootDisplay == t.display }) { coverage[i].note = note }
            else { coverage.append(Coverage(ruleKey: key, ruleVersion: rules.first { $0.key == key }?.version ?? 0, rootDisplay: t.display, state: .scanned, note: note)) }
            return false
        }
    }

    /// What one location scan said, for the list. Missing locations are recorded but are not gaps.
    public static func coverage(_ db: Database, scanId: String) throws -> [Coverage] {
        try db.all("SELECT * FROM scan_coverage WHERE scan_id = ? ORDER BY rule_key, root_display", scanId).map(Coverage.init)
    }

    /// A probe answer that stops a location being scanned at all; nil to go ahead.
    static func coverageState(_ state: AccessState) -> Coverage.State? {
        switch state {
        case .readable: nil
        case .needsFullDiskAccess: .notScannedFDA
        case .notPermitted, .error: .notReadable
        case .missing: .missing
        }
    }

    static func note(_ state: Coverage.State, _ path: String, home: String) -> String? {
        switch state {
        case .notScannedFDA:
            // Documents, Desktop and Downloads have their own macOS permission,
            // which Full Disk Access also covers.
            let personal = ["Documents", "Desktop", "Downloads"].contains { PathSafety.isWithin(root: (home as NSString).appendingPathComponent($0), path) }
            return personal ? "macOS asks separately for Documents, Desktop and Downloads. Allow it in Privacy & Security › Files and Folders, or grant Full Disk Access."
                            : "macOS refused to let Kośarakṣaka look here. Full Disk Access allows it."
        case .notReadable: return "This folder’s permissions do not let you read it. Full Disk Access would not help."
        default: return nil
        }
    }

    static func partialNote(denied: Int, fda: Int) -> String {
        let folders = denied == 1 ? "1 folder" : "\(denied) folders"
        return fda > 0 ? "\(folders) inside could not be read; macOS refused \(fda == denied ? "them" : "\(fda) of them") (Full Disk Access allows it). Sizes here are low."
                       : "\(folders) inside could not be read because of their permissions. Sizes here are low."
    }

    static func matches(_ glob: String, _ name: String) -> Bool {
        let pattern = "^" + glob.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: ".*") + "$"
        return name.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func fromRule(_ rule: SafetyRule, _ abs: String, root: String, home: String, _ m: PathSafety.Measurement) -> NewTarget {
        if m.datalessFiles > 0 {
            // Deleting a file kept only in iCloud deletes it from iCloud: never offered.
            let n = m.datalessFiles == 1 ? "1 file" : "\(m.datalessFiles) files"
            return NewTarget(ruleId: rule.id, canonical: abs, display: PathSafety.display(abs, home: home), root: root, category: TargetCategory.protected.rawValue, tool: rule.ownerTool,
                             cls: .protected, conf: .high, reason: "cloud_placeholder",
                             explanation: "Contains \(n) kept only in iCloud. Removing them would delete them from iCloud, so this is never removed.",
                             bytes: m.bytes, files: m.files, newest: m.newest > 0 ? Stamp.iso(Date(timeIntervalSince1970: m.newest)) : nil, dataless: m.datalessFiles)
        }
        return NewTarget(ruleId: rule.id, canonical: abs, display: PathSafety.display(abs, home: home), root: root, category: rule.category.rawValue, tool: rule.ownerTool,
                  cls: rule.classification, conf: m.truncated || m.denied > 0 ? .low : rule.confidence,   // a size missing refused folders is an underestimate
                   reason: m.truncated ? "estimate_truncated" : "rule_match",
                  explanation: rule.explanation + (m.denied > 0 ? " \(m.denied) folder(s) could not be read, so the estimate is low." : ""),
                  bytes: m.bytes, files: m.files, newest: m.newest > 0 ? Stamp.iso(Date(timeIntervalSince1970: m.newest)) : nil,
                  low: m.lowBytes, hardlink: m.hardlinkBytes, cloneShared: m.privateBytes.map { max(0, m.bytes - $0) })
    }

    static func escape(_ rule: SafetyRule, _ abs: String, dest: String?, root: String, home: String) -> NewTarget {
        let d = dest.map { PathSafety.display($0, home: home) }
        return NewTarget(ruleId: rule.id, canonical: abs, display: PathSafety.display(abs, home: home), root: root, category: TargetCategory.protected.rawValue, tool: rule.ownerTool,
                         cls: .protected, conf: .high, reason: "symlink_escape",
                         explanation: "A link inside \(PathSafety.display(root, home: home)) that points outside it\(d.map { " (to \($0))" } ?? ""). Rejected: neither the link nor its destination is touched.",
                         link: d)
    }

    /// Lists links at the top of a cache root that escape it, so the owner sees them.
    static func rejectEscapingLinks(_ rule: SafetyRule, _ root: String, home: String, _ out: inout [NewTarget]) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            let abs = (root as NSString).appendingPathComponent(name)
            if case .symlink(true, let dest)? = try? PathSafety.inspect(abs, allowedRoot: root) { out.append(escape(rule, abs, dest: dest, root: root, home: home)) }
        }
    }

    static func scanTool(_ s: Services, _ rule: SafetyRule, _ target: String, _ out: inout [NewTarget]) async {
        let tool = String(rule.rootTemplate.dropFirst("tool:".count))
        guard await s.tools.available(tool) else { return }
        if tool == "docker" { await scanDocker(s, rule, target, &out); return }
        // A rule that needs a minimum tool version is offered only when the version is known and new enough.
        if let gate = Rules.versionGates[rule.key] {
            guard let v = await s.tools.version(tool), gate(v) else { return }
        }
        let items: [ToolItem]
        do { items = try await s.tools.items(rule.key) } catch {
            out.append(NewTarget(ruleId: rule.id, type: "tool", canonical: "tool://\(tool)/\(target)", display: "\(rule.ownerTool) items", root: "tool://\(tool)",
                                 category: rule.category.rawValue, tool: rule.ownerTool, cls: .review, conf: .low, reason: "tool_not_running",
                                 explanation: "\(rule.ownerTool) did not answer when asked what it holds, so nothing here could be measured. Scan again later."))
            return
        }
        let home = s.config.home
        /// Bytes for an item: the tool's own figure, or its folder measured (inside home only).
        func size(_ it: ToolItem) -> Int64? {
            if let b = it.bytes { return b }
            guard let p = it.path, PathSafety.isWithin(root: home, p) else { return nil }
            return s.measure(p).bytes
        }
        if rule.cleanupArgv?.contains(Rules.itemToken) == true {
            for it in items {
                // A name the command could not take safely is never offered.
                guard let pattern = rule.itemPattern, Rules.itemAllowed(it.name, pattern: pattern) else { continue }
                let bytes = size(it)
                let kept = it.keep != nil
                out.append(NewTarget(ruleId: rule.id, type: "tool", canonical: "tool://\(tool)/\(it.name)", display: "\(rule.ownerTool) · \(it.note ?? it.name)", root: "tool://\(tool)",
                                     category: kept ? TargetCategory.protected.rawValue : rule.category.rawValue, tool: rule.ownerTool,
                                     cls: kept ? .protected : rule.classification, conf: bytes == nil ? .low : rule.confidence,
                                     reason: it.keep ?? (bytes == nil ? "unmeasured" : "rule_match"),
                                     explanation: kept ? Self.keepText(it.keep!, rule.ownerTool) : rule.explanation + (bytes == nil ? " Its size could not be measured, so it is never selected for you." : ""),
                                     bytes: bytes ?? 0))
            }
        } else {
            guard !items.isEmpty else { return }
            let sizes = items.map(size)
            let known = sizes.compactMap { $0 }
            out.append(NewTarget(ruleId: rule.id, type: "tool", canonical: "tool://\(tool)/\(target)", display: "\(rule.ownerTool) · \(items.count) item\(items.count == 1 ? "" : "s")", root: "tool://\(tool)",
                                 category: rule.category.rawValue, tool: rule.ownerTool, cls: rule.classification, conf: known.count == sizes.count ? rule.confidence : .low,
                                 reason: known.count == sizes.count ? "rule_match" : "unmeasured", explanation: rule.explanation, bytes: known.reduce(0, +)))
        }
    }

    /// DeviceSupport (T-031): within each platform's folder the newest OS
    /// version is kept for the scan, since a device on it may connect at any
    /// time; older ones are offered. A folder whose version cannot be read is
    /// left for review, never guessed.
    static func keepNewestDeviceSupport(_ out: inout [NewTarget], rules: [SafetyRule]) {
        let ids = Set(rules.filter { $0.key.hasPrefix("xcode.device-support") }.map(\.id))
        let byRule = Dictionary(grouping: out.indices.filter { out[$0].ruleId.map(ids.contains) == true && out[$0].cls != .protected }, by: { out[$0].ruleId! })
        for (_, idx) in byRule {
            let versions = idx.map { (i: $0, v: Rules.versionNumbers((out[$0].canonical as NSString).lastPathComponent)) }
            for x in versions where x.v.count < 2 {
                out[x.i].cls = .review; out[x.i].reason = "version_unknown"
                out[x.i].explanation = "Debug symbols whose OS version could not be read from the folder name, so they are left for you to judge."
            }
            guard let newest = versions.filter({ $0.v.count >= 2 }).max(by: { $0.v.lexicographicallyPrecedes($1.v) }) else { continue }
            out[newest.i].cls = .protected; out[newest.i].reason = "newest_kept"; out[newest.i].category = TargetCategory.protected.rawValue
            out[newest.i].explanation = "Debug symbols for the newest version here. Kept: a device on this version may connect, and copying them again takes a long time."
        }
    }

    static func keepText(_ code: String, _ tool: String) -> String {
        switch code {
        case "newest_kept": "The newest one for its platform is kept: \(tool) needs it for the current OS."
        case "in_use": "Still in use, so it is kept."
        case "not_deletable": "\(tool) reports it cannot be deleted, so it is kept."
        default: "Kept (\(code))."
        }
    }

    /// Docker (T-033): each kind of reclaimable space is its own item, from
    /// one report. Volumes are offered only by an engine new enough that
    /// pruning them leaves named volumes alone (23 and later).
    static func scanDocker(_ s: Services, _ rule: SafetyRule, _ target: String, _ out: inout [NewTarget]) async {
        let canonical = "tool://docker/\(target)", names = Self.dockerNames
        let usage: DockerUsage
        do { usage = try await s.tools.dockerUsage() } catch {
            // Installed but not answering, usually because it is not running. It
            // cannot be measured or cleaned now, so it is listed for review, never
            // as safe: "select all safe" must not pick an item that can only fail.
            guard rule.key == "docker.builder-cache" else { return }
            out.append(NewTarget(ruleId: rule.id, type: "tool", canonical: canonical, display: "Docker build cache", root: "tool://docker",
                                 category: rule.category.rawValue, tool: rule.ownerTool, cls: .review, conf: .low, reason: "tool_not_running",
                                 explanation: "Docker isn’t running, so its build cache could not be measured. Start Docker and scan again."))
            return
        }
        guard let bytes = Self.dockerBytes(usage, rule.key), bytes > 0 else { return }   // nothing to reclaim: not offered
        let context = usage.context.map { " Acts on the active Docker context: \($0)." } ?? ""
        var cls = rule.classification, reason = "rule_match", text = rule.explanation + context
        if rule.key == "docker.volumes-anonymous", (usage.majorVersion ?? 0) < 23 {
            cls = .protected; reason = "engine_too_old"
            text = "This Docker engine (\(usage.serverVersion ?? "version unknown")) would also remove named volumes when pruning, so volumes are kept. Docker 23 and later remove only anonymous ones."
        }
        out.append(NewTarget(ruleId: rule.id, type: "tool", canonical: canonical, display: names[rule.key] ?? "Docker", root: "tool://docker",
                             category: cls == .protected ? TargetCategory.protected.rawValue : rule.category.rawValue, tool: rule.ownerTool,
                             cls: cls, conf: rule.confidence, reason: reason, explanation: text, bytes: bytes))
    }

    static let dockerNames = ["docker.builder-cache": "Docker build cache", "docker.images-dangling": "Docker dangling images", "docker.containers-stopped": "Docker stopped containers",
                              "docker.images-unused": "Docker unused images", "docker.volumes-anonymous": "Docker anonymous volumes"]

    /// The bytes a Docker rule acts on, from one report.
    public static func dockerBytes(_ u: DockerUsage, _ key: String?) -> Int64? {
        switch key {
        case "docker.builder-cache": u.buildCache
        case "docker.images-dangling": u.danglingImages
        case "docker.containers-stopped": u.stoppedContainers
        case "docker.images-unused": u.unusedImages
        case "docker.volumes-anonymous": u.anonymousVolumes
        default: nil
        }
    }

    /// Walks each project root (depth ≤ 4, no symlinks) for build output beside its sentinel file.
    static func scanProjects(_ s: Services, _ scanId: String, roots: [String], rules: [SafetyRule], probed: [String: AccessState],
                             measure measureFor: (SafetyRule, String) -> PathSafety.Measurement,
                             _ out: inout [NewTarget], _ coverage: inout [Coverage]) async {
        let home = s.config.home
        var repos: [String: RepoFacts] = [:]
        for template in roots {
            let declared = PathSafety.expandHome(template, home: home), shown = PathSafety.display(declared, home: home)
            // iCloud Drive and File Provider folders are never walked: their files
            // may be kept only in the cloud. (Settings also refuses them.)
            if PathSafety.isInsideFileProvider(declared) {
                coverage.append(Coverage(ruleKey: "projects", ruleVersion: 0, rootDisplay: shown, state: .skippedCloud, note: "Kept in iCloud or a cloud storage app, so it is not scanned."))
                continue
            }
            if let refused = probed[declared].flatMap(coverageState) {
                coverage.append(Coverage(ruleKey: "projects", ruleVersion: 0, rootDisplay: shown, state: refused, note: note(refused, declared, home: home)))
                continue
            }
            guard case .success(let root) = PathSafety.resolveRoot(template, home: home), root.isDir else {
                coverage.append(Coverage(ruleKey: "projects", ruleVersion: 0, rootDisplay: shown, state: .missing))
                continue
            }
            progress(s, scanId, "Looking for build output in \(PathSafety.display(root.real, home: home))")
            var denied = 0, deniedFDA = 0
            var stack = [(root.real, 0)]
            defer {
                coverage.append(Coverage(ruleKey: "projects", ruleVersion: 0, rootDisplay: shown, state: denied > 0 ? .partial : .scanned, deniedCount: denied,
                                         note: denied > 0 ? partialNote(denied: denied, fda: deniedFDA) : nil))
            }
            while let (dir, depth) = stack.popLast() {
                guard let names = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() else {
                    let e = PathSafety.listingErrno(dir)
                    if e == EPERM { denied += 1; deniedFDA += 1 } else if e == EACCES { denied += 1 }
                    continue
                }
                let set = Set(names)
                for rule in rules {
                    guard case .sentinel(let d, let sentinels, let prefix, let requireAny) = rule.match, set.contains(d) else { continue }
                    let hasSentinel = sentinels.isEmpty ? names.contains { prefix.map($0.hasPrefix) ?? false } : sentinels.contains { set.contains($0) }
                    guard hasSentinel, requireAny.isEmpty || requireAny.contains(where: set.contains) else { continue }
                    let abs = (dir as NSString).appendingPathComponent(d)
                    switch try? PathSafety.inspect(abs, allowedRoot: root.real) {
                    case .symlink(true, let dest)?: out.append(escape(rule, abs, dest: dest, root: root.real, home: home))
                    case .dir?:
                        let m = measureFor(rule, abs); denied += m.denied; deniedFDA += m.deniedFDA
                        var t = fromRule(rule, abs, root: root.real, home: home, m)
                        t.projectRoot = PathSafety.display(dir, home: home)
                        t.lastActivity = lastActivity(dir, excluding: d)
                        await gitGate(s, &t, project: dir, artifact: abs, repos: &repos)
                        out.append(t)
                    default: break
                    }
                }
                guard depth < 4 else { continue }
                for n in names where !n.hasPrefix(".") && !skipDirs.contains(n) {
                    let p = (dir as NSString).appendingPathComponent(n)
                    if (try? PathSafety.lstat(p))?.isDir == true { stack.append((p, depth + 1)) }
                }
            }
        }
    }

    // MARK: Projects under git (T-016, D-8)

    /// What git said about one repository, asked once per scan.
    struct RepoFacts { var dirty = false; var ahead: Int?; var hasUpstream = false; var failed = false }

    /// Build output in a project with work git has not safely stored elsewhere is
    /// protected for this scan (D-8): not ignored (git tracks it), uncommitted or
    /// untracked changes, commits not pushed, or no upstream to tell. If git fails
    /// or times out, the project is protected too. Outside any repository the
    /// rule's own tier applies, with a note.
    static func gitGate(_ s: Services, _ t: inout NewTarget, project: String, artifact: String, repos: inout [String: RepoFacts]) async {
        guard t.cls != .protected else { return }
        guard hasGitAncestor(project) else {
            t.explanation += " This project is not under version control."
            return
        }
        func protect(_ code: String, _ text: String) { t.cls = .protected; t.reason = code; t.explanation = text }
        do {
            guard let top = try await s.git.topLevel(project) else {
                return protect("git_unknown", "git could not read this project's repository, so Kośarakṣaka cannot tell whether work would be lost. Kept for this scan.")
            }
            guard try await s.git.isIgnored(repo: top, path: artifact) else {
                return protect("git_tracked", "git does not ignore this folder, so it may be part of the repository. Kept for this scan.")
            }
            var facts: RepoFacts
            if let known = repos[top] { facts = known } else {
                facts = RepoFacts()
                let st = try await s.git.status(top)
                facts.dirty = st.dirty + st.untracked > 0
                facts.hasUpstream = st.upstream != nil
                if facts.hasUpstream { facts.ahead = try await s.git.aheadOfUpstream(top) }
                repos[top] = facts
            }
            if facts.dirty {
                return protect("git_uncommitted", "The project has changes that are not committed. Kept until they are, so nothing in progress is disturbed.")
            }
            if !facts.hasUpstream {
                return protect("git_unpushed_unknown", "The project's branch has no upstream, so Kośarakṣaka cannot tell whether its work is pushed. Kept for this scan.")
            }
            if let n = facts.ahead, n > 0 {
                return protect("git_unpushed", "The project has \(n) commit\(n == 1 ? "" : "s") not pushed to its upstream. Kept until they are pushed.")
            }
        } catch {
            protect("git_unknown", "git did not answer for this project (it failed or timed out), so it is kept for this scan.")
        }
    }

    /// Whether `path` or a folder above it holds a `.git` entry. Answered from
    /// the file system, so a project outside any repository costs no git call,
    /// and a broken repository is still known to be one.
    static func hasGitAncestor(_ path: String) -> Bool {
        var p = path
        while true {
            if (try? PathSafety.lstat((p as NSString).appendingPathComponent(".git"))) != nil { return true }
            let up = (p as NSString).deletingLastPathComponent
            if up == p || up.isEmpty { return false }
            p = up
        }
    }

    /// The newest change in a project, outside its build folder, .git and other
    /// build folders: a cheap walk (3 levels, 3000 entries at most).
    static func lastActivity(_ project: String, excluding artifact: String) -> String? {
        var newest: TimeInterval = 0, seen = 0
        var stack = [(project, 0)]
        while let (dir, depth) = stack.popLast(), seen < 3000 {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n != ".git" && !(depth == 0 && n == artifact) && !skipDirs.contains(n) {
                seen += 1
                let p = (dir as NSString).appendingPathComponent(n)
                var st = Darwin.stat()
                guard Darwin.lstat(p, &st) == 0 else { continue }
                newest = max(newest, TimeInterval(st.st_mtimespec.tv_sec))
                if st.st_mode & S_IFMT == S_IFDIR && depth < 3 { stack.append((p, depth + 1)) }
            }
        }
        return newest > 0 ? Stamp.iso(Date(timeIntervalSince1970: newest)) : nil
    }

    // MARK: Comparing scans (T-028, shared with T-041)

    /// What changed between two scans, matched by rule and path. Ids are
    /// target ids: `new`, `grown` and `shrunk` from the later scan, `gone`
    /// from the earlier one.
    public struct ScanDiff: Sendable, Equatable {
        public var new: Set<String> = [], grown: Set<String> = [], shrunk: Set<String> = [], gone: Set<String> = []
        public init() {}
    }

    /// A size change counts when it is at least 5% and at least 50 MB.
    public static func diff(_ db: Database, from: String, to: String) throws -> ScanDiff {
        func key(_ t: Target) -> String { "\(t.ruleKey ?? "?")|\(t.canonicalPath)" }
        let before = Dictionary(try targets(db, scanId: from).map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(try targets(db, scanId: to).map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        var d = ScanDiff()
        for (k, t) in after {
            guard let old = before[k] else { d.new.insert(t.id); continue }
            let change = t.sizeBytes - old.sizeBytes
            if abs(change) >= 50_000_000 && Double(abs(change)) >= 0.05 * Double(max(1, old.sizeBytes)) {
                if change > 0 { d.grown.insert(t.id) } else { d.shrunk.insert(t.id) }
            }
        }
        for (k, t) in before where after[k] == nil { d.gone.insert(t.id) }
        return d
    }

    /// One line of a comparison (T-041): what changed for one location.
    public struct Change: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable { case new, grown, shrunk, gone }
        public var id: String { kind.rawValue + display }
        public let kind: Kind, display: String, before: Int64?, after: Int64?
        /// Rule versions differed between the scans (keyed by rule, so still compared).
        public let ruleChanged: Bool
        public var growth: Int64 { (after ?? 0) - (before ?? 0) }
    }

    /// The comparison between two scans, largest growth first, then the
    /// largest shrink (T-041). Keyed by rule and path, not rule version.
    public static func compare(_ db: Database, from: String, to: String) throws -> [Change] {
        let d = try diff(db, from: from, to: to)
        let a = Dictionary(uniqueKeysWithValues: try targets(db, scanId: from).map { ($0.id, $0) })
        let b = Dictionary(uniqueKeysWithValues: try targets(db, scanId: to).map { ($0.id, $0) })
        let beforeByKey = Dictionary(a.values.map { ("\($0.ruleKey ?? "?")|\($0.canonicalPath)", $0) }, uniquingKeysWith: { x, _ in x })
        var out: [Change] = []
        for id in d.new { if let t = b[id] { out.append(Change(kind: .new, display: t.displayPath, before: nil, after: t.sizeBytes, ruleChanged: false)) } }
        for id in d.grown.union(d.shrunk) {
            guard let t = b[id], let old = beforeByKey["\(t.ruleKey ?? "?")|\(t.canonicalPath)"] else { continue }
            out.append(Change(kind: d.grown.contains(id) ? .grown : .shrunk, display: t.displayPath, before: old.sizeBytes, after: t.sizeBytes, ruleChanged: old.ruleVersion != t.ruleVersion))
        }
        for id in d.gone { if let t = a[id] { out.append(Change(kind: .gone, display: t.displayPath, before: t.sizeBytes, after: nil, ruleChanged: false)) } }
        return out.sorted { $0.growth != $1.growth ? $0.growth > $1.growth : $0.display < $1.display }
    }

    /// The finished scan before this one, if any.
    public static func previous(_ db: Database, before scanId: String) throws -> Scan? {
        guard let s = try scan(db, scanId) else { return nil }
        return try db.one("SELECT * FROM cleanup_scans WHERE kind = 'cache' AND status IN ('succeeded','archived') AND created_at < ? ORDER BY created_at DESC LIMIT 1", s.createdAt).map(Scan.init)
    }

    // MARK: Queries

    /// The local snapshots a scan saw, or nil when they could not be listed.
    public static func snapshots(_ db: Database, scanId: String) throws -> [LocalSnapshot]? {
        guard try db.one("SELECT snapshot_state FROM cleanup_scans WHERE id = ?", scanId)?.string("snapshot_state") == "listed" else { return nil }
        return try db.all("SELECT * FROM snapshot_observations WHERE scan_id = ? ORDER BY snapshot_date DESC, name", scanId).map { r in
            LocalSnapshot(name: r.text("name"), date: Stamp.parse(r.string("snapshot_date")), creator: Snapshot.creator(r.text("creator")), bytes: r.int("bytes"))
        }
    }

    public static func scan(_ db: Database, _ id: String) throws -> Scan? { try db.one("SELECT * FROM cleanup_scans WHERE id = ?", id).map(Scan.init) }
    public static func latest(_ db: Database, kind: String = "cache") throws -> Scan? {
        try db.one("SELECT * FROM cleanup_scans WHERE kind = ? AND status <> 'archived' AND trigger = 'user' ORDER BY created_at DESC LIMIT 1", kind).map(Scan.init)
    }
    public static func latestSucceeded(_ db: Database, kind: String = "cache") throws -> Scan? {
        try db.one("SELECT * FROM cleanup_scans WHERE kind = ? AND status = 'succeeded' ORDER BY created_at DESC LIMIT 1", kind).map(Scan.init)
    }
    public static func history(_ db: Database, limit: Int = 50) throws -> [Scan] {
        try db.all("SELECT * FROM cleanup_scans WHERE kind = 'cache' ORDER BY created_at DESC LIMIT ?", limit).map(Scan.init)
    }

    public static func targets(_ db: Database, scanId: String, category: TargetCategory? = nil, classification: Classification? = nil, confidence: Confidence? = nil) throws -> [Target] {
        var sql = "SELECT t.*, r.cleanup_argv, r.rule_key, r.version AS rule_version, r.regenerates_on, r.cost_hint FROM cleanup_targets t LEFT JOIN safety_rules r ON r.id = t.rule_id WHERE t.scan_id = ?"
        var params: [SQLBindable] = [scanId]
        if let category { sql += " AND t.category = ?"; params.append(category.rawValue) }
        if let classification { sql += " AND t.classification = ?"; params.append(classification.rawValue) }
        if let confidence { sql += " AND t.confidence = ?"; params.append(confidence.rawValue) }
        return try db.all(sql + " ORDER BY t.size_bytes_est DESC, t.display_path", params).map(Target.init)
    }

    /// Selection is persisted state: protected targets are refused here and by the CHECK constraint.
    @discardableResult
    public static func setSelected(_ s: Services, scanId: String, targetIds: [String], selected: Bool) throws -> Int {
        guard let scan = try scan(s.db, scanId) else { throw KosaError("not_found", "That scan no longer exists.") }
        guard scan.status == "succeeded" else { throw KosaError("scan_not_ready", "This scan is not finished or has been archived.") }
        // Items a cleanup already dealt with in this scan stay unselected: their
        // measured sizes are out of date until the next scan.
        let settled = selected ? try Cleanup.settled(s.db, scanId: scanId) : [:]
        return try s.db.transaction {
            var changed = 0
            for id in targetIds.prefix(1000) where settled[id] == nil {
                guard let t = try s.db.one("SELECT classification FROM cleanup_targets WHERE id = ? AND scan_id = ?", id, scanId) else { throw KosaError("not_found", "One of those items is not part of this scan.") }
                if selected && t.text("classification") == Classification.protected.rawValue { throw KosaError("protected_target", "Protected items can never be selected for removal.") }
                changed += try s.db.run("UPDATE cleanup_targets SET selected = ? WHERE id = ?", selected, id)
            }
            return changed
        }
    }

    public static func archive(_ s: Services, scanId: String) throws {
        let n = try s.db.run("UPDATE cleanup_scans SET status = 'archived', archived_at = ? WHERE id = ? AND status IN ('succeeded','failed','interrupted')", Stamp.nowIso(), scanId)
        guard n > 0 else { throw KosaError("not_archivable", "Only a finished scan can be archived.") }
        AuditLog.record(s.db, correlation: scanId, event: "scan.archived", subjectType: "scan", subjectId: scanId, home: s.config.home)
    }

    /// Retention: archived scans older than 90 days lose their targets (runs keep their own copies of paths).
    public static func prune(_ db: Database, now: Date = Date()) throws -> Int {
        let cutoff = Stamp.iso(now.addingTimeInterval(-90 * 86400))
        return try db.run("DELETE FROM cleanup_targets WHERE scan_id IN (SELECT id FROM cleanup_scans WHERE status = 'archived' AND archived_at < ?) AND id NOT IN (SELECT target_id FROM cleanup_run_items WHERE target_id IS NOT NULL)", cutoff)
    }
}

extension Services {
    func measure(_ path: String) -> PathSafety.Measurement { PathSafety.measure(path, mode: config.sizeMode, entryCap: config.scanEntryCap) }
}

/// How a snapshot's maker is stored.
enum Snapshot {
    static func creatorText(_ c: LocalSnapshot.Creator) -> String {
        switch c { case .timeMachine: "time_machine"; case .other(let n): "other:" + n; case .unknown: "unknown" }
    }
    static func creator(_ s: String) -> LocalSnapshot.Creator {
        if s == "time_machine" { return .timeMachine }
        if s.hasPrefix("other:") { return .other(String(s.dropFirst(6))) }
        return .unknown
    }
}
