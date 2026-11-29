import AppKit
import MetalKit

/// What the map's frame rate depends on. Gathered by RenderPacer; decided by
/// RenderPacing.decide, which is pure so every case can be unit-tested.
struct PacingInputs: Equatable {
    var occluded = false
    var interacting = false
    var animating = false
    var lowPower = false
    var thermal: ProcessInfo.ThermalState = .nominal
    var reduceMotion = false
    var secondsSinceActivity: Double = 0
    /// Moving water is in close view (the waterfall, zoomed in).
    var closeUp = false
}

enum PacingDecision: Equatable { case paused, fps(Int), staticFrame }

/// How the map draws: the frame policy, and how much detail the shader spends.
/// Detail 0 is full; 1 drops caustics and glints; 2 is a still frame.
struct Pacing: Equatable {
    var decision: PacingDecision
    var detailLevel: Int
}

/// The frame policy (ADR-0001 §4.5). Shaders know nothing of it: they read only
/// the detail level.
enum RenderPacing {
    /// After this long without interaction or a data animation the map goes calm.
    static let idleAfter: Double = 30

    static func decide(_ i: PacingInputs) -> Pacing {
        if i.occluded { return Pacing(decision: .paused, detailLevel: 2) }
        if i.reduceMotion { return Pacing(decision: .staticFrame, detailLevel: 2) }
        if i.thermal == .serious || i.thermal == .critical { return Pacing(decision: .staticFrame, detailLevel: 2) }
        let constrained = i.lowPower || i.thermal == .fair
        if i.animating || i.interacting { return Pacing(decision: .fps(constrained ? 30 : 60), detailLevel: constrained ? 1 : 0) }
        if constrained { return Pacing(decision: .fps(15), detailLevel: 1) }
        // Falling water at 15 fps stutters; close up it keeps 30 (owner: "very natural").
        if i.secondsSinceActivity < idleAfter || i.closeUp { return Pacing(decision: .fps(30), detailLevel: 0) }
        // Calm, not static: the ADR's budget is a still frame here, but a sea that
        // stops moving while the window is open reads as broken. 15 fps keeps the
        // slow tide and swash moving at a quarter of the full cost. Owner decision.
        return Pacing(decision: .fps(15), detailLevel: 0)
    }
}

/// The renderer reports whether a data change (a river drying, the sea rising)
/// is still playing, so the pacer never cuts it short. C4: this is also true
/// while the stage transform interpolates (a section switch or list toggle), so
/// the map does not step while the SwiftUI labels glide (TerrainRenderer.isAnimating).
/// C5: the calm and static frames also stop the Liquid Glass in the top bar and
/// bottom cluster from recompositing every frame; any new idle animation of the
/// map raises the glass cost.
@MainActor protocol AnimationActivity: AnyObject {
    var isAnimating: Bool { get }
    /// Moving water is shown close up (PacingInputs.closeUp).
    var isCloseUp: Bool { get }
}

/// COUPLING (one view, several reasons to pause): the pacer is the ONLY code that
/// sets the MTKView's preferredFramesPerSecond, isPaused, enableSetNeedsDisplay
/// and needsDisplay. TerrainView must not set them; a second writer would undo
/// a pause (or wake a hidden window) without anyone noticing.
@MainActor final class RenderPacer {
    private weak var view: MTKView?
    private weak var activity: AnimationActivity?
    private(set) var inputs = PacingInputs()
    private(set) var pacing = RenderPacing.decide(PacingInputs())
    private var lastActivity = CACurrentMediaTime()
    private var tokens: [NSObjectProtocol] = []
    private var eventMonitor: Any?
    private var timer: Timer?
    /// The renderer reads this for the shader's detail level.
    var detailLevel: Int { pacing.detailLevel }

    init(view: MTKView, activity: AnimationActivity?) {
        self.view = view; self.activity = activity
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] n in
            let window = ObjectIdentifier(n.object as AnyObject)
            MainActor.assumeIsolated { if let self, let w = self.view?.window, ObjectIdentifier(w) == window { self.refresh() } }
        })
        tokens.append(nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
        tokens.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
        tokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        // Pointer and keys in this app count as activity. Only a timestamp is
        // written per event; the 1 s tick turns it into a decision.
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.noteInteraction() }
            return e
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        refresh()
    }

    func invalidate() {
        tokens.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        tokens = []
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
        eventMonitor = nil
        timer?.invalidate(); timer = nil
    }

    func noteInteraction() {
        let wasIdle = CACurrentMediaTime() - lastActivity > 1
        lastActivity = CACurrentMediaTime()
        if wasIdle { refresh() }
    }

    /// Facts changed (new data, a resize, new insets): draw them even when still,
    /// and wake up if a data animation has started.
    func contentChanged() {
        refresh()
        if pacing.decision == .staticFrame { view?.needsDisplay = true }
    }

    /// Re-reads every signal and applies the decision. Called by notifications,
    /// interaction, content changes and a 1 s tick (for the idle time-out).
    func refresh() {
        guard let view else { return }
        let now = CACurrentMediaTime()
        let animating = activity?.isAnimating ?? false
        if animating { lastActivity = now }
        var i = PacingInputs()
        i.occluded = view.window.map { !$0.occlusionState.contains(.visible) } ?? true
        i.interacting = now - lastActivity < 1
        i.animating = animating
        i.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        i.thermal = ProcessInfo.processInfo.thermalState
        i.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || forceReduceMotion
        i.secondsSinceActivity = now - lastActivity
        i.closeUp = activity?.isCloseUp ?? false
        inputs = i
        apply(RenderPacing.decide(i))
    }

    /// Reduce Motion from SwiftUI's environment (it can differ from the system
    /// setting in previews and tests).
    var forceReduceMotion = false { didSet { if forceReduceMotion != oldValue { contentChanged() } } }

    private func apply(_ next: Pacing) {
        guard let view else { return }
        let changed = next != pacing
        pacing = next
        switch next.decision {
        case .paused:
            view.isPaused = true; view.enableSetNeedsDisplay = true
        case .staticFrame:
            if !view.isPaused || changed { view.isPaused = true; view.enableSetNeedsDisplay = true; view.needsDisplay = true }
        case .fps(let n):
            if view.preferredFramesPerSecond != n { view.preferredFramesPerSecond = n }
            if view.isPaused { view.enableSetNeedsDisplay = false; view.isPaused = false }
        }
        #if DEBUG || KOSA_TEST_HOOKS
        // UI tests read the policy from the map's accessibility value.
        view.setAccessibilityValue(Self.debugValue(next.decision))
        #endif
    }

    static func debugValue(_ d: PacingDecision) -> String {
        switch d { case .paused: "paused"; case .staticFrame: "static"; case .fps(let n): "fps-\(n)" }
    }
}
