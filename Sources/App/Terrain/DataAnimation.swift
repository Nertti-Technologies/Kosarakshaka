import Foundation
import QuartzCore

/// How the map shows a change in the data (T-024): one scalar per feature (a
/// river's drying front, a lake's level, the sea), moving over a time that
/// grows with the size of the change, staggered when several start together.
///
/// Prototype values, pending the owner's review of a recording (D-9): tune
/// them here only.
///
/// COUPLED, timing (C1, C2): the words and numbers that describe the same
/// event (MotionToken.data, Motion.swift) and the moment the cleanup report
/// appears (AppModel.finishRun) are computed from these functions, never from
/// their own constants. Changing a duration or curve here moves all three
/// together; giving any of them its own number makes the words, the water and
/// the report drift apart.
enum DataAnimation {
    enum Curve: Equatable { case easeInOut, easeOut, spring }

    /// Seconds for a change of this size: 0.8 s for small changes, growing
    /// with the logarithm of the size, never over 4 s.
    static func duration(gb: Double) -> Double {
        guard gb > 0 else { return 0.8 }
        return min(4.0, max(0.8, 0.8 + 0.6 * log10(gb)))
    }
    static func duration(bytes: Int64) -> Double { duration(gb: Double(bytes) / 1e9) }

    /// Between features that start together, largest first.
    static let stagger: Double = 0.1

    /// The sea is a critically damped spring that settles (to 2%) in the
    /// duration for the space freed.
    static func seaDuration(freed: Int64) -> Double { duration(bytes: abs(freed)) }

    /// Fraction of the way from `from` to `to` after `t` of `duration`.
    static func progress(_ curve: Curve, _ t: Double, _ duration: Double) -> Double {
        guard duration > 0 else { return 1 }
        let k = min(1, max(0, t / duration))
        switch curve {
        case .easeInOut: return k < 0.5 ? 4 * k * k * k : 1 - pow(-2 * k + 2, 3) / 2
        case .easeOut: return 1 - pow(1 - k, 3)
        case .spring:
            // x(t) = 1 − (1 + ωt)·e^(−ωt); ω chosen so it is within 2% at `duration`.
            let w = 5.834 / duration, x = w * min(t, duration * 1.5)
            return k >= 1 ? 1 : 1 - (1 + x) * exp(-x)
        }
    }

    /// When the map has finished showing a cleanup (C2): every drying front
    /// (staggered, largest first) and the sea have arrived.
    static func settleDuration(frontBytes: [Int64], freed: Int64) -> Double {
        let fronts = frontBytes.sorted(by: >).enumerated().map { Double($0.offset) * stagger + duration(bytes: $0.element) }
        return max(fronts.max() ?? 0, seaDuration(freed: freed))
    }

    /// The timing the words and numbers use for the same event (C1).
    static func timing(front bytes: Int64, order: Int = 0) -> DataTiming {
        DataTiming(response: duration(bytes: bytes), damping: 1, delay: Double(order) * stagger)
    }
}

/// Moves each feature's scalar toward its target (T-024). Owned by the
/// renderer; one per map.
struct DataAnimator {
    struct Track: Equatable {
        var from: Float, to: Float
        var start: Double, duration: Double
        var curve: DataAnimation.Curve
    }
    private(set) var tracks: [String: Track] = [:]
    /// Targets waiting for the owner to stop reading (the reading guard).
    private(set) var held: [String: (target: Float, bytes: Int64, curve: DataAnimation.Curve)] = [:]

    func value(_ id: String, now: Double) -> Float? {
        guard let t = tracks[id] else { return nil }
        let p = Float(DataAnimation.progress(t.curve, now - t.start, t.duration))
        return t.from + (t.to - t.from) * p
    }

    /// Sets new targets, all at once. A feature seen for the first time starts
    /// at its target (nothing to animate from). Changes that start together
    /// are staggered, largest first. With `hold` (the reading guard) a change
    /// freezes where it is and waits for `release`. With `instant` (Reduce
    /// Motion) the value jumps to its target.
    mutating func set(_ changes: [(id: String, target: Float, bytes: Int64, curve: DataAnimation.Curve)], now: Double, hold: Bool = false, instant: Bool = false) {
        var starting: [(id: String, target: Float, bytes: Int64, curve: DataAnimation.Curve)] = []
        for c in changes {
            guard let track = tracks[c.id] else {
                tracks[c.id] = Track(from: c.target, to: c.target, start: now, duration: 0, curve: c.curve); continue
            }
            let pending = held[c.id]?.target ?? track.to
            let releasing = held[c.id] != nil && !hold
            if pending == c.target && !releasing { continue }
            let current = value(c.id, now: now) ?? c.target
            if instant {
                tracks[c.id] = Track(from: c.target, to: c.target, start: now, duration: 0, curve: c.curve); held[c.id] = nil; continue
            }
            if hold {
                tracks[c.id] = Track(from: current, to: current, start: now, duration: 0, curve: c.curve)
                held[c.id] = (c.target, c.bytes, c.curve); continue
            }
            held[c.id] = nil
            starting.append(c)
        }
        for (i, c) in starting.sorted(by: { $0.bytes > $1.bytes }).enumerated() {
            let from = value(c.id, now: now) ?? c.target
            tracks[c.id] = Track(from: from, to: c.target, start: now + Double(i) * DataAnimation.stagger,
                                 duration: c.curve == .spring ? DataAnimation.seaDuration(freed: c.bytes) : DataAnimation.duration(bytes: c.bytes), curve: c.curve)
        }
    }

    /// Starts everything the reading guard held back.
    mutating func release(now: Double) {
        let waiting = held.map { (id: $0.key, target: $0.value.target, bytes: $0.value.bytes, curve: $0.value.curve) }
        guard !waiting.isEmpty else { return }
        set(waiting, now: now)
    }

    func isAnimating(now: Double) -> Bool {
        tracks.values.contains { $0.from != $0.to && now - $0.start < $0.duration }
    }

    mutating func forget(except ids: Set<String>) { tracks = tracks.filter { ids.contains($0.key) }; held = held.filter { ids.contains($0.key) } }
}
