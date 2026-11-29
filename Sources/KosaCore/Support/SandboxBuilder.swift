#if DEBUG || KOSA_TEST_HOOKS
import Foundation

/// Builds a sandbox home folder for development and tests (Debug builds only;
/// compiled out of Release). Large caches are sparse files: realistic sizes,
/// almost no real disk use. Every acceptance scenario is represented:
///  1. an allow-listed cache containing a symlink that escapes to ~/Documents;
///  2. a cache with a folder macOS will not let us read (permission denied),
///     a tool that fails (Docker not running), and safe reachable items;
///  3. a repository with dirty, clean-unpushed, clean-merged and detached worktrees.
public enum SandboxBuilder {
    static let GB: Double = 1e9

    @discardableResult
    public static func build(root: String, scale: Double = 1) throws -> (home: String, repo: String) {
        let fm = FileManager.default
        let home = (root as NSString).appendingPathComponent("home")
        release(home: home)
        if fm.fileExists(atPath: root) { try fm.removeItem(atPath: root) }
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        func p(_ rel: String) -> String { (home as NSString).appendingPathComponent(rel) }
        func sparse(_ rel: String, _ gb: Double) throws {
            let path = p(rel)
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: nil)
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try h.truncate(atOffset: UInt64(gb * GB * scale)); try h.close()
        }
        func folder(_ rel: String, _ gb: Double, files: Int = 4) throws { for i in 0..<files { try sparse("\(rel)/blob-\(i).bin", gb / Double(files)) } }
        func write(_ rel: String, _ text: String) throws {
            try fm.createDirectory(atPath: (p(rel) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: p(rel), atomically: true, encoding: .utf8)
        }

        try write("Documents/clients/contract.txt", "A user document. Kośarakṣaka must never touch this.\n")
        try folder("Library/Developer/Xcode/DerivedData/Kosa-abcdefghij", 20.1)
        try folder("Library/Developer/Xcode/DerivedData/Tools-klmnopqrst", 11.9)
        try folder("Library/Developer/Xcode/DerivedData/Web-uvwxyzabcd", 6.4)
        try folder("Library/Developer/Xcode/iOS DeviceSupport/18.6 (22G86)", 4.1)
        try folder("Library/Developer/CoreSimulator/Caches", 1.6)
        try folder("Library/Caches/Homebrew", 6.2)
        try folder("Library/Caches/Yarn", 3.0)
        try fm.createSymbolicLink(atPath: p("Library/Caches/Yarn/clients"), withDestinationPath: p("Documents/clients"))   // scenario 1
        try folder("Library/Caches/pip/wheels", 1.9)
        try folder("Library/Caches/pip/http", 0.9)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: p("Library/Caches/pip/http"))                       // scenario 2
        try folder(".npm/_cacache", 7.4)
        try folder(".cargo/registry/cache", 5.3)
        try folder("Library/Caches/CocoaPods", 0.4, files: 2)
        try sparse("Library/iTunes/iPhone Software Updates/iPhone17,1_18.6_22G86_Restore.ipsw", 14.2)
        try sparse("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", 32)
        try sparse(".ollama/models/blobs/sha256-4f2a9c91", 42)
        try folder(".rustup/toolchains/stable-aarch64-apple-darwin", 1.3, files: 2)

        try write("Code/api/Cargo.toml", "[package]\nname = \"api\"\n"); try folder("Code/api/target", 6.1)
        try write("Code/web/package.json", "{\"name\":\"web\"}\n"); try write("Code/web/package-lock.json", "{}\n"); try write("Code/web/next.config.mjs", "export default {}\n")
        try folder("Code/web/.next", 3.0); try folder("Code/web/node_modules", 1.2)
        try write("Code/tools/Cargo.toml", "[package]\nname = \"tools\"\n"); try folder("Code/tools/target", 5.1)

