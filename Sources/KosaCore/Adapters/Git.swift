import Foundation

public struct WorktreeInfo: Sendable, Equatable {
    public var path: String
    public var head: String?
    public var branch: String?
    public var detached = false, locked = false, bare = false, prunable = false
}

public struct GitStatus: Sendable { public let dirty: Int; public let untracked: Int; public let upstream: String? }

/// Git, run for real in every mode: tests and the sandbox use real temporary
/// repositories, which is more trustworthy than a fake. Read-only commands
/// retry once; removal never retries and never passes --force.
public struct Git: Sendable {
    let runner: ProcessRunner
    let timeout: TimeInterval
    let env = ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"]
    public init(runner: ProcessRunner, timeout: TimeInterval = 10) { self.runner = runner; self.timeout = timeout }

    private func ro(_ repo: String, _ args: [String]) async throws -> String {
        try await runner.runReadOnly(["git", "-C", repo] + args, timeout: timeout, env: env).stdout
    }

    public func worktrees(_ repo: String) async throws -> [WorktreeInfo] {
        var list: [WorktreeInfo] = []
        for line in try await ro(repo, ["worktree", "list", "--porcelain"]).split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("worktree ") { list.append(WorktreeInfo(path: String(line.dropFirst(9)))) }
            else if list.isEmpty { continue }
            else if line.hasPrefix("HEAD ") { list[list.count - 1].head = String(line.dropFirst(5)) }
            else if line.hasPrefix("branch ") { list[list.count - 1].branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
            else if line == "detached" { list[list.count - 1].detached = true }
            else if line == "bare" { list[list.count - 1].bare = true }
            else if line.hasPrefix("locked") { list[list.count - 1].locked = true }
            else if line.hasPrefix("prunable") { list[list.count - 1].prunable = true }
        }
        return list
    }

    public func status(_ worktree: String) async throws -> GitStatus {
        var dirty = 0, untracked = 0, upstream: String? = nil
        for line in try await ro(worktree, ["status", "--porcelain=v2", "--branch", "--untracked-files=normal"]).split(separator: "\n") {
            if line.hasPrefix("# branch.upstream ") { upstream = String(line.dropFirst(18)) }
            else if line.hasPrefix("?") { untracked += 1 }
            else if line.hasPrefix("1 ") || line.hasPrefix("2 ") || line.hasPrefix("u ") { dirty += 1 }
        }
        return GitStatus(dirty: dirty, untracked: untracked, upstream: upstream)
    }

    public func revParse(_ repo: String, _ ref: String) async -> String? {
        let out = try? await ro(repo, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"])
        return out?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    public func aheadOf(_ worktree: String, _ ref: String) async throws -> Int {
        Int(try await ro(worktree, ["rev-list", "--count", "\(ref)..HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    public func isAncestor(_ worktree: String, _ ref: String) async throws -> Bool {
        do { _ = try await runner.run(["git", "-C", worktree, "merge-base", "--is-ancestor", "HEAD", ref], timeout: timeout, env: env); return true }
        catch let e as ProcessError where e.code == .exitNonZero && e.exitCode == 1 { return false }
    }

    /// The repository's top folder, or nil when git says the path is not in one.
    public func topLevel(_ path: String) async throws -> String? {
        do { return try await ro(path, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        catch let e as ProcessError where e.code == .exitNonZero && e.exitCode == 128 { return nil }
    }

    /// Whether git ignores `path` (check-ignore exits 0 when ignored, 1 when not).
    /// Not retried: exit 1 is an answer, not a failure.
    public func isIgnored(repo: String, path: String) async throws -> Bool {
        do { _ = try await runner.run(["git", "-C", repo, "check-ignore", "-q", "--", path], timeout: timeout, env: env); return true }
        catch let e as ProcessError where e.code == .exitNonZero && e.exitCode == 1 { return false }
    }

    /// Commits on HEAD that its upstream lacks; nil when the branch has no upstream.
    public func aheadOfUpstream(_ worktree: String) async throws -> Int? {
        guard try await status(worktree).upstream != nil else { return nil }
        return Int(try await ro(worktree, ["rev-list", "--count", "@{u}..HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Without --force: git itself refuses if anything is uncommitted.
    public func removeWorktree(repo: String, path: String) async throws {
        _ = try await runner.run(["git", "-C", repo, "worktree", "remove", path], timeout: timeout, env: env)
    }
}

extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
