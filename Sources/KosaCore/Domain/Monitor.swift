import Foundation

public struct MonitorSettings: Sendable, Equatable {
    public var enabled: Bool, intervalMinutes: Int, lowSpaceBytes: Int64, quietStart: String, quietEnd: String, tzName: String, armed: Bool
    public init(enabled: Bool, intervalMinutes: Int, lowSpaceBytes: Int64, quietStart: String, quietEnd: String, tzName: String, armed: Bool) {
        self.enabled = enabled; self.intervalMinutes = intervalMinutes; self.lowSpaceBytes = lowSpaceBytes; self.quietStart = quietStart; self.quietEnd = quietEnd; self.tzName = tzName; self.armed = armed
    }
}

public struct MonitorRun: Sendable, Identifiable, Equatable {
    public let id: String, slotKey: String, trigger: String, status: String, attempt: Int
    public let nextRetryAt: String?, freeBytes: Int64?, scanId: String?, notifiedAt: String?, errorCode: String?, errorMessage: String?, createdAt: String
    init(_ r: Row) {
        id = r.text("id"); slotKey = r.text("slot_key"); trigger = r.text("trigger"); status = r.text("status"); attempt = r.intValue("attempt")
        nextRetryAt = r.string("next_retry_at"); freeBytes = r.int("free_bytes"); scanId = r.string("scan_id"); notifiedAt = r.string("notified_at")
        errorCode = r.string("error_code"); errorMessage = r.string("error_message"); createdAt = r.text("created_at")
    }
}

/// Background monitor (D-2 c, T-045). While the app runs, its scheduler calls
/// `tick`: free space, a READ-ONLY scan, a notification. The Kośarakṣaka
/// Monitor login item (Sources/Monitor) calls `tickLowSpaceOnly`: free space
/// and a notification, never a scan. Neither ever creates a cleanup.
///
/// NOTE (coupling, deliberate): the helper shares the database file and the
/// one-active-scan index with the app. If the owner's own scan is running, the
/// monitor's scan is refused by that index and the run is recorded as skipped.
public enum Monitor {
    public static let retryDelaysMinutes = [1, 4, 16]

    public static func settings(_ db: Database) throws -> MonitorSettings {
        guard let r = try db.one("SELECT * FROM monitor_settings WHERE id = 1") else { throw KosaError("no_settings", "Monitor settings are missing.") }
        return MonitorSettings(enabled: r.bool("enabled"), intervalMinutes: r.intValue("interval_minutes"), lowSpaceBytes: r.int("low_space_bytes") ?? 0,
                               quietStart: r.text("quiet_start"), quietEnd: r.text("quiet_end"), tzName: r.text("tz_name"), armed: r.bool("armed"))
    }

