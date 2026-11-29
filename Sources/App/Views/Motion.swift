import SwiftUI
import AppKit

// The app's motion, decided in one place (ADR-0002 §2.3). Views name an intent
// (a token, a transition) and never a curve or a duration; Reduce Motion and
// the test policies are applied here, so no view checks them itself.

/// How long and how springy a motion is (ADR-0002 §2.4). Prototype values,
/// pending the owner's decision D-9: tune them here, never at a call site.
enum MotionToken: Equatable {
    /// Selection tint, a checkmark arriving, a row's "done" swap.
    case quick
    /// Panels, banners, phase swaps, disclosures, inline errors.
    case standard
    /// Glass morphs that answer a click directly. The only token with bounce.
    case glass
    /// A section switch or list toggle that re-fits the map.
    case large
    /// Numbers and captions describing the same event as a map animation.
    case data(DataTiming)
    /// The 3D map's camera moving to a new view over `seconds` (ADR-0003):
    /// zoom commands and debug flights. Under Reduce Motion it jumps.
    case flight(Double)

    /// The curve as a Spring, for code outside SwiftUI (the renderer).
    var spring: Spring {
        switch self {
        case .quick: Motion.quickSpring
        case .standard: Motion.standardSpring
        case .glass: Motion.glassSpring
        case .large: Motion.largeSpring
        // COUPLED, timing (C1): built from the map's own timing
        // (DataAnimation.timing), so the digits and captions land with the
        // water. Never give it a constant of its own: the words would lead or
        // trail the map. Other side: Sources/App/Terrain/DataAnimation.swift.
        case .data(let t): Spring(duration: t.response, bounce: 0)
        case .flight(let s): Spring(duration: s, bounce: 0)
        }
    }

    /// Built from `spring`, so SwiftUI and the renderer evaluate the identical
    /// curve. A data timing also carries its stagger as a delay.
    var animation: Animation {
        if case .data(let t) = self, t.delay > 0 { return .spring(spring).delay(t.delay) }
        return .spring(spring)
    }
}

/// The timing of a map animation (T-024), from DataAnimation.timing (C1).
struct DataTiming: Equatable {
    var response: Double = 0.3
    var damping: Double = 1
    var delay: Double = 0
    static let placeholder = DataTiming()
}

enum Motion {
    static let quickSpring = Spring(duration: 0.15, bounce: 0)
    static let standardSpring = Spring(duration: 0.3, bounce: 0)
    static let glassSpring = Spring(duration: 0.3, bounce: 0.15)
    static let largeSpring = Spring(duration: 0.45, bounce: 0)
    /// Every token under Reduce Motion: a short fade, nothing moves.
    static let reduced = Animation.easeInOut(duration: 0.15)
}

/// What a view would like to do when it appears or disappears. A small
/// vocabulary rather than AnyTransition, so the seam can tell what moves.
enum MotionTransition: Equatable {
    case fade
    case rise(Edge)
    case scale(Double)
    case slide(Edge)
    case blurReplace
    /// Opacity with a small upward drift (content arriving, not travelling).
    case lift

    /// Whether it moves, scales or blurs (and so becomes a fade under Reduce Motion).
    var moves: Bool { self != .fade }

    var anyTransition: AnyTransition {
        switch self {
        case .fade: .opacity
        case .rise(let e): .move(edge: e).combined(with: .opacity)
        case .scale(let s): .scale(scale: s).combined(with: .opacity)
        case .slide(let e): .push(from: e)
        case .blurReplace: AnyTransition(.blurReplace)
        case .lift: AnyTransition.offset(y: 6).combined(with: .opacity)
        }
    }

    var name: String {
        switch self {
        case .fade: "fade"
        case .rise(let e): "rise-\(e)"
        case .scale(let s): "scale-\(s)"
        case .slide(let e): "slide-\(e)"
        case .blurReplace: "blur"
        case .lift: "lift"
        }
    }
}

/// How the app moves this run. Release builds always use `.system`; debug
/// builds take `-KosaMotion instant|reduced` so UI tests are deterministic, or
/// take the Reduce Motion path without changing the owner's system setting.
enum MotionPolicy: String, Equatable {
    case system, instant, reduced

    static let current: MotionPolicy = {
        #if DEBUG || KOSA_TEST_HOOKS
        return parse(ProcessInfo.processInfo.arguments)
        #else
        return .system
        #endif
    }()

    /// `-KosaMotion <value>` from launch arguments; anything else is `.system`.
    static func parse(_ args: [String]) -> MotionPolicy {
        guard let i = args.firstIndex(of: "-KosaMotion"), i + 1 < args.count else { return .system }
        return MotionPolicy(rawValue: args[i + 1]) ?? .system
    }

    static var forcedReduced: Bool { current == .reduced }

