import AppKit
import UserNotifications
import KosaCore

/// Folders offered from outside (T-043): the Services menu ("Analyse with
/// Kośarakṣaka") and folders dropped on the Dock icon. A folder is only ever
/// proposed as a project folder; it is added after the owner confirms, and
/// nothing is scanned automatically.
enum FolderIntake {
    /// The "~/…" form of a folder inside the home folder, or nil (the same
    /// rule Settings applies: project folders must be inside home, and never in
    /// iCloud or cloud storage).
    static func projectRoot(_ path: String, home: String) -> String? {
        let p = (path as NSString).standardizingPath
        guard (try? PathSafety.lstat(p))?.isDir == true, !PathSafety.isInsideFileProvider(p) else { return nil }
        if p == home { return "~" }
        guard p.hasPrefix(home + "/") else { return nil }
        return "~" + p.dropFirst(home.count)
    }
}

/// Receives the Service and Dock drops. COUPLED to Config's NSServices entry
/// (project.yml): the selector name `analyseFolder:userData:error:` must match
/// its NSMessage ("analyseFolder").
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // T-062: the low-space alert's actions.
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([LowSpaceAlert.notificationCategory])
    }

    /// Without this, macOS drops an alert while Kośarakṣaka is in front, and
    /// the check still recorded it as sent (T-009: "Check Now" on the owner's
    /// Mac). Shown as a banner and kept in Notification Centre.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        await MainActor.run {
            if action == LowSpaceAlert.snoozeAction { model?.snoozeAlerts() } else { NSApp.activate() }
        }
    }

    @objc func analyseFolder(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        propose(urls)
    }

    func application(_ application: NSApplication, open urls: [URL]) { propose(urls) }

    private func propose(_ urls: [URL]) { model?.proposeProjectFolders(urls.map(\.path)) }
}
