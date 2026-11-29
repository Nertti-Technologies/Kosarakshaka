import Foundation

/// What "Select all safe" may pick (T-015). Only items that are safe AND were
/// measured properly: an item whose size is unknown, truncated or zero, or
/// whose tool could not answer, is never selected for the owner by default.
/// They can still be selected one by one.
public enum Selection {
    /// Reason codes that mean the size is not a measurement.
    public static let unmeasuredReasons: Set<String> = ["estimate_truncated", "tool_not_running", "unmeasured"]

    public static func safeDefaults(_ targets: [Target], settled: Set<String> = []) -> [String] {
        targets.filter { t in
            t.classification == .safe
                && t.confidence != .low
                && !unmeasuredReasons.contains(t.reasonCode)
                && t.sizeBytes > 0
                && !settled.contains(t.id)
        }.map(\.id)
    }
}
