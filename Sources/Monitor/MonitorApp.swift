import SwiftUI
import UserNotifications
import KosaCore

// Kośarakṣaka Monitor: the login item the app registers while monitoring is
// on (D-2 c, T-045). A menu-bar icon with free space; every few minutes it
// runs the low-space check, which reads free space and may post one alert.
// It never scans and never removes anything.
//
// It is an app, not a bare tool, because only a process with its own bundle
// may post notifications: the earlier `kosa-monitor` tool aborted inside
// UNUserNotificationCenter on macOS 27 (T-009).
//
// COUPLED (no visible seam): this process shares the app's database file, its
// one-active-scan index and the recorded build (Monitor.buildFile) with the
// app. It works only while its own build is the one the app last recorded; an
// updated app registers it again (AppModel.reregisterAgentIfUpdated).

@main
struct MonitorApp: App {
    @NSApplicationDelegateAdaptor(MonitorDelegate.self) private var delegate
    @State private var model = MonitorModel()

    var body: some Scene {
        MenuBarExtra {
            MonitorMenu().environment(model).preferredColorScheme(.dark)
                .onAppear { delegate.model = model; Task { await model.refresh() } }
        } label: {
            // The label exists from launch (the menu only once opened), so the
            // alert's actions find the model even before the menu is used.
            MonitorLabel().environment(model).onAppear { delegate.model = model }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor @Observable final class MonitorModel {
    private(set) var status: MonitorStatus?
    private(set) var checking = false
    /// What the last "Check Free Space Now" found, shown under the button.
    private(set) var checkResult: String?
    let services: Services?

    init() {
        var config = KosaConfig.standard()
        #if DEBUG || KOSA_TEST_HOOKS
        if let root = ProcessInfo.processInfo.environment["KOSA_SANDBOX_ROOT"] { config = .sandbox(root: root) }
        #endif
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        // A stale copy (the app was updated) does nothing; the app registers the new one.
        guard Monitor.agentMayRun(recorded: Monitor.recordedAppBuild(config), agentBuild: build) else {
            services = nil
            Task { @MainActor in NSApp.terminate(nil) }
            return
        }
        services = try? Services.boot(config)
        Task { await self.run() }
    }

    /// Free space every minute; the scheduled check every five (its hourly
    /// slot makes repeats a no-op). Stops when the app turns monitoring off or
    /// is updated.
    private func run() async {
        var minute = 0
        while !Task.isCancelled {
            guard let s = services else { return }
            let config = s.config
            if !Monitor.agentMayRun(recorded: Monitor.recordedAppBuild(config), agentBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
                || (try? Monitor.settings(s.db))?.enabled != true {
                NSApp.terminate(nil); return
            }
            if minute % 5 == 0 { _ = await Monitor.tickLowSpaceOnly(s) }
            await refresh()
            minute += 1
            try? await Task.sleep(for: .seconds(60))
        }
    }

    func refresh() async {
        guard let s = services else { return }
        let read = await MonitorStatus.read(s)
        if read != status { status = read }
    }

    func checkNow() {
        guard let s = services, !checking else { return }
        checking = true
        let before = try? Monitor.settings(s.db)
        let paused = Monitor.isSnoozed(s.db), quiet = before.map { Monitor.inQuietHours($0) } ?? false
        Task {
            _ = await Monitor.tickLowSpaceOnly(s, manual: true)
            let run = (try? Monitor.recentRuns(s.db, limit: 5))?.first { $0.slotKey.hasPrefix("lowmanual:") }
            checkResult = MonitorStatus.manualCheckText(run: run, threshold: before?.lowSpaceBytes ?? 0, wasArmed: before?.armed ?? false, paused: paused, quiet: quiet)
            await refresh()
            checking = false
        }
    }

    func pause(_ on: Bool) {
        guard let s = services else { return }
        try? Monitor.snooze(s.db, until: on ? Date().addingTimeInterval(86_400) : Date())
        Task { await refresh() }
    }

    func openApp() {
        guard let app = Monitor.mainApp(aroundHelper: Bundle.main.bundleURL) else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

struct MonitorMenu: View {
    @Environment(MonitorModel.self) private var model
    private let tz = TimeZone.current.identifier

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let st = model.status {
                if let v = st.volume {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Bytes.format(v.free)).font(.title.weight(.semibold)).monospacedDigit()
                        Text("free now on \(v.name)").font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine).accessibilityAddTraits(.isStaticText).accessibilityIdentifier("monitor-free")
                    Gauge(value: Double(v.total - v.free), in: 0...Double(max(1, v.total))) { EmptyView() }
                        .gaugeStyle(.accessoryLinearCapacity).tint(.teal)
                        .accessibilityLabel("Used space").accessibilityValue("\(Bytes.format(v.total - v.free)) of \(Bytes.format(v.total))")
                }
                Divider()
                Label(st.alertText(tz: tz), systemImage: symbol(st.alerts))
                    .foregroundStyle(blocked(st.alerts) ? .orange : .primary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("monitor-alerts")
                Text(st.lastCheckText(tz: tz)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                if let safe = st.safeBytes, safe > 0 {
                    Text("The last scan found about \(Bytes.format(safe)) safe to reclaim.").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                Button(model.checking ? "Checking…" : "Check Free Space Now") { model.checkNow() }
                    .disabled(model.checking).accessibilityIdentifier("monitor-check")
                    .help("Reads free space only. It never scans.")
                if let result = model.checkResult {
                    Text(result).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("monitor-check-result")
                }
                if case .paused = st.alerts {
                    Button("Resume Alerts") { model.pause(false) }
                } else {
                    Button("Pause Alerts for a Day") { model.pause(true) }.disabled(st.alerts == .off)
                }
                Button("Open Kośarakṣaka") { model.openApp() }.keyboardShortcut("o")
            } else {
                Text("Kośarakṣaka Monitor is starting.").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .padding(14)
        .frame(width: 290, alignment: .leading)
    }

    private func blocked(_ a: MonitorStatus.Alerts) -> Bool { if case .blocked = a { true } else { false } }
    private func symbol(_ a: MonitorStatus.Alerts) -> String {
        switch a {
        case .armed: "bell"
        case .sent: "bell.badge"
        case .paused: "bell.slash"
        case .blocked: "exclamationmark.triangle"
        case .off: "bell.slash"
        }
    }
}

/// The menu-bar item: a drive symbol and the free space, short.
struct MonitorLabel: View {
    @Environment(MonitorModel.self) private var model
    var body: some View {
        if let v = model.status?.volume { Label(Bytes.format(v.free), systemImage: "internaldrive") } else { Image(systemName: "internaldrive") }
    }
}

@MainActor
final class MonitorDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: MonitorModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([LowSpaceAlert.notificationCategory])
    }

    /// The monitor is never "in front", but a menu open counts: show it anyway.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        await MainActor.run {
            if action == LowSpaceAlert.snoozeAction { model?.pause(true) } else { model?.openApp() }
        }
    }
}
