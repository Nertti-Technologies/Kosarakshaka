import Foundation

/// What the Kośarakṣaka Monitor menu shows (T-045): free space now, the alert
/// threshold, the last check and the state of alerts, all read from the
/// shared database and the volume. Reading it never scans and never changes
/// anything.
public struct MonitorStatus: Sendable, Equatable {
    public enum Alerts: Sendable, Equatable {
        /// An alert is shown when free space falls below the threshold.
        case armed
        /// One was shown; the next waits until free space recovers.
        case sent
        case paused(until: Date)
        /// The last alert could not be shown (for example notifications are off).
        case blocked(String)
        case off
    }

    public var volume: VolumeInfo?
    public var threshold: Int64
    public var lastCheck: MonitorRun?
    public var alerts: Alerts
    /// What the last scan found safe to reclaim, and when it finished.
    public var safeBytes: Int64?
    public var lastScanAt: String?

    public static func read(_ s: Services, now: Date = Date()) async -> MonitorStatus {
        let m = try? Monitor.settings(s.db)
        let last = try? Monitor.recentRuns(s.db, limit: 1).first
        let scan = try? Scanner.latestSucceeded(s.db)
        let safe = scan.flatMap { try? Scanner.targets(s.db, scanId: $0.id, classification: .safe).reduce(Int64(0)) { $0 + $1.sizeBytes } }
        return MonitorStatus(volume: try? await s.volumes.primary(), threshold: m?.lowSpaceBytes ?? 0, lastCheck: last,
                             alerts: alerts(settings: m, pausedUntil: Monitor.snoozedUntil(s.db, now: now), lastCheck: last),
                             safeBytes: safe, lastScanAt: scan?.finishedAt)
    }

    /// The order matters: off, then paused, then a last alert that could not
    /// be shown, then armed or already sent.
    public static func alerts(settings m: MonitorSettings?, pausedUntil: Date?, lastCheck: MonitorRun?) -> Alerts {
        guard let m, m.enabled else { return .off }
        if let pausedUntil { return .paused(until: pausedUntil) }
        if let code = lastCheck?.errorCode, code == "notifications_off" || code == "notify_failed" {
            return .blocked(lastCheck?.errorMessage ?? "The last alert could not be shown.")
        }
        return m.armed ? .armed : .sent
    }

    public func alertText(tz: String) -> String {
        switch alerts {
        case .armed: "Alerts when free space is below \(Bytes.format(threshold))"
        case .sent: "Alert shown; the next one waits until free space recovers"
        case .paused(let until): "Alerts paused until \(formatInstant(Stamp.iso(until), tz: tz))"
        case .blocked(let why): why
        case .off: "Monitoring is off"
        }
    }

    /// What "Check Free Space Now" found, in one sentence. `wasArmed`,
    /// `paused` and `quiet` are read just before the check: the check itself
    /// disarms alerts when it sends one.
    public static func manualCheckText(run: MonitorRun?, threshold: Int64, wasArmed: Bool, paused: Bool, quiet: Bool) -> String {
        guard let r = run, r.status == "succeeded", let free = r.freeBytes else { return "The check did not finish. Try again in a moment." }
        let head = "\(Bytes.format(free)) free"
        if r.notifiedAt != nil {
            return "\(head), below your \(Bytes.format(threshold)) alert level. Alert sent; if no banner appeared, a Focus may be keeping it in Notification Centre."
        }
        if r.errorCode != nil { return "\(head). \(r.errorMessage ?? "The alert could not be shown.")" }
        if free >= threshold { return "\(head), above your \(Bytes.format(threshold)) alert level, so no alert." }
        if paused { return "\(head), below your alert level. Alerts are paused." }
        if quiet { return "\(head), below your alert level. The alert waits until quiet hours end." }
        if !wasArmed { return "\(head), below your alert level. The alert was already sent; the next one waits until free space recovers." }
        return "\(head)."
    }

    public func lastCheckText(tz: String) -> String {
        guard let r = lastCheck else { return "No checks yet" }
        let when = formatInstant(r.createdAt, tz: tz)
        switch r.status {
        case "succeeded": return "Last check \(when)" + (r.freeBytes.map { ": \(Bytes.format($0)) free" } ?? "")
        case "running": return "Checking since \(when)"
        case "skipped": return "Last check \(when): skipped"
        default: return "Last check \(when) did not finish"
        }
    }
}
