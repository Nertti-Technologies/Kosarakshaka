import Foundation

public struct WorktreeReason: Sendable, Codable, Equatable, Hashable { public let code: String; public let text: String }

public struct WorktreeFacts: Sendable, Equatable {
    public var isMain = false, branch: String? = nil, detached = false, locked = false
    public var dirty = 0, untracked = 0
    public var ahead: Int? = nil, merged: Bool? = nil, upstream: String? = nil
    public var error: String? = nil
    public init(isMain: Bool = false, branch: String? = nil, detached: Bool = false, locked: Bool = false, dirty: Int = 0, untracked: Int = 0, ahead: Int? = nil, merged: Bool? = nil, upstream: String? = nil, error: String? = nil) {
        self.isMain = isMain; self.branch = branch; self.detached = detached; self.locked = locked; self.dirty = dirty; self.untracked = untracked
        self.ahead = ahead; self.merged = merged; self.upstream = upstream; self.error = error
    }
}

public struct WorktreeAudit: Sendable, Identifiable, Equatable {
    public let id: String, scanId: String, repoPath: String, worktreePath: String
    public let isMain: Bool, branch: String?, headSha: String?, integrationRef: String
    public let dirty: Int, untracked: Int, ahead: Int?, upstream: String?, merged: Bool?, locked: Bool
    public let sizeBytes: Int64, verdict: String, reasons: [WorktreeReason], status: String, auditedAt: String
    init(_ r: Row) {
        id = r.text("id"); scanId = r.text("scan_id"); repoPath = r.text("repo_path"); worktreePath = r.text("worktree_path"); isMain = r.bool("is_main")
        branch = r.string("branch"); headSha = r.string("head_sha"); integrationRef = r.text("integration_ref"); dirty = r.intValue("dirty_tracked"); untracked = r.intValue("untracked_count")
        ahead = r.int("ahead_count").map(Int.init); upstream = r.string("upstream"); merged = r.int("merged").map { $0 != 0 }; locked = r.bool("locked")
        sizeBytes = r.int("size_bytes_est") ?? 0; verdict = r.text("verdict"); reasons = JSON.decode(r.string("reasons"), as: [WorktreeReason].self) ?? []
        status = r.text("status"); auditedAt = r.text("audited_at")
    }
    public var isRemovable: Bool { verdict == "removable" && status == "audited" }
}

/// Git worktree audit (business rule 4): a worktree may be removed only when
/// git reports it clean and every commit is reachable from the integration
/// branch. Dirty, unique, ahead, detached, locked or unverifiable work is
/// read-only. Branches are never deleted; removal records where the branch pointed.
public enum Worktrees {
    /// The decision, as a pure function.
    public static func decide(_ f: WorktreeFacts) -> (verdict: String, reasons: [WorktreeReason]) {
        var r: [WorktreeReason] = []
        if let e = f.error { r.append(.init(code: "unverifiable", text: "Git could not answer (\(e)), so nothing can be proven. Left alone.")) }
        if f.isMain { r.append(.init(code: "main_worktree", text: "This is the repository itself, not an extra worktree.")) }
        if f.detached || f.branch == nil { r.append(.init(code: "detached", text: "No branch points here, so there is no merge evidence to check.")) }
        if f.locked { r.append(.init(code: "locked", text: "Git has this worktree locked.")) }
        if f.dirty > 0 { r.append(.init(code: "dirty", text: "\(f.dirty) file\(f.dirty == 1 ? "" : "s") with uncommitted changes.")) }
        if f.untracked > 0 { r.append(.init(code: "untracked", text: "\(f.untracked) untracked file\(f.untracked == 1 ? "" : "s") that exist nowhere else.")) }
        if let ahead = f.ahead {
            if ahead > 0 { r.append(.init(code: f.upstream == nil ? "unpushed" : "ahead", text: "\(ahead) commit\(ahead == 1 ? "" : "s") not on the integration branch\(f.upstream == nil ? ", never pushed" : "").")) }
        } else if f.error == nil { r.append(.init(code: "unverifiable", text: "The integration branch could not be found, so reachability cannot be checked.")) }
        if f.merged == false && (f.ahead ?? 0) == 0 { r.append(.init(code: "not_merged", text: "Its head is not part of the integration branch.")) }
        if f.merged == nil && f.error == nil && f.ahead != nil { r.append(.init(code: "unverifiable", text: "Merge status could not be checked.")) }
        let removable = r.isEmpty && f.merged == true && f.ahead == 0
        if removable { r.append(.init(code: "clean_merged", text: "Clean, nothing untracked, and every commit is on the integration branch. The folder may be removed; the branch stays.")) }
        return (removable ? "removable" : "preserved", r)
    }

