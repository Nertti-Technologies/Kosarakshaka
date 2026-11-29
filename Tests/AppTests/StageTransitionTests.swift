import Foundation
import Metal
import SwiftUI
import Testing
@testable import Kosarakshaka

/// T-076: the map and its labels re-fit together (C3, C4). Both are Animatable
/// over the same inputs, so SwiftUI interpolates once and hands each the same values.
@Suite("Stage transition") @MainActor struct StageTransitionTests {
    let wide = EdgeInsets(top: 72, leading: 56, bottom: 80, trailing: 410)
    let open = EdgeInsets(top: 72, leading: 56, bottom: 80, trailing: 0)

    /// Both views interpolate exactly the same data, in the same order.
    @Test func mapAndLabelsAnimateTheSameInputs() {
        var map = AnimatedTerrain(model: TerrainModel(), insets: wide, fillAmount: 0)
        let labels = MapLabels(size: CGSize(width: 1440, height: 900), insets: open, fillAmount: 1, compact: false)
        map.animatableData = labels.animatableData
        #expect(map.insets == open)
        #expect(map.fillAmount == 1)
    }

    @Test func fillAmountBlendsFitAndFill() {
        let size = CGSize(width: 760, height: 620)
        let fit = StageTransform(size: size, fill: false).scale, fill = StageTransform(size: size, fill: true).scale
        #expect(abs(StageTransform(size: size, fillAmount: 0.5).scale - (fit + fill) / 2) < 0.0001)
    }

    /// C4: while the stage moves, the renderer reports activity so the pacer keeps full rate.
    @Test func theRendererIsAnimatingWhileTheStageMoves() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let r = try #require(TerrainRenderer(device: device))
        try #require(!r.reduceMotion, "Reduce Motion is on for this Mac; there is no animation to report")
        r.setStage(insets: open, fillAmount: 0, now: CACurrentMediaTime())
        #expect(r.isAnimating)
        #expect(r.insets == open, "the renderer draws exactly what it is given")
    }

    @Test func theSectionSwitchAndListToggleUseTheLargeToken() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/Views").standardized
        let content = try String(contentsOf: views.appendingPathComponent("ContentView.swift"), encoding: .utf8)
        let watershed = try String(contentsOf: views.appendingPathComponent("WatershedView.swift"), encoding: .utf8)
        #expect(content.contains("motion.animate(.large) { model.section = s }"))
        #expect(watershed.contains("motion.animate(.large) { showList.toggle() }"))
    }
}
