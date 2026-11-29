import Foundation
import Testing
@testable import Kosarakshaka

/// Database and process work must not run inside a view's `body`: an animation
/// re-evaluates `body` every frame. These read the source, because the work is
/// invisible from outside the view (T-068, T-069).
@Suite("No work in body") struct BodyWorkTests {
    func source(_ name: String) throws -> String {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Views").standardized
        return try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8)
    }

    /// Text between `.task` and the first line after it that closes the task.
    func outsideTasks(_ text: String) -> String {
        var out: [Substring] = [], inTask = false, depth = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if !inTask, line.contains(".task") { inTask = true; depth = 0 }
            if inTask {
                depth += line.filter { $0 == "{" }.count - line.filter { $0 == "}" }.count
                if depth <= 0 && !line.contains(".task") { inTask = false }
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    @Test func historyReadsRunItemsOnlyInATask() throws {
        let text = try source("HistoryView.swift")
        #expect(text.contains("Cleanup.items("))
        #expect(!outsideTasks(text).contains("Cleanup.items("))
    }

    @Test func diagnosticsReadsSchemaAndToolsOnlyInATask() throws {
        let text = try source("SettingsView.swift")
        #expect(text.contains("Migrator()"))
        #expect(!outsideTasks(text).contains("Migrator()"))
        #expect(!outsideTasks(text).contains(".which(\"git\")"))
    }

    /// T-087: a project folder's existence is checked outside `body`.
    @Test func folderRowChecksTheDiskOutsideBody() throws {
        let text = try source("SettingsView.swift")
        let start = try #require(text.range(of: "private struct FolderRow"))
        let check = try #require(text.range(of: "private func check()", range: start.upperBound..<text.endIndex))
        #expect(!text[start.upperBound..<check.lowerBound].contains("fileExists"))
        #expect(text[check.upperBound...].contains("fileExists"))
    }

    /// T-084, T-085: disclosures and Show All change through the motion seam.
    @Test func disclosuresAnimateThroughTheSeam() throws {
        #expect(try source("HistoryView.swift").contains("motion.animate(.standard) { if on { expanded.insert"))
        let optimise = try source("OptimizeView.swift")
        #expect(optimise.contains("isExpanded: animated($showAllUsers)"))
        #expect(optimise.contains("isExpanded: animated($showDaemons)"))
        #expect(optimise.contains("motion.animate(.standard) { showAllChanges.toggle() }"))
        #expect(!optimise.contains("value: query"), "typing in the filter stays instant")
    }
}

/// T-043: a folder from outside is accepted only inside the home folder.
@Suite("Folder intake") struct FolderIntakeTests {
    @Test func onlyFoldersInsideHome() throws {
        let home = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-intake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: home + "/Code/app", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(FolderIntake.projectRoot(home + "/Code/app", home: home) == "~/Code/app")
        #expect(FolderIntake.projectRoot(home, home: home) == "~")
        #expect(FolderIntake.projectRoot("/usr/bin", home: home) == nil)
        #expect(FolderIntake.projectRoot(home + "/missing", home: home) == nil)
        #expect(FolderIntake.projectRoot(home + "-other", home: home) == nil)
    }
}

/// T-060: no intent can confirm or run a cleanup.
@Suite("Intents") struct IntentTests {
    @Test func noIntentReachesACleanup() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Intents/Intents.swift").standardized
        let text = try String(contentsOf: url, encoding: .utf8)
        for forbidden in ["confirmReview", "Cleanup.confirm", "Cleanup.execute", "Holding.purge", "removeItem"] {
            #expect(!text.contains(forbidden), "\(forbidden)")
        }
    }
}