    /// Repositories (a .git directory) under the owner's project folders, depth ≤ 3.
    public static func discoverRepos(_ s: Services, roots: [String]) -> [String] {
        var found: [String] = []
        for t in roots {
            guard case .success(let root) = PathSafety.resolveRoot(t, home: s.config.home), root.isDir else { continue }
            var stack = [(root.real, 0)]
            while let (dir, depth) = stack.popLast() {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
                if names.contains(".git"), (try? PathSafety.lstat((dir as NSString).appendingPathComponent(".git")))?.isDir == true { found.append(dir); continue }
                guard depth < 3 else { continue }
                for n in names where !n.hasPrefix(".") && n != "node_modules" && n != "target" {
                    let p = (dir as NSString).appendingPathComponent(n)
                    if (try? PathSafety.lstat(p))?.isDir == true { stack.append((p, depth + 1)) }
                }
            }
        }
        return found.sorted()
    }

    static func facts(_ s: Services, _ wt: WorktreeInfo, ref: String, integrationSha: String?) async -> WorktreeFacts {
        var f = WorktreeFacts(branch: wt.branch, detached: wt.detached, locked: wt.locked)
        do {
            let st = try await s.git.status(wt.path)
            f.dirty = st.dirty; f.untracked = st.untracked; f.upstream = st.upstream
            if integrationSha != nil { f.ahead = try await s.git.aheadOf(wt.path, ref); f.merged = try await s.git.isAncestor(wt.path, ref) }
        } catch { f.error = (error as? ProcessError)?.code == .timeout ? "timed out" : String(error.localizedDescription.prefix(120)) }
        return f
    }

