import Foundation
import KosaCore

// kosa: Kośarakṣaka's read-only command-line view (T-065, D-4 b). It reports
// what the app has measured; it never scans, cleans or removes anything, and
// it opens the database read-only (Database(readOnlyPath:)).
//
// COUPLED: it reads the app's database while the app may be writing it. WAL
// mode keeps readers and the writer apart; see Database.init(readOnlyPath:).
//
// Exit codes: 0 done, 64 usage, 65 nothing to report (no scan, no such run),
// 74 the database could not be read.

let usage = """
usage: kosa <command> [--json]
  status                         free space now and the last scan
  targets [--tier safe|review|protected]   what the last scan found
  report <run-id>                one cleanup's outcome, item by item
  coverage                       locations the last scan could not fully read
kosa only reads. Cleaning happens in the app, after you review it.
"""

func fail(_ message: String, _ code: Int32) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(code) }

var args = Array(CommandLine.arguments.dropFirst())
let json = args.contains("--json"); args.removeAll { $0 == "--json" }
guard let command = args.first else { fail(usage, 64) }
if ["-h", "--help", "help"].contains(command) { print(usage); exit(0) }

var config = KosaConfig.standard()
#if DEBUG || KOSA_TEST_HOOKS
if let root = ProcessInfo.processInfo.environment["KOSA_SANDBOX_ROOT"] { config = .sandbox(root: root) }
#endif
guard FileManager.default.fileExists(atPath: config.databasePath) else { fail("No data yet: open Kośarakṣaka and scan first.", 65) }
let db: Database
do { db = try Database(readOnlyPath: config.databasePath) } catch { fail("The database could not be read: \(error.localizedDescription)", 74) }

let done = DispatchSemaphore(value: 0)
nonisolated(unsafe) var code: Int32 = 0
let (cfg, argv, asJSON, cmd, store) = (config, args, json, command, db)
// Detached: top-level code runs on the main actor, and the main thread waits
// below, so a main-actor task would never start.
Task.detached {
    defer { done.signal() }
    let (config, args, json, command, db) = (cfg, argv, asJSON, cmd, store)
    do {
        switch command {
        case "status":
            let vol = try? await (config.mode == .sandbox ? (FakeVolumes(store: SandboxStore(home: config.home)) as any Volumes) : RealVolumes(home: config.home)).primary()
            let s = try CLIReport.status(db, volume: vol)
            print(json ? CLIReport.json(s) : "Free now: \(Bytes.format(s.freeNow)) of \(Bytes.format(s.total))\nLast scan: \(s.lastScan?.finishedAt ?? "none")")
        case "targets":
            var tier: Classification?
            if let i = args.firstIndex(of: "--tier") {
                guard i + 1 < args.count, let t = Classification(rawValue: args[i + 1]) else { fail("--tier takes safe, review or protected.", 64) }
                tier = t
            }
            let t = try CLIReport.targets(db, tier: tier)
            if t.scan == nil { code = 65 }
            print(json ? CLIReport.json(t) : t.targets.map { "\($0.tier.padding(toLength: 10, withPad: " ", startingAt: 0)) \(Bytes.format($0.bytes).padding(toLength: 10, withPad: " ", startingAt: 0)) \($0.path)" }.joined(separator: "\n"))
        case "report":
            guard args.count >= 2 else { fail("usage: kosa report <run-id> [--json]", 64) }
            guard let r = try CLIReport.report(db, runId: args[1]) else { fail("No cleanup with that id.", 65) }
            print(json ? CLIReport.json(r) : "\(r.status): \(Bytes.format(r.verifiedBytes)) verified, \(r.items.count) items")
        case "coverage":
            let c = try CLIReport.coverage(db)
            print(json ? CLIReport.json(c) : (c.gaps.isEmpty ? "Every location was read." : c.gaps.map { "\($0.state): \($0.location)" }.joined(separator: "\n")))
        default:
            fail(usage, 64)
        }
    } catch { FileHandle.standardError.write(Data("kosa: \(error.localizedDescription)\n".utf8)); code = 74 }
}
done.wait()
exit(code)
