#if DEBUG || KOSA_TEST_HOOKS
import SwiftUI

/// Debug and Profile builds only (T-089): `-KosaDemo <journey>` plays one
/// motion journey on a timer, the same way every run, so recordings for the
/// owner's review of timings (D-9) are repeatable. Starts once the first scan
/// has finished. Journeys: sections, list, compact, select, scan, clean,
/// waterfall (zoom in on it, then clean its item so it dries).
struct DemoDriver: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion

    static let journey: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-KosaDemo"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()

    func body(content: Content) -> some View {
        content.task {
            guard let journey = Self.journey else { return }
            // Wait for the auto scan's results.
            while model.targets.isEmpty || model.scan?.isActive == true { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(1.5))
            await play(journey)
        }
    }

    private func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private func play(_ journey: String) async {
        switch journey {
        case "sections":
            for s in [Section.space, .worktrees, .history, .optimize, .monitor, .watershed] {
                motion.animate(.large) { model.section = s }; await pause(1.6)
            }
        case "list":
            for _ in 0..<3 { motion.animate(.large) { model.showList.toggle() }; await pause(2) }
        case "compact":
            for _ in 0..<4 { motion.animate(.glass) { model.compactListExpanded.toggle() }; await pause(2) }
        case "select":
            for _ in 0..<2 {
                motion.animate(.standard) { model.selectAllSafe() }; await pause(2)
                motion.animate(.standard) { model.setSelected(model.selectedTargets.map(\.id), false) }; await pause(2)
            }
        case "scan":
            model.startScan()
        case "clean":
            model.selectAllSafe(); await pause(1)
            model.review(); await pause(1.5)
            model.confirmReview()
        case "closeup":
            // ADR-0003 look check: fly in to a confluence among forest, then turn slowly.
            motion.animate(.flight(3)) { model.zoomMap(to: [600, 430], zoom: 4.5) }
            await pause(4)
            motion.animate(.flight(14)) { model.mapHeading = 0.9 }
        case "waterfall":
            guard let w = model.waterfall else { return }
            // Fly in from above, then come down to stand by the pool and look
            // straight at the fall (the view in which a cliff reads as a wall).
            motion.animate(.flight(3.5)) {
                model.zoomMap(to: w.poolCentre, zoom: 5)
                if MapMode.threeD { model.mapHeading = atan2(w.dir.x, w.dir.y); model.mapPitch = 0.5 }
            }
            await pause(4)
            motion.animate(.flight(4)) {
                model.zoomMap(to: w.lip + w.dir * (w.throwLength * 0.3), zoom: 9)
                if MapMode.threeD { model.mapPitch = 0.20 }
            }
            await pause(16)
            if let t = model.targetsById[w.sourceId] {
                model.toggle(t); await pause(1)
                model.review(); await pause(1.5)
                model.confirmReview()
                // Close the report once read, so the dried gorge can be seen.
                await pause(9)
                model.showReport = false
            }
        default: break
        }
    }
}
#endif