        // T-031 to T-037: more tools and locations.
        for v in ["16.4 (20E247)", "17.0 (21A329)", "17.4 (21E213)"] { try folder("Library/Developer/Xcode/iOS DeviceSupport/\(v)", 2.2, files: 2) }
        for v in ["10.4 (21T216)", "11.0 (22R349)"] { try folder("Library/Developer/Xcode/watchOS DeviceSupport/\(v)", 1.1, files: 2) }
        try folder("Library/Developer/Xcode/Archives/2026-09-01/Kosa 1-9-26.xcarchive/dSYMs", 0.3, files: 2)
        try folder("Library/Caches/JetBrains/IntelliJIdea2026.2", 0.9)
        try folder("Library/Logs/JetBrains/IntelliJIdea2026.2", 0.05, files: 2)
        try write("Library/Application Support/JetBrains/IntelliJIdea2026.2/options/ide.general.xml", "<application/>\n")
        try folder(".gradle/wrapper/dists/gradle-8.10-bin", 0.15, files: 2)
        try folder(".cache/huggingface/hub/models--meta--llama-3-8b", 2.0)
        try folder(".cache/huggingface/xet", 0.6, files: 2)
        try folder(".cache/uv", 0.8)
        try folder(".bun/install/cache", 0.5)
        try folder("Library/Caches/ms-playwright/chromium-1140", 0.4, files: 2)
        try folder("Library/Caches/ms-playwright/webkit-2070", 0.3, files: 2)
        let udids = ["2F1C7E44-5B6A-4C1D-9E0F-1A2B3C4D5E6F", "8A9B0C1D-2E3F-4A5B-8C7D-9E0F1A2B3C4D"]
        for u in udids { try folder("Library/Developer/CoreSimulator/Devices/\(u)", 0.7, files: 2) }
        try folder(".android/avd/Pixel_8_API_35.avd", 1.5)
        try folder(".nuget/packages", 1.2)
        try folder("Library/Caches/NuGet/v3-cache", 0.3, files: 2)

        // More project types (T-016), outside any repository.
        try write("Code/swiftpkg/Package.swift", "// swift-tools-version:6.0\n"); try folder("Code/swiftpkg/.build", 2.4)
        try write("Code/android/build.gradle.kts", "plugins {}\n"); try folder("Code/android/build", 1.7)
        try write("Code/ml/pyproject.toml", "[project]\nname = \"ml\"\n"); try folder("Code/ml/.venv", 1.1)
        try write("Code/ios/Podfile.lock", "PODFILE CHECKSUM: 0\n"); try folder("Code/ios/Pods", 0.9)
        try write("Code/site/nuxt.config.ts", "export default {}\n"); try folder("Code/site/.nuxt", 0.6)

