import Foundation
@testable import KosaCore

/// An isolated world per test: a temporary sandbox home, its own database,
/// sandbox adapters and real git. Nothing touches the real home folder.
struct World {
    let root: String
    let s: Services
    var home: String { s.config.home }
    var db: Database { s.db }

    init(scale: Double = 0.001, sandbox: Bool = true) throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-test-" + ID.make())
        if sandbox { try SandboxBuilder.build(root: root, scale: scale) } else { try FileManager.default.createDirectory(atPath: (root as NSString).appendingPathComponent("home"), withIntermediateDirectories: true) }
        s = try Services.boot(.sandbox(root: root))
    }

    func path(_ rel: String) -> String { (home as NSString).appendingPathComponent(rel) }

    /// Runs a full scan of every category and returns its id.
    func scan() async throws -> String {
        let id = try Scanner.create(s, categories: TargetCategory.scannable, projectRoots: ["~/Code"], idempotencyKey: ID.key())
        await Scanner.run(s, scanId: id)
        return id
    }

    func target(_ scanId: String, endingWith suffix: String) throws -> Target {
        guard let t = try Scanner.targets(db, scanId: scanId).first(where: { $0.displayPath.hasSuffix(suffix) }) else { throw KosaError("test", "no target \(suffix)") }
        return t
    }

    func destroy() { SandboxBuilder.release(home: home); try? FileManager.default.removeItem(atPath: root) }
}
