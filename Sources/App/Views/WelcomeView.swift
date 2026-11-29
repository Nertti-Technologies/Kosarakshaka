import SwiftUI
import ServiceManagement
import UserNotifications
import KosaCore

/// The welcome window (T-044): why Kośarakṣaka asks for access, a link to the
/// right pane, the grant seen live (no relaunch), and optional background
/// monitoring. It never blocks the main window, and "Continue with a limited
/// scan" is always there. Plain text, one prominent button.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var notificationsAsked = false

    var body: some View {
        let granted = model.access == .granted
        VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to Kośarakṣaka").font(.largeTitle.weight(.semibold))
            Text("Kośarakṣaka finds the build output, caches and old worktrees developer tools leave behind, explains each one, and removes only what you review and confirm. It reads to measure; it never uploads anything.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            step(1, "Full Disk Access", done: granted) {
                // Not "Granted": the probe cannot tell a grant from locations that
                // never needed one (on macOS 27.0.1 none of the current ones do, T-009).
                Text(granted ? "Nothing to do. Every location Kośarakṣaka scans can be read."
                     : "Some caches live in folders macOS protects. Without access those places are listed as not scanned, never as empty.")
                    .fixedSize(horizontal: false, vertical: true)
                if !granted {
                    Button("Open Privacy & Security…") { model.openFullDiskAccessSettings() }.accessibilityIdentifier("welcome-fda")
                }
            }

            step(2, "Background checks (optional)", done: model.monitor.enabled) {
                Toggle("Tell me when free space runs low", isOn: Binding(get: { model.monitor.enabled }, set: { on in
                    var m = model.monitor; m.enabled = on; model.saveMonitor(m)
                }))
                .accessibilityIdentifier("welcome-monitor")
                if model.monitor.enabled {
                    Label(Self.agentText(model.agentState), systemImage: model.agentState == .enabled ? "checkmark.circle" : "info.circle")
                        .font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("welcome-agent")
                    if model.agentState == .requiresApproval {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    if !notificationsAsked {
                        Button("Allow Notifications…") {
                            notificationsAsked = true
                            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) }
                        }
                    }
                }
            }

            Spacer(minLength: 0)
            HStack {
                Button("Continue with a Limited Scan") { finish() }.accessibilityIdentifier("welcome-limited")
                Spacer()
                Button(granted ? "Start" : "Done") { finish() }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("welcome-done")
            }
        }
        .padding(28)
        .frame(width: 560, height: 520, alignment: .topLeading)
        .motion(.standard, value: granted)
        // A grant made in System Settings shows here within two seconds.
        .task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(2)); model.refreshAccess() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshAccess() }
    }

    private func finish() { model.finishOnboarding(); dismiss() }

    @ViewBuilder
    private func step<C: View>(_ n: Int, _ title: String, done: Bool, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
                .font(.title2).foregroundStyle(done ? Color.green : .secondary)
                .statusSymbolChange()
                .accessibilityLabel(done ? "Done" : "Step \(n)")
                .accessibilityIdentifier("welcome-mark-\(n)")
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                content()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome-step-\(n)")
    }

    static func agentText(_ s: SMAppService.Status) -> String {
        switch s {
        case .enabled: "The background check is installed."
        case .requiresApproval: "macOS asks you to allow it in Login Items. That is expected."
        case .notRegistered: "Not installed yet. It installs when you turn this on."
        case .notFound: "The background check could not be found in this copy of the app. Reinstall Kośarakṣaka from its disk image."
        @unknown default: "Its state is unknown."
        }
    }
}