        // Projects under git (T-016, D-8): only the clean, pushed one is offered.
        @discardableResult func gitProject(_ name: String, upstream: Bool = true, modulesGB: Double = 0.8) throws -> String {
            let dir = p("Code/git/\(name)"), bare = p(".sandbox-remotes/\(name).git")
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: bare, withIntermediateDirectories: true)
            try git(bare, "init", "-q", "--bare"); try git(dir, "init", "-q")
            try commit(dir, ".gitignore", "node_modules/\n", "Ignore installed packages")
            try commit(dir, "package.json", "{\"name\":\"\(name)\"}\n", "Add package")
            try commit(dir, "package-lock.json", "{}\n", "Add lockfile")
            if upstream {
                try git(dir, "remote", "add", "origin", bare)
                try git(dir, "push", "-q", "-u", "origin", "main")
            }
            if modulesGB > 0 { try folder("Code/git/\(name)/node_modules", modulesGB) }
            else { try write("Code/git/\(name)/node_modules/left-pad/index.js", "module.exports = s => s;\n") }
            return dir
        }
        try gitProject("clean")
        let dirty = try gitProject("dirty")
        try "work in progress\n".write(toFile: (dirty as NSString).appendingPathComponent("draft.md"), atomically: true, encoding: .utf8)
        let ahead = try gitProject("ahead")
        try commit(ahead, "feature.js", "export const f = 1;\n", "Not pushed yet")
        try gitProject("local", upstream: false)
        // Small real files: git reads everything it tracks.
        let tracked = try gitProject("tracked", modulesGB: 0)
        try commit(tracked, ".gitignore", "\n", "Stop ignoring")
        try git(tracked, "add", "-f", "node_modules"); try git(tracked, "commit", "-q", "-m", "Vendor packages"); try git(tracked, "push", "-q")
        // A broken repository: git cannot read it, so the project is kept.
        try write("Code/git/broken/.git", "gitdir: /nonexistent/kosa-broken\n")
        try write("Code/git/broken/package.json", "{}\n"); try write("Code/git/broken/package-lock.json", "{}\n"); try folder("Code/git/broken/node_modules", 0.5)

        // Scenario 3: worktrees.
        let remote = p(".sandbox-remotes/kosa.git"), repo = p("Code/kosa"), wt = p("Code/kosa-wt")
        try fm.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: wt, withIntermediateDirectories: true)
        try git(remote, "init", "-q", "--bare")
        try git(repo, "init", "-q")
        try commit(repo, "README.md", "# kosa\n", "Initial commit")
        try commit(repo, "money.ts", "export const round = (n: number) => Math.round(n);\n", "Add money helpers")
        let early = try git(repo, "rev-parse", "HEAD")
        try git(repo, "remote", "add", "origin", remote)
        try git(repo, "push", "-q", "-u", "origin", "main")
        let search = (wt as NSString).appendingPathComponent("search-ranking")
        try git(repo, "worktree", "add", "-q", "-b", "feature/search-ranking", search)
        try commit(search, "search.ts", "export const rank = () => 1;\n", "Rank search results")
        try git(repo, "merge", "-q", "--ff-only", "feature/search-ranking")
        try git(repo, "push", "-q", "origin", "main")
        let billing = (wt as NSString).appendingPathComponent("billing-fix")
        try git(repo, "worktree", "add", "-q", "-b", "fix/billing-rounding", billing)
        try "export const round = (n: number) => Math.round(n * 100) / 100;\n".write(toFile: (billing as NSString).appendingPathComponent("money.ts"), atomically: true, encoding: .utf8)
        try "Remember the half-cent case.\n".write(toFile: (billing as NSString).appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let spike = (wt as NSString).appendingPathComponent("spike-wasm")
        try git(repo, "worktree", "add", "-q", "-b", "spike/wasm", spike)
        for i in 1...4 { try commit(spike, "wasm-\(i).ts", "// step \(i)\n", "Spike step \(i)") }
        try git(repo, "worktree", "add", "-q", "--detach", (wt as NSString).appendingPathComponent("bisect"), early)
        try git(repo, "fetch", "-q", "origin")

        let baseline = PathSafety.measure(home, mode: .apparent).bytes
        let state = SandboxState(
            volume: .init(capacity: Int64(494.4 * GB), baselineFree: Int64(61.2 * GB), baselineBytes: baseline, extraReclaimed: 0,
                          others: [.init(name: "Scratch", mount: "/Volumes/Scratch", total: Int64(1000 * GB), free: Int64(402 * GB), writable: true),
                                   .init(name: "Backups", mount: "/Volumes/Backups", total: Int64(2000 * GB), free: Int64(812 * GB), writable: false)],
                          purgeable: Int64(18.4 * GB)),
            tools: .init(available: ["brew", "npm", "yarn", "pip3", "docker", "xcrun", "ollama", "avdmanager", "hf", "uv", "conda", "dotnet"],
                         failures: ["docker": "daemon_not_running"], dockerBuilderCacheBytes: Int64(11.8 * GB * scale),
                         docker: DockerUsage(danglingImages: Int64(2.1 * GB * scale), unusedImages: Int64(6.3 * GB * scale), stoppedContainers: Int64(0.4 * GB * scale),
                                             anonymousVolumes: Int64(1.7 * GB * scale), serverVersion: "27.3.1", context: "desktop-linux"),
                         items: [
                            "xcode.simulators-unavailable": udids.map { ToolItem(name: $0, path: p("Library/Developer/CoreSimulator/Devices/\($0)"), note: "iPhone 15 (iOS 17.0)") },
                            "xcode.simulator-runtime": [ToolItem(name: "iOS-17-0", bytes: Int64(6.4 * GB * scale), note: "iOS 17.0"),
                                                        ToolItem(name: "iOS-18-0", bytes: Int64(7.1 * GB * scale), keep: "newest_kept", note: "iOS 18.0"),
                                                        ToolItem(name: "iOS-16-4", bytes: Int64(5.9 * GB * scale), keep: "in_use", note: "iOS 16.4")],
                            "ollama.model": [ToolItem(name: "llama3:8b", bytes: Int64(4.7 * GB * scale)), ToolItem(name: "qwen2.5:7b", bytes: Int64(4.4 * GB * scale))],
                            "android.avd": [ToolItem(name: "Pixel_8_API_35", path: p(".android/avd/Pixel_8_API_35.avd"))],
                            "hf.repo": [ToolItem(name: "models--meta--llama-3-8b", path: p(".cache/huggingface/hub/models--meta--llama-3-8b"))],
                            "conda.cache": [ToolItem(name: "pkgs", bytes: Int64(1.1 * GB * scale))],
                            "nuget.http-cache": [ToolItem(name: "http-cache", path: p("Library/Caches/NuGet/v3-cache"))],
                            "nuget.global-packages": [ToolItem(name: "global-packages", path: p(".nuget/packages"))],
                            "yarn.berry-mirror": [ToolItem(name: "mirror")],
                         ],
                         versions: ["yarn": "4.1.0", "hf": "0.30.0"]),
            launchd: .init(items: [
                .init(domain: "user_agent", label: "com.example.sync-agent", plist: "~/Library/LaunchAgents/com.example.sync-agent.plist", program: "/Applications/Sync.app/Contents/MacOS/agent", signer: "ABCDE12345", loaded: true, disabled: false),
                .init(domain: "user_agent", label: "com.example.updater", plist: "~/Library/LaunchAgents/com.example.updater.plist", program: "/Applications/Editor.app/Contents/MacOS/updater", signer: "FGHIJ67890", loaded: true, disabled: false),
                .init(domain: "global_agent", label: "com.example.vpn-helper", plist: "/Library/LaunchAgents/com.example.vpn-helper.plist", program: "/Library/PrivilegedHelperTools/vpn", signer: "KLMNO13579", loaded: true, disabled: false),
                .init(domain: "daemon", label: "com.example.backup-daemon", plist: "/Library/LaunchDaemons/com.example.backup-daemon.plist", program: "/usr/local/libexec/backupd", signer: "PQRST24680", loaded: true, disabled: false),
                .init(domain: "user_agent", label: "com.apple.example-agent", plist: "~/Library/LaunchAgents/com.apple.example-agent.plist", program: "/usr/libexec/example", signer: "apple", loaded: true, disabled: false),
            ]),
            excluded: [], notifications: [], authAllowed: true,
            snapshots: [LocalSnapshot(name: "com.apple.TimeMachine.2026-10-10-221530.local", date: Date().addingTimeInterval(-86400), creator: .timeMachine),
                        LocalSnapshot(name: "com.apple.TimeMachine.2026-10-11-091002.local", date: Date().addingTimeInterval(-3600), creator: .timeMachine)])
        try SandboxStore(home: home).write(state)
        return (home, repo)
    }

    /// Seeds history so every screen has a non-happy state to show: an archived
    /// scan, a finished cleanup, an expired review and a failed background check.
    public static func seedHistory(_ s: Services) async throws {
        guard try s.db.one("SELECT COUNT(*) AS n FROM cleanup_runs")?.intValue("n") == 0 else { return }
        // A past cleanup of a small cache (succeeds), on a scan that is then archived.
        let old = try Scanner.create(s, categories: [.packageCache], projectRoots: [], idempotencyKey: "seed-old-scan")
        await Scanner.run(s, scanId: old)
        if let pods = try Scanner.targets(s.db, scanId: old).first(where: { $0.ownerTool == "CocoaPods" }) {
            try Scanner.setSelected(s, scanId: old, targetIds: [pods.id], selected: true)
            let runId = try Cleanup.createDraft(s, scanId: old, idempotencyKey: "seed-old-run")
            if let r = try Cleanup.run(s.db, runId) { _ = try Cleanup.confirm(s, runId: runId, planHash: r.planHash); await Cleanup.execute(s, runId: runId) }
        }
        try Scanner.archive(s, scanId: old)
        // An expired review: a draft older than 15 minutes.
        try s.db.run("INSERT INTO cleanup_runs (id, scan_id, kind, status, plan_hash, idempotency_key, created_at, tz_name) VALUES (?, ?, 'cache', 'expired', 'seed', 'seed-expired-draft', ?, 'UTC')",
                     ID.make(), old, Stamp.iso(Date().addingTimeInterval(-3600)))
        // A background check that failed after its retries.
        try s.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, attempt, error_code, error_message, created_at, finished_at) VALUES (?, 'seed-slot', 'schedule', 'failed', 4, 'volume_unreadable', 'The startup disk could not be read.', ?, ?)",
                     ID.make(), Stamp.iso(Date().addingTimeInterval(-7200)), Stamp.iso(Date().addingTimeInterval(-7000)))
    }

    /// Restores the permission fixture so the sandbox can be deleted.
    public static func release(home: String) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: (home as NSString).appendingPathComponent("Library/Caches/pip/http"))
    }

    @discardableResult
    static func git(_ cwd: String, _ args: String...) throws -> String {
        let pr = Process()
        pr.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        pr.arguments = ["-c", "user.name=Sandbox", "-c", "user.email=sandbox@example.invalid", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + args
        pr.currentDirectoryURL = URL(fileURLWithPath: cwd)
        pr.environment = ["PATH": "/usr/bin:/bin", "HOME": cwd, "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_NOSYSTEM": "1"]
        let out = Pipe(); pr.standardOutput = out; pr.standardError = Pipe()
        try pr.run(); pr.waitUntilExit()
        guard pr.terminationStatus == 0 else { throw KosaError("sandbox_git", "git \(args.joined(separator: " ")) failed") }
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func commit(_ repo: String, _ name: String, _ text: String, _ message: String) throws {
        try text.write(toFile: (repo as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
        try git(repo, "add", name)
        try git(repo, "commit", "-q", "-m", message)
    }
}
#endif
