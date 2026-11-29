import SwiftUI

// Numbers and status symbols, through one small vocabulary (ADR-0002 §2.5).
// Numbers roll only their digits and keep their width; indefinite symbol
// effects are off under Reduce Motion; only a new problem bounces, once.

extension Text {
    /// A byte count whose digits roll toward the new value. Put surrounding
    /// words in their own Text so they stay still.
    func rollingBytes(_ bytes: Int64) -> some View {
        monospacedDigit().contentTransition(.numericText(value: Double(bytes)))
    }

    /// A sentence with numbers in it: changed digits roll, and the words that
    /// change cross-fade. For a summary line that cannot be split into pieces.
    func rollingNumbers(countsDown: Bool = false) -> some View {
        monospacedDigit().contentTransition(.numericText(countsDown: countsDown))
    }

    /// A count whose digits roll toward the new value.
    func rollingCount(_ n: Int) -> some View {
        monospacedDigit().contentTransition(.numericText(value: Double(n)))
    }
}

/// What an animated status symbol means. This is the whole vocabulary:
///
/// | Kind | Effect | Meaning |
/// |---|---|---|
/// | `.scanning` | `.variableColor.iterative` | A scan is running |
/// | `.busy` | `.rotate` | A refresh, or a running run |
/// | `.auditing` | `.pulse` | An audit is working |
enum SymbolActivity { case scanning, busy, auditing }

private struct ActivitySymbol: ViewModifier {
    @Environment(\.motion) private var motion
    let kind: SymbolActivity
    let isActive: Bool

    func body(content: Content) -> some View {
        let on = motion.symbolActive(isActive)
        switch kind {
        case .scanning: content.symbolEffect(.variableColor.iterative, options: .repeating, isActive: on)
        case .busy: content.symbolEffect(.rotate, options: .repeating, isActive: on)
        case .auditing: content.symbolEffect(.pulse, options: .repeating, isActive: on)
        }
    }
}

private struct ActivityProbe: ViewModifier {
    @Environment(\.motion) private var motion
    let isActive: Bool
    func body(content: Content) -> some View {
        #if DEBUG || KOSA_TEST_HOOKS
        content.accessibilityValue("activity=\(motion.symbolActive(isActive) ? "on" : "off")")
        #else
        content
        #endif
    }
}

private struct AttentionOnce<V: Equatable>: ViewModifier {
    @Environment(\.motion) private var motion
    let value: V
    func body(content: Content) -> some View {
        // Under Reduce Motion a bounce is movement; the new problem still appears, without it.
        if motion.reduce || motion.policy == .instant { content } else { content.symbolEffect(.bounce, value: value) }
    }
}

extension View {
    /// A status symbol that swaps (for example clock → checkmark) instead of cutting.
    func statusSymbolChange() -> some View { contentTransition(.symbolEffect(.replace)) }

    /// An indefinite effect that says work is going on. Off under Reduce Motion.
    func activitySymbol(_ kind: SymbolActivity, isActive: Bool) -> some View { modifier(ActivitySymbol(kind: kind, isActive: isActive)) }

    /// Debug builds: the control's accessibility value says whether its
    /// activity symbol is animating ("activity=on|off"), for UI tests. Put it on
    /// the control (the button), not the symbol. Release builds: nothing.
    func activityProbe(_ isActive: Bool) -> some View { modifier(ActivityProbe(isActive: isActive)) }

    /// Animates rolling digits when `value` changes. Under Reduce Motion (or
    /// the instant policy) digits change at once: a roll is movement.
    func motionDigits<V: Equatable>(value: V) -> some View { modifier(MotionAnimation(token: .quick, value: value, digits: true)) }

    /// One bounce when a new problem appears (a banner, an inline error). Nothing else bounces.
    func attentionOnce<V: Equatable>(value: V) -> some View { modifier(AttentionOnce(value: value)) }
}
