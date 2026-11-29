import Foundation

/// Which Xcode `xcrun` should use for the simulator tools (T-009).
///
/// `xcrun` follows the Mac's selected developer directory. When that is the
/// Command Line Tools, which have no `simctl`, every `xcrun simctl` fails with
/// "unable to find utility" (seen on the owner's Mac, macOS 27). Kośarakṣaka
/// then points `xcrun` at an installed Xcode through `DEVELOPER_DIR` for its
/// own commands only. It never changes the Mac's selection (`xcode-select`).
public enum DeveloperDirectory {
    /// Where `xcode-select` records the selection.
    static let selectionLink = "/var/db/xcode_select_link"

    /// The developer directory to pass, or nil when the selected one already
    /// has `simctl` (or no Xcode is installed: the tools are then not offered).
    public static func forSimulatorTools() -> String? { cached.value }

    /// Read once per process: the selection rarely changes while the app runs,
    /// and every `xcrun` call would otherwise list /Applications.
    private static let cached = Box(resolve(
        selected: try? FileManager.default.destinationOfSymbolicLink(atPath: selectionLink),
        installed: installedXcodes(),
        hasSimctl: { FileManager.default.isExecutableFile(atPath: ($0 as NSString).appendingPathComponent("usr/bin/simctl")) }))

    /// The choice, separated from the file system for tests: nothing when the
    /// selected directory has `simctl`; otherwise the newest installed Xcode
    /// that has it. `installed` pairs each Xcode's Developer folder with its
    /// version.
    static func resolve(selected: String?, installed: [(developer: String, version: String)], hasSimctl: (String) -> Bool) -> String? {
        if let selected, hasSimctl(selected) { return nil }
        return installed.filter { hasSimctl($0.developer) }
            .max { Rules.versionNumbers($0.version).lexicographicallyPrecedes(Rules.versionNumbers($1.version)) }?.developer
    }

    /// `/Applications/Xcode*.app`, with each one's short version.
    static func installedXcodes(in folder: String = "/Applications") -> [(developer: String, version: String)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.compactMap { name in
            let app = (folder as NSString).appendingPathComponent(name)
            guard let version = Bundle(path: app)?.infoDictionary?["CFBundleShortVersionString"] as? String else { return nil }
            return ((app as NSString).appendingPathComponent("Contents/Developer"), version)
        }
    }

    private final class Box: Sendable {
        let value: String?
        init(_ value: String?) { self.value = value }
    }
}