    /// Audits every worktree of the given repositories into one worktree scan.
    public static func audit(_ s: Services, repos: [String], integrationRef: String, idempotencyKey: String) async throws -> String {
        if let dup = try s.db.one("SELECT id FROM cleanup_scans WHERE idempotency_key = ?", idempotencyKey) { return dup.text("id") }
        let home = s.config.home
        let clean = repos.prefix(50).compactMap { r -> String? in
            if case .success(let root) = PathSafety.resolveRoot(r.hasPrefix("/") ? PathSafety.display(r, home: home) : r, home: home) { return root.real }
            return nil
        }
        let scanId = ID.make()
        do {
            try s.db.run("INSERT INTO cleanup_scans (id, kind, status, scope, idempotency_key, created_at, started_at, tz_name, free_metric) VALUES (?, 'worktree', 'running', ?, ?, ?, ?, ?, 'available')",
                         scanId, JSON.encode(["repos": clean.map { PathSafety.display($0, home: home) }]), idempotencyKey, Stamp.nowIso(), Stamp.nowIso(), TimeZone.current.identifier)
        } catch let e as DatabaseError where e.isConstraint { throw KosaError("scan_in_progress", "A scan is already running. Try again when it finishes.") }
        struct Found { let repo: String; let wt: WorktreeInfo; let facts: WorktreeFacts; let sha: String?; let size: Int64 }
        var rows: [Found] = []
        for repo in clean {
            let list: [WorktreeInfo], sha: String?
            do { list = try await s.git.worktrees(repo); sha = await s.git.revParse(repo, integrationRef) }
            catch { rows.append(Found(repo: repo, wt: WorktreeInfo(path: repo), facts: WorktreeFacts(isMain: true, error: String(error.localizedDescription.prefix(120))), sha: nil, size: 0)); continue }
            for (i, wt) in list.enumerated() where !wt.bare && !wt.prunable {
                var f = await facts(s, wt, ref: integrationRef, integrationSha: sha)
                f.isMain = i == 0
                rows.append(Found(repo: repo, wt: wt, facts: f, sha: sha, size: PathSafety.measure(wt.path, mode: s.config.sizeMode, entryCap: 200_000).bytes))
            }
        }
        try s.db.transaction {
            for r in rows {
                let d = decide(r.facts)
                try s.db.run("""
                    INSERT INTO worktree_audits (id, scan_id, repo_path, worktree_path, is_main, branch, head_sha, integration_ref, integration_sha, dirty_tracked, untracked_count,
                      ahead_count, upstream, merged, locked, size_bytes_est, verdict, reasons, audited_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, ID.make(), scanId, PathSafety.display(r.repo, home: home), r.wt.path, r.facts.isMain, r.wt.branch, r.wt.head, integrationRef, r.sha, r.facts.dirty, r.facts.untracked,
                    r.facts.ahead, r.facts.upstream, r.facts.merged, r.wt.locked, r.size, d.verdict, JSON.encode(d.reasons), Stamp.nowIso())
            }
            try s.db.run("UPDATE cleanup_scans SET status = 'succeeded', finished_at = ? WHERE id = ?", Stamp.nowIso(), scanId)
        }
        AuditLog.record(s.db, correlation: scanId, event: "worktrees.audited", subjectType: "scan", subjectId: scanId, detail: ["repos": "\(clean.count)", "worktrees": "\(rows.count)"], home: home)
        return scanId
    }

    public static func audits(_ db: Database, scanId: String) throws -> [WorktreeAudit] {
        try db.all("SELECT * FROM worktree_audits WHERE scan_id = ? ORDER BY repo_path, is_main DESC, worktree_path", scanId).map(WorktreeAudit.init)
    }
    public static func audit(_ db: Database, id: String) throws -> WorktreeAudit? { try db.one("SELECT * FROM worktree_audits WHERE id = ?", id).map(WorktreeAudit.init) }

    /// Removes one clean, merged worktree after itemised confirmation: the owner
    /// types the branch name, the audit is repeated right before acting, and
    /// git removes the folder without --force. The branch is kept.
    public static func remove(_ s: Services, auditId: String, typedBranch: String, idempotencyKey: String) async throws -> String {
        guard let a = try audit(s.db, id: auditId) else { throw KosaError("not_found", "That worktree is no longer in your audits.") }
        guard a.verdict == "removable" else { throw KosaError("preserved", "This worktree is preserved and cannot be removed here.") }
        guard a.status == "audited" else { throw KosaError("bad_state", "This worktree is already \(a.status.replacingOccurrences(of: "_", with: " ")).") }
        guard typedBranch.trimmingCharacters(in: .whitespaces) == a.branch else { throw KosaError("confirm_mismatch", "Type the branch name “\(a.branch ?? "")” exactly to confirm.") }
        if let dup = try s.db.one("SELECT id FROM cleanup_runs WHERE idempotency_key = ?", idempotencyKey) { return dup.text("id") }
        let home = s.config.home
        guard case .success(let repoRoot) = PathSafety.resolveRoot(a.repoPath, home: home) else { throw KosaError("repo_missing", "The repository is no longer there.") }
        let repo = repoRoot.real
        // Re-audit immediately before acting.
        let list = (try? await s.git.worktrees(repo)) ?? []
        let sha = await s.git.revParse(repo, a.integrationRef)
        var fresh = WorktreeFacts(error: "the worktree no longer exists")
        if let wt = list.first(where: { $0.path == a.worktreePath }) { fresh = await facts(s, wt, ref: a.integrationRef, integrationSha: sha); fresh.isMain = list.first?.path == wt.path }
        let decision = decide(fresh)

        let runId = ID.make(), itemId = ID.make()
        try s.db.transaction {
            try s.db.run("INSERT INTO cleanup_runs (id, scan_id, kind, status, plan_hash, idempotency_key, estimated_bytes, created_at, confirmed_at, started_at, tz_name, free_metric) VALUES (?, ?, 'worktree', 'running', ?, ?, ?, ?, ?, ?, ?, 'available')",
                         runId, a.scanId, sha256("0|git_worktree_remove|" + a.worktreePath), idempotencyKey, a.sizeBytes, Stamp.nowIso(), Stamp.nowIso(), Stamp.nowIso(), TimeZone.current.identifier)
            try s.db.run("INSERT INTO cleanup_run_items (id, run_id, position, worktree_audit_id, path, display_path, action, group_key, estimated_bytes, head_sha, branch, outcome, started_at) VALUES (?, ?, 0, ?, ?, ?, 'git_worktree_remove', 'worktree', ?, ?, ?, 'running', ?)",
                         itemId, runId, a.id, a.worktreePath, PathSafety.display(a.worktreePath, home: home), a.sizeBytes, a.headSha, a.branch, Stamp.nowIso())
        }
        let freeBefore = try? await s.volumes.primary().free
        var outcome = "removed", code: String? = nil, message: String? = nil, before: Int64 = a.sizeBytes, after: Int64? = nil
        if decision.verdict != "removable" {
            outcome = "skipped"; code = "changed_since_audit"
            message = "The worktree changed since the audit: " + decision.reasons.map(\.text).joined(separator: " ")
            try s.db.run("UPDATE worktree_audits SET status = 'stale' WHERE id = ?", a.id)
        } else {
            do {
                before = PathSafety.measure(a.worktreePath, mode: s.config.sizeMode).bytes
                try await s.git.removeWorktree(repo: repo, path: a.worktreePath)
                after = 0
                try s.db.run("UPDATE worktree_audits SET status = 'removed' WHERE id = ?", a.id)
            } catch {
                outcome = "failed"; code = (error as? ProcessError)?.code.rawValue ?? "git_error"; message = String(error.localizedDescription.prefix(500))
                try s.db.run("UPDATE worktree_audits SET status = 'removal_failed' WHERE id = ?", a.id)
            }
        }
        let freeAfter = try? await s.volumes.primary().free
        try s.db.run("UPDATE cleanup_run_items SET outcome = ?, skip_reason = ?, error_code = ?, error_message = ?, bytes_before = ?, bytes_after = ?, finished_at = ? WHERE id = ?",
                     outcome, outcome == "skipped" ? code : nil, outcome == "failed" ? code : nil, message, before, after, Stamp.nowIso(), itemId)
        try s.db.run("UPDATE cleanup_runs SET status = ?, finished_at = ?, free_before = ?, free_after = ?, verified_bytes = ? WHERE id = ?",
                     outcome == "removed" ? "succeeded" : "failed", Stamp.nowIso(), freeBefore, freeAfter, outcome == "removed" ? before : Int64(0), runId)
        AuditLog.record(s.db, correlation: runId, event: "worktree.\(outcome)", subjectType: "worktree", subjectId: a.id,
                        detail: ["branch": a.branch ?? "", "head_sha": a.headSha ?? "", "path": a.worktreePath, "reason": code ?? ""], home: home)
        return runId
    }
}