    /// Reduce Motion as AppKit code sees it: the system setting, read live, or
    /// the forced test policy.
    static var reduceMotionNow: Bool { forcedReduced || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// The motion seam views read from the environment (`@Environment(\.motion)`).
struct MotionContext: Equatable {
    var policy: MotionPolicy = .system
    /// Reduce Motion as SwiftUI resolved it (system setting or forced policy).
    var reduce = false

    func animation(_ token: MotionToken) -> Animation? {
        switch policy {
        case .instant: return nil
        case .reduced: return Motion.reduced
        case .system: return reduce ? Motion.reduced : token.animation
        }
    }

    /// Runs `body` animated by `token`, or with animations disabled under `instant`.
    func animate<R>(_ token: MotionToken, _ body: () throws -> R) rethrows -> R {
        if policy == .instant {
            var t = Transaction(animation: nil)
            t.disablesAnimations = true
            return try withTransaction(t, body)
        }
        return try withAnimation(animation(token), body)
    }

    /// The transition actually used: a fade under Reduce Motion for anything that moves.
    func resolved(_ preferred: MotionTransition) -> MotionTransition {
        reduce && preferred.moves && !Self.brokenSeam ? .fade : preferred
    }

    /// Test only (T-090): `-KosaBreakSeam` makes the seam ignore Reduce Motion,
    /// to prove the reduced journey would catch it. Never set in a real build.
    static let brokenSeam: Bool = {
        #if DEBUG || KOSA_TEST_HOOKS
        return ProcessInfo.processInfo.arguments.contains("-KosaBreakSeam")
        #else
        return false
        #endif
    }()

    func transition(_ preferred: MotionTransition) -> AnyTransition { resolved(preferred).anyTransition }

    /// Indefinite symbol effects (spinning, pulsing) are off under Reduce Motion.
    func symbolActive(_ isActive: Bool) -> Bool { isActive && !reduce }
}

extension EnvironmentValues {
    @Entry var motion = MotionContext()
}

struct MotionAnimation<V: Equatable>: ViewModifier {
    @Environment(\.motion) private var motion
    let token: MotionToken
    let value: V
    /// Rolling digits are movement: under Reduce Motion they change at once
    /// instead of taking the reduced fade.
    var digits = false
    func body(content: Content) -> some View {
        content.animation(digits && motion.reduce ? nil : motion.animation(token), value: value)
    }
}

/// Builds the motion context from the policy and SwiftUI's Reduce Motion.
private struct MotionInjector: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    static func probe(_ c: MotionContext) -> String { "policy=\(c.policy.rawValue);reduce=\(c.reduce ? "on" : "off")" }
    func body(content: Content) -> some View {
        let context = MotionContext(policy: MotionPolicy.current, reduce: reduce || MotionPolicy.current == .reduced)
        content
            .environment(\.motion, context)
            #if DEBUG || KOSA_TEST_HOOKS
            // UI tests read the resolved policy here.
            .background(Color.clear.frame(width: 1, height: 1)
                .accessibilityElement().accessibilityAddTraits(.isStaticText).accessibilityIdentifier("motion-probe")
                // Label and value both carry it (XCUITest reports one or the other by role).
                .accessibilityLabel(Self.probe(context)).accessibilityValue(Self.probe(context)))
            #endif
    }
}

extension View {
    /// Animates changes of `value` with a motion token, through the seam.
    func motion<V: Equatable>(_ token: MotionToken, value: V) -> some View { modifier(MotionAnimation(token: token, value: value)) }

    /// Installs the motion seam. Applied once at each scene's root.
    ///
    /// COUPLED (C6): SwiftUI's `accessibilityReduceMotion` cannot be overridden,
    /// so the `reduced` test policy reaches views only through `\.motion.reduce`.
    /// The renderer must take Reduce Motion from `\.motion` (OR-ed with the
    /// live system setting), never from the system value alone, or UI tests
    /// and the map disagree. Other side: TerrainView.apply.
    func motionRoot() -> some View { modifier(MotionInjector()) }
}

private struct MotionGlassID: ViewModifier {
    @Environment(\.motion) private var motion
    let id: String
    let namespace: Namespace.ID
    func body(content: Content) -> some View {
        // Under Reduce Motion (or the instant policy) shapes do not morph into
        // one another: without a shared ID, glass simply appears and fades.
        if motion.reduce || motion.policy == .instant { content } else { content.glassEffectID(id, in: namespace) }
    }
}

private struct MotionStagger: ViewModifier {
    @Environment(\.motion) private var motion
    let index: Int
    let armed: Bool
    func body(content: Content) -> some View {
        // A row arriving: fade and a small rise, 20 ms after the row above,
        // ten rows at most. Under Reduce Motion: a plain fade, all at once.
        let anim = motion.animation(.standard).map { motion.reduce ? $0 : $0.delay(Double(min(index, 9)) * 0.02) }
        content.transition(motion.transition(.lift)).animation(armed ? anim : nil, value: armed)
    }
}

extension View {
    /// T-078: rows of a fresh scan arrive one after another (C8 arms them).
    func motionStagger(index: Int, armed: Bool) -> some View { modifier(MotionStagger(index: index, armed: armed)) }

    /// A glass morph identity that becomes a plain fade under Reduce Motion.
    func motionGlassID(_ id: String, in namespace: Namespace.ID) -> some View { modifier(MotionGlassID(id: id, namespace: namespace)) }
}
