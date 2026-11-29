import Foundation
import SwiftUI
import Testing
@testable import Kosarakshaka
import KosaCore

@Suite("Motion seam") struct MotionTests {
    @Test func policyIsParsedFromLaunchArguments() {
        #expect(MotionPolicy.parse([]) == .system)
        #expect(MotionPolicy.parse(["-KosaMotion", "reduced"]) == .reduced)
        #expect(MotionPolicy.parse(["-KosaMotion", "instant"]) == .instant)
        #expect(MotionPolicy.parse(["-KosaMotion", "bouncy"]) == .system, "unknown values fall back")
        #expect(MotionPolicy.parse(["-KosaMotion"]) == .system, "a missing value falls back")
    }

    @Test(arguments: [MotionToken.quick, .standard, .glass, .large, .data(.placeholder)])
    func everyTokenUnderEachPolicy(_ token: MotionToken) {
        #expect(MotionContext(policy: .system, reduce: false).animation(token) == token.animation)
        #expect(MotionContext(policy: .system, reduce: true).animation(token) == Motion.reduced)
        #expect(MotionContext(policy: .reduced, reduce: true).animation(token) == Motion.reduced)
        #expect(MotionContext(policy: .instant, reduce: false).animation(token) == nil)
    }

    @Test func onlyTheGlassTokenBounces() {
        #expect(MotionToken.glass.spring.bounce > 0)
        for t in [MotionToken.quick, .standard, .large, .data(.placeholder)] { #expect(t.spring.bounce == 0) }
    }

    @Test(arguments: [MotionTransition.rise(.top), .scale(0.9), .slide(.leading), .blurReplace, .fade])
    func reduceMotionTurnsMovementIntoAFade(_ t: MotionTransition) {
        #expect(MotionContext(reduce: true).resolved(t) == .fade)
        #expect(MotionContext(reduce: false).resolved(t) == t)
    }

    @Test func indefiniteSymbolEffectsStopUnderReduceMotion() {
        #expect(MotionContext(reduce: false).symbolActive(true))
        #expect(!MotionContext(reduce: true).symbolActive(true))
        #expect(!MotionContext(reduce: false).symbolActive(false))
    }

    @Test func instantRunsTheBodyWithoutAnimation() {
        var ran = false
        MotionContext(policy: .instant).animate(.standard) { ran = true }
        #expect(ran)
    }

    /// Views name intents; curves and Reduce Motion checks live only in Motion.swift.
    @Test func viewsUseOnlyTheSeam() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Views").standardized
        let banned = ["withAnimation", ".animation(", ".spring(", ".smooth", ".snappy", "accessibilityReduceMotion"]
        for name in try FileManager.default.contentsOfDirectory(atPath: views.path) where name.hasSuffix(".swift") && name != "Motion.swift" {
            let text = try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8)
            for b in banned { #expect(!text.contains(b), "\(name) uses \(b) directly; go through Motion.swift") }
        }
    }

    /// Numbers and symbol effects go through MotionText.swift's vocabulary.
    @Test func symbolAndNumberEffectsUseTheVocabulary() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Views").standardized
        for name in try FileManager.default.contentsOfDirectory(atPath: views.path) where name.hasSuffix(".swift") && name != "MotionText.swift" {
            let text = try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8)
            #expect(!text.contains(".symbolEffect("), "\(name): use activitySymbol/attentionOnce")
            #expect(!text.contains(".numericText("), "\(name): use rollingBytes/rollingCount")
        }
    }

    /// The test host must never boot against the real home folder.
    @Test func theTestHostIsDetected() {
        let env = ProcessInfo.processInfo.environment
        #expect(env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil)
    }
}

/// D-15: the cleanup report waits for the map, capped, and never under Reduce Motion.
@Suite("Report timing") struct ReportTimingTests {
    @Test func waitsForTheSeaUnderTheSystemPolicy() {
        let settle = DataAnimation.settleDuration(frontBytes: [2_000_000_000], freed: 2_000_000_000)
        #expect(AppModel.reportDelay(policy: .system, reduceMotion: false, settle: settle) == settle)
        #expect(settle <= AppModel.reportDelayCap)
    }
    @Test func neverLongerThanTheCap() {
        #expect(AppModel.reportDelay(policy: .system, reduceMotion: false, settle: 10) == 3)
    }
    @Test func atOnceUnderReduceMotionOrTheTestPolicies() {
        #expect(AppModel.reportDelay(policy: .system, reduceMotion: true, settle: 2) == 0)
        #expect(AppModel.reportDelay(policy: .reduced, reduceMotion: false, settle: 2) == 0)
        #expect(AppModel.reportDelay(policy: .instant, reduceMotion: false, settle: 2) == 0)
    }
    /// C2: the renderer takes its timing from DataAnimation, never a literal.
    @Test func theRendererUsesTheSharedTiming() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Terrain/TerrainRenderer.swift").standardized
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("DataAnimator"))
        #expect(!text.contains("1.6") && !text.contains("MapTiming"))
    }
}

/// T-013: every cause renders in every explanation level, one sentence in Plain.
@Suite("Finder mismatch copy") struct FinderMismatchTests {
    @Test func fourRowsInEveryLevel() {
        for level in [ExplanationLevel.plain, .detailed, .raw] {
            let rows = FinderMismatch.rows(level: level, purgeable: 5_000_000_000, snapshots: 2, cloneShared: 0, residual: nil)
            #expect(rows.count == 4)
            #expect(rows.allSatisfy { !$0.text.isEmpty })
            if level == .plain { #expect(rows.allSatisfy { $0.text.filter { $0 == "." }.count <= 1 }) }
        }
        let rows = FinderMismatch.rows(level: .plain, purgeable: 5_000_000_000, snapshots: 2, cloneShared: 0, residual: nil)
        #expect(rows.map(\.value) == ["5.0 GB", "2", "none found", "unknown"])
        #expect(FinderMismatch.rows(level: .raw, purgeable: nil, snapshots: nil, cloneShared: nil, residual: nil)[1].text.contains("tmutil"))
    }
}
