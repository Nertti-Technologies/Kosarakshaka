import Foundation
import Testing
@testable import Kosarakshaka

/// T-017: the field bake runs off the main actor; only the newest bake wins,
/// and the field stays within its memory budget.
@Suite("Field bake") struct FieldBakeTests {
    @Test func onlyTheNewestBakeReplacesTheField() {
        var gate = BakeGate()
        let first = gate.begin(), second = gate.begin()
        #expect(!gate.accepts(first), "an older bake finishing late is dropped")
        #expect(gate.accepts(second))
        let third = gate.begin()
        #expect(!gate.accepts(second)); #expect(gate.accepts(third))
    }

    @MainActor @Test func fieldFitsTheBudget() {
        #expect(TerrainRenderer.fieldBytes <= 64 * 1024 * 1024)
        #expect(TerrainRenderer.fieldBytes < 2160 * 1620 * 32, "smaller than the two rgba32Float fields it replaced")
    }

    /// The renderer never waits for the GPU on the main actor.
    @Test func noBlockingWaitInTheRenderer() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Terrain/TerrainRenderer.swift").standardized
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("waitUntilCompleted"))
        #expect(text.contains("addCompletedHandler"))
    }
}

/// T-023: cloud shadows follow the pacing, never their own policy.
@Suite("Cloud shadows") struct CloudShadowTests {
    @Test func onlyAtFullDetailWithMotion() {
        #expect(CloudShadows.strength(detail: 0, reduceMotion: false) == 1)
        #expect(CloudShadows.strength(detail: 1, reduceMotion: false) == 0)
        #expect(CloudShadows.strength(detail: 2, reduceMotion: false) == 0)
        #expect(CloudShadows.strength(detail: 0, reduceMotion: true) == 0)
    }
    @Test func lowPowerAndHeatDropDetail() {
        #expect(RenderPacing.decide(PacingInputs(animating: true, lowPower: true)).detailLevel >= 1)
        #expect(RenderPacing.decide(PacingInputs(thermal: .serious)).detailLevel >= 1)
        #expect(RenderPacing.decide(PacingInputs(reduceMotion: true)).detailLevel >= 1)
    }
}