    public static func save(_ db: Database, _ m: MonitorSettings) throws {
        guard (60...10080).contains(m.intervalMinutes) else { throw KosaError("bad_interval", "Choose an interval between 1 hour and 7 days.") }
        guard m.lowSpaceBytes >= 1_000_000_000, m.lowSpaceBytes <= 2_000_000_000_000 else { throw KosaError("bad_threshold", "Choose an alert threshold between 1 and 2000 GB.") }
        for t in [m.quietStart, m.quietEnd] where t.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) == nil {
            throw KosaError("bad_time", "Quiet hours use 24-hour time, like 22:00.")
        }
        guard TimeZone.isValidIdentifier(m.tzName) else { throw KosaError("bad_tz", "Choose a valid time zone.") }
        try db.run("UPDATE monitor_settings SET enabled = ?, interval_minutes = ?, low_space_bytes = ?, quiet_start = ?, quiet_end = ?, tz_name = ?, updated_at = ? WHERE id = 1",
                   m.enabled, m.intervalMinutes, m.lowSpaceBytes, m.quietStart, m.quietEnd, m.tzName, Stamp.nowIso())
    }

    /// Whether "now" falls inside quiet hours (which may wrap midnight) on this
    /// Mac's clock. Quiet hours follow the Mac's own time zone, read when the
    /// check runs, so they stay right after travel even if the app was closed;
    /// the stored tzName is only a record of the zone.
    public static func inQuietHours(_ m: MonitorSettings, now: Date = Date(), zone: TimeZone = .current) -> Bool {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"; f.timeZone = zone; f.locale = Locale(identifier: "en_US_POSIX")
        let hm = f.string(from: now)
        return m.quietStart <= m.quietEnd ? (hm >= m.quietStart && hm < m.quietEnd) : (hm >= m.quietStart || hm < m.quietEnd)
    }

    /// The interval bucket: the same slot always yields the same key, so duplicate wake-ups do nothing.
    public static func slotKey(intervalMinutes: Int, now: Date = Date()) -> String {
        let secs = Double(intervalMinutes * 60)
        return Stamp.iso(Date(timeIntervalSince1970: (now.timeIntervalSince1970 / secs).rounded(.down) * secs))
    }

    public enum TickResult: Sendable, Equatable { case disabled, duplicate, skipped, retrying, failed, succeeded(notified: Bool) }

    // MARK: Alerts (T-062)

    /// How much a low-space alert may interrupt: time-sensitive only when free
    /// space is below half the threshold (critical); otherwise an ordinary alert.
    public static func level(free: Int64, threshold: Int64) -> KosaNotification.Level {
        free < threshold / 2 ? .timeSensitive : .active
    }

    /// "Snooze 1 day": no low-space alert before `until`.
    public static func snooze(_ db: Database, until: Date) throws {
        try db.run("UPDATE monitor_settings SET snoozed_until = ? WHERE id = 1", Stamp.iso(until))
    }
    public static func snoozedUntil(_ db: Database, now: Date = Date()) -> Date? {
        guard let s = try? db.one("SELECT snoozed_until FROM monitor_settings WHERE id = 1")?.string("snoozed_until"), let d = Stamp.parse(s), now < d else { return nil }
        return d
    }
    public static func isSnoozed(_ db: Database, now: Date = Date()) -> Bool {
        guard let s = try? db.one("SELECT snoozed_until FROM monitor_settings WHERE id = 1")?.string("snoozed_until"), let d = Stamp.parse(s) else { return false }
        return now < d
    }

    /// Thrown by a notifier when macOS will not show Kośarakṣaka's alerts.
    public static let notificationsOff = KosaError("notifications_off", "Alert not shown: notifications are off for Kośarakṣaka in System Settings › Notifications.")

    /// Posts the low-space alert with its actions, unless snoozed.
    static func alertLowSpace(_ s: Services, free: Int64, threshold: Int64, body: String, now: Date) async throws -> Bool {
        guard !isSnoozed(s.db, now: now) else { return false }
        try await s.notifier.post(KosaNotification(title: "Low disk space", body: body, level: level(free: free, threshold: threshold),
                                                   category: LowSpaceAlert.category, thread: LowSpaceAlert.thread))
        return true
    }

    /// A check still "running" long after it started died mid-check: the 0.2
    /// agent aborted inside the notification call and left its hourly slot
    /// blocked (T-009). A real check takes seconds (a scan, minutes), so after
    /// 30 minutes the slot may be taken over.
    static let abandonedAfter: TimeInterval = 30 * 60
    static func isAbandoned(_ r: MonitorRun, now: Date) -> Bool {
        r.status == "running" && (Stamp.parse(r.createdAt).map { now.timeIntervalSince($0) > abandonedAfter } ?? false)
    }

    @discardableResult
    public static func tick(_ s: Services, manual: Bool = false, now: Date = Date()) async -> TickResult {
        // COUPLED (no visible seam, migration 0009): the app also completes these
        // re-measures (App/Model/Remeasure.swift) through the same database. The
        // rows' UNIQUE key and status guard make it safe for both to try.
        await Cleanup.remeasureDue(s, now: now)
        guard let m = try? settings(s.db), m.enabled || manual else { return .disabled }
        let key = manual ? "manual:" + Stamp.iso(now) : slotKey(intervalMinutes: m.intervalMinutes, now: now)
        var runId: String
        if let r = try? s.db.one("SELECT * FROM monitor_runs WHERE slot_key = ?", key) {
            let existing = MonitorRun(r)
            let due = existing.status == "retrying" && (Stamp.parse(existing.nextRetryAt).map { $0 <= now } ?? false)
            guard due || isAbandoned(existing, now: now) else { return .duplicate }
            runId = existing.id
            _ = try? s.db.run("UPDATE monitor_runs SET status = 'running', attempt = attempt + 1 WHERE id = ?", runId)
        } else {
            runId = ID.make()
            guard (try? s.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, created_at) VALUES (?, ?, ?, 'running', ?) ON CONFLICT(slot_key) DO NOTHING",
                                 runId, key, manual ? "manual" : "schedule", Stamp.nowIso())) == 1 else { return .duplicate }
        }
        func fail(_ code: String, _ message: String) -> TickResult {
            let attempt = (try? s.db.one("SELECT attempt FROM monitor_runs WHERE id = ?", runId))?.intValue("attempt") ?? 99
            if attempt <= retryDelaysMinutes.count {
                _ = try? s.db.run("UPDATE monitor_runs SET status = 'retrying', next_retry_at = ?, error_code = ?, error_message = ? WHERE id = ?",
                                  Stamp.iso(now.addingTimeInterval(Double(retryDelaysMinutes[attempt - 1] * 60))), code, message, runId)
                return .retrying
            }
            _ = try? s.db.run("UPDATE monitor_runs SET status = 'failed', finished_at = ?, error_code = ?, error_message = ? WHERE id = ?", Stamp.nowIso(), code, message, runId)
            return .failed
        }
        let free: Int64
        do { free = try await s.volumes.primary().free } catch { return fail("volume_unreadable", error.localizedDescription) }
        let scanId: String
        do {
            let settings = try SettingsStore.load(s.db)
            scanId = try Scanner.create(s, categories: TargetCategory.scannable, projectRoots: settings.projectRoots, idempotencyKey: "mon-" + runId, trigger: "scheduled")
            await Scanner.run(s, scanId: scanId)
        } catch let e as KosaError where e.code == "scan_in_progress" {
            _ = try? s.db.run("UPDATE monitor_runs SET status = 'skipped', finished_at = ?, free_bytes = ?, error_code = 'scan_in_progress', error_message = 'Your own scan was running.' WHERE id = ?", Stamp.nowIso(), free, runId)
            return .skipped
        } catch { return fail("scan_failed", error.localizedDescription) }
        let safe = ((try? Scanner.targets(s.db, scanId: scanId, classification: .safe)) ?? []).reduce(Int64(0)) { $0 + $1.sizeBytes }
        // Hysteresis: alert once per crossing; re-arm once free space recovers 10% above the threshold.
        var notified = false, note: KosaError? = nil
        if free < m.lowSpaceBytes && m.armed && !inQuietHours(m, now: now) {
            do {
                notified = try await alertLowSpace(s, free: free, threshold: m.lowSpaceBytes,
                                                   body: "\(Bytes.format(free)) free. About \(Bytes.format(safe)) is safe to reclaim — open Kośarakṣaka to review.", now: now)
                if notified { _ = try? s.db.run("UPDATE monitor_settings SET armed = 0 WHERE id = 1") }
            } catch let e as KosaError where e.code == notificationsOff.code {
                note = e   // the check succeeded; the alert stays armed until it can be shown
            } catch { return fail("notify_failed", error.localizedDescription) }
        }
        if !m.armed && Double(free) > Double(m.lowSpaceBytes) * 1.1 { _ = try? s.db.run("UPDATE monitor_settings SET armed = 1 WHERE id = 1") }
        _ = try? s.db.run("UPDATE monitor_runs SET status = 'succeeded', finished_at = ?, free_bytes = ?, scan_id = ?, notified_at = ?, error_code = ?, error_message = ? WHERE id = ?",
                          Stamp.nowIso(), free, scanId, notified ? Stamp.nowIso() : nil, note?.code, note?.message, runId)
        return .succeeded(notified: notified)
    }

    // MARK: The agent, under D-2 (c) (T-045)

    /// The app's build, written beside the database each time the app starts,
    /// so the agent can tell it is running from the same bundle.
    ///
    /// COUPLED (no visible seam): the agent runs from inside the app bundle,
    /// which an update (a new download, or a future updater) replaces. The app
    /// writes this file (AppModel.boot) and re-registers the agent after a new
    /// version starts; the agent (Sources/Monitor/main.swift) reads it before
    /// it opens the database and does nothing on a mismatch. Each side names
    /// the others; keep the file name in step.
    public static func buildFile(_ config: KosaConfig) -> String {
        ((config.databasePath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("app-build")
    }
    public static func recordAppBuild(_ config: KosaConfig, build: String) {
        try? FileManager.default.createDirectory(atPath: (buildFile(config) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? build.write(toFile: buildFile(config), atomically: true, encoding: .utf8)
    }
    public static func recordedAppBuild(_ config: KosaConfig) -> String? {
        (try? String(contentsOfFile: buildFile(config), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// The main app around the monitor login item at
    /// `…/Name.app/Contents/Library/LoginItems/Monitor.app`, or nil when the
    /// helper is anywhere else (a relative path included: launchd once gave the
    /// old agent a relative argv[0], T-009).
    public static func mainApp(aroundHelper helper: URL) -> URL? {
        let parts = helper.standardizedFileURL.pathComponents
        guard helper.path.hasPrefix("/"), parts.count >= 5, parts[parts.count - 1].hasSuffix(".app"),
              parts[parts.count - 2] == "LoginItems", parts[parts.count - 3] == "Library", parts[parts.count - 4] == "Contents",
              parts[parts.count - 5].hasSuffix(".app") else { return nil }
        return helper.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The agent may work only when its bundle is the build the app last ran
    /// (or the app has not recorded one yet).
    public static func agentMayRun(recorded: String?, agentBuild: String?) -> Bool {
        guard let recorded, !recorded.isEmpty else { return true }
        return recorded == agentBuild
    }

    /// The monitor login item's check (D-2 c): it reads only the volume's free
    /// space (so it needs no Full Disk Access), notifies once per crossing
    /// outside quiet hours, and completes due re-measures. It never scans:
    /// scans run in the app (BackgroundWork, Monitor.tick). `manual` is the
    /// menu's "Check Free Space Now": its own slot, still no scan.
    @discardableResult
    public static func tickLowSpaceOnly(_ s: Services, manual: Bool = false, now: Date = Date()) async -> TickResult {
        await Cleanup.remeasureDue(s, now: now)
        guard let m = try? settings(s.db), m.enabled else { return .disabled }
        let key = manual ? "lowmanual:" + Stamp.iso(now) : "low:" + slotKey(intervalMinutes: m.intervalMinutes, now: now)
        var runId = ID.make()
        if (try? s.db.run("INSERT INTO monitor_runs (id, slot_key, trigger, status, created_at) VALUES (?, ?, ?, 'running', ?) ON CONFLICT(slot_key) DO NOTHING",
                          runId, key, manual ? "manual" : "schedule", Stamp.nowIso())) != 1 {
            // The slot is taken: by a finished check (nothing to do), or by one
            // that died mid-check and left it "running" (taken over).
            guard let r = try? s.db.one("SELECT * FROM monitor_runs WHERE slot_key = ?", key), isAbandoned(MonitorRun(r), now: now) else { return .duplicate }
            runId = MonitorRun(r).id
            _ = try? s.db.run("UPDATE monitor_runs SET attempt = attempt + 1, error_code = NULL, error_message = NULL WHERE id = ?", runId)
        }
        let free: Int64
        do { free = try await s.volumes.primary().free } catch {
            _ = try? s.db.run("UPDATE monitor_runs SET status = 'failed', finished_at = ?, error_code = 'volume_unreadable', error_message = ? WHERE id = ?", Stamp.nowIso(), error.localizedDescription, runId)
            return .failed
        }
        // What the last scan found safe, read from the record: nothing is scanned here.
        let safe = (try? Scanner.latestSucceeded(s.db).map { try Scanner.targets(s.db, scanId: $0.id, classification: .safe).reduce(Int64(0)) { $0 + $1.sizeBytes } }) ?? nil
        var notified = false, note: KosaError? = nil
        if free < m.lowSpaceBytes && m.armed && !inQuietHours(m, now: now) {
            let body = "\(Bytes.format(free)) free." + (safe.map { $0 > 0 ? " The last scan found about \(Bytes.format($0)) safe to reclaim — open Kośarakṣaka to review." : "" } ?? " Open Kośarakṣaka to see what can be reclaimed.")
            do {
                if try await alertLowSpace(s, free: free, threshold: m.lowSpaceBytes, body: body, now: now) {
                    notified = true
                    _ = try? s.db.run("UPDATE monitor_settings SET armed = 0 WHERE id = 1")
                }
            } catch let e as KosaError {
                note = e
            } catch {
                note = KosaError("notify_failed", "Alert not shown: \(error.localizedDescription)")
            }
        }
        if !m.armed && Double(free) > Double(m.lowSpaceBytes) * 1.1 { _ = try? s.db.run("UPDATE monitor_settings SET armed = 1 WHERE id = 1") }
        _ = try? s.db.run("UPDATE monitor_runs SET status = 'succeeded', finished_at = ?, free_bytes = ?, notified_at = ?, error_code = ?, error_message = ? WHERE id = ?",
                          Stamp.nowIso(), free, notified ? Stamp.nowIso() : nil, note?.code, note?.message, runId)
        return .succeeded(notified: notified)
    }

    public static func recentRuns(_ db: Database, limit: Int = 20) throws -> [MonitorRun] {
        try db.all("SELECT * FROM monitor_runs ORDER BY created_at DESC LIMIT ?", limit).map(MonitorRun.init)
    }
}
