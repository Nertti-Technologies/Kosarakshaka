import Foundation
import Darwin
import LocalAuthentication
import UserNotifications

// MARK: - Protocols (the narrow seams the domain depends on)

public struct VolumeInfo: Sendable, Equatable, Identifiable {
    public var id: String { mount }
    public let name: String, mount: String
    public let total: Int64, free: Int64
    public let writable: Bool
    /// What would be free if macOS purged its caches and local snapshots. Shown
    /// as a secondary figure only; `free` (space free now) is what every
    /// headline and every recorded before/after uses.
    public var availableIfPurged: Int64? = nil
}

public protocol Volumes: Sendable {
    func primary() async throws -> VolumeInfo
    func mounted() async throws -> [VolumeInfo]
}

public protocol Tools: Sendable {
    func available(_ name: String) async -> Bool
    /// What Docker's engine reports (T-033). Throws when Docker is not answering.
    func dockerUsage() async throws -> DockerUsage
    /// The items a tool manages and can remove one by one, for a rule (T-030):
    /// simulators, runtimes, models, emulators. Read-only listing. Throws when
    /// the tool could not be asked; an empty list means it has none.
    func items(_ ruleKey: String) async throws -> [ToolItem]
    /// A tool's version string (`<tool> --version`), or nil if it did not say.
    func version(_ tool: String) async -> String?
    /// Runs an allow-listed cleanup command. `target` is the canonical path or tool URL it acts on.
    func run(_ argv: [String], target: String) async throws
}

extension Tools {
    /// Docker's build cache, as before T-033.
    public func dockerBuilderCacheBytes() async throws -> Int64 { try await dockerUsage().buildCache ?? 0 }
}

/// One thing a tool manages (T-030): its name as the tool knows it, its size
/// when known, a folder to measure instead, and whether it must be kept.
public struct ToolItem: Sendable, Equatable, Codable {
    public var name: String
    public var bytes: Int64?
    /// A folder holding the item, measured when the tool reports no size.
    public var path: String?
    /// Kept, with a reason code (e.g. "newest_kept", "in_use"); nil when it may be offered.
    public var keep: String?
    public var note: String?
    public init(name: String, bytes: Int64? = nil, path: String? = nil, keep: String? = nil, note: String? = nil) {
        self.name = name; self.bytes = bytes; self.path = path; self.keep = keep; self.note = note
    }
}

/// Docker's reclaimable space by kind (T-033). Nil: not reported.
public struct DockerUsage: Sendable, Equatable, Codable {
    public var buildCache: Int64?, danglingImages: Int64?, unusedImages: Int64?, stoppedContainers: Int64?, anonymousVolumes: Int64?
    public var serverVersion: String?
    public var context: String?
    public init(buildCache: Int64? = nil, danglingImages: Int64? = nil, unusedImages: Int64? = nil, stoppedContainers: Int64? = nil, anonymousVolumes: Int64? = nil,
                serverVersion: String? = nil, context: String? = nil) {
        self.buildCache = buildCache; self.danglingImages = danglingImages; self.unusedImages = unusedImages; self.stoppedContainers = stoppedContainers
        self.anonymousVolumes = anonymousVolumes; self.serverVersion = serverVersion; self.context = context
    }
    /// The engine's major version, for the volumes gate.
    public var majorVersion: Int? { serverVersion.flatMap { Int($0.split(separator: ".").first ?? "") } }
}

public struct StartupItemInfo: Sendable, Codable, Equatable {
    public var domain: String, label: String
    public var plist: String?, program: String?, signer: String
    public var loaded: Bool, disabled: Bool
}

public protocol Launchd: Sendable {
    func list() async throws -> [StartupItemInfo]
    @discardableResult func setDisabled(_ label: String, _ disabled: Bool) async throws -> [String]
    func isDisabled(_ label: String) async throws -> Bool
}

public protocol Backups: Sendable {
    @discardableResult func setExcluded(_ path: String, _ excluded: Bool) async throws -> [String]
    func isExcluded(_ path: String) async throws -> Bool
}

/// A notification (T-062): how much it may interrupt, its category (which
/// carries the "Open" and "Snooze 1 day" actions) and its thread.
public struct KosaNotification: Sendable, Equatable {
    public enum Level: String, Sendable { case passive, active, timeSensitive }
    public var title: String, body: String
    public var level: Level = .active
    public var category: String? = nil
    public var thread: String? = nil
    public init(title: String, body: String, level: Level = .active, category: String? = nil, thread: String? = nil) {
        self.title = title; self.body = body; self.level = level; self.category = category; self.thread = thread
    }
}

public protocol Notifier: Sendable { func post(_ n: KosaNotification) async throws }

extension Notifier {
    public func notify(title: String, body: String) async throws { try await post(KosaNotification(title: title, body: body)) }
}

/// The low-space notification's category and actions (T-062). The app
/// registers it and handles the actions (AppDelegate).
public enum LowSpaceAlert {
    public static let category = "low-space"
    public static let openAction = "open", snoozeAction = "snooze-1d"
    public static let thread = "free-space"
    /// The alert's Open and Snooze actions, registered by whichever process
    /// posts it (the app and the monitor login item).
    public static var notificationCategory: UNNotificationCategory {
        UNNotificationCategory(identifier: category, actions: [
            UNNotificationAction(identifier: openAction, title: "Open", options: [.foreground]),
            UNNotificationAction(identifier: snoozeAction, title: "Snooze 1 Day", options: []),
        ], intentIdentifiers: [])
    }
}

/// Asks the macOS owner to prove presence (Touch ID or password) before a destructive step.
public protocol Authenticator: Sendable { func confirm(reason: String) async throws }

/// What one open of a location said. EPERM is the privacy control (Full Disk
/// Access); EACCES is ordinary permission bits, which that grant does not change.
public enum AccessState: Sendable, Equatable {
    case readable, needsFullDiskAccess, notPermitted, missing, error(Int32)
}
public struct AccessResult: Sendable, Equatable {
    public let path: String
    public let state: AccessState
    public init(path: String, state: AccessState) { self.path = path; self.state = state }
}

/// Opens each location once and closes it again; nothing is read.
public protocol AccessProbe: Sendable { func probe(_ paths: [String]) -> [AccessResult] }

/// Whether processes hold files open under a path (T-039).
public enum InUseResult: Sendable, Equatable {
    case free
    case inUse(pids: [Int32], names: [String])
    /// The check itself could not be made; callers decide by tier.
    case unknown
}

/// Asks whether anything has files open under a path, or a known build
/// service of the path's tool is running. Read-only.
public protocol InUseProbe: Sendable { func holders(of path: String, tool: String) -> InUseResult }

/// A local APFS snapshot (T-011). Snapshots are backups: Kośarakṣaka only lists
/// them; no command that deletes or thins them is ever on the allow-list.
public struct LocalSnapshot: Sendable, Equatable, Codable {
    public enum Creator: Sendable, Equatable, Codable { case timeMachine, other(String), unknown }
    public var name: String
    public var date: Date?
    public var creator: Creator
    /// nil: macOS did not report a size (the usual case).
    public var bytes: Int64?
    public init(name: String, date: Date?, creator: Creator, bytes: Int64? = nil) { self.name = name; self.date = date; self.creator = creator; self.bytes = bytes }
}

/// Lists local snapshots on a volume. Throws when the list could not be read:
/// callers record "unknown", never "none".
public protocol Snapshots: Sendable { func list(volume: String) async throws -> [LocalSnapshot] }

// MARK: - Real implementations

public struct RealVolumes: Volumes {
    let home: String
    public init(home: String) { self.home = home }
    public func primary() async throws -> VolumeInfo {
        let v = try URL(fileURLWithPath: home).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                                                         .volumeLocalizedNameKey, .volumeIsReadOnlyKey])
        // Free now, not "important usage": that one counts space macOS may purge
        // later, so a cleanup's before/after could include a purge or miss the
        // freed space. Migration 0002 records which figure each row holds.
        return VolumeInfo(name: v.volumeLocalizedName ?? "Startup disk", mount: "/", total: Int64(v.volumeTotalCapacity ?? 0),
                          free: Int64(v.volumeAvailableCapacity ?? 0), writable: !(v.volumeIsReadOnly ?? false),
                          availableIfPurged: v.volumeAvailableCapacityForImportantUsage)
    }
    public func mounted() async throws -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey, .volumeIsReadOnlyKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.volumeIsBrowsable ?? true else { return nil }
            return VolumeInfo(name: v.volumeLocalizedName ?? u.lastPathComponent, mount: u.path, total: Int64(v.volumeTotalCapacity ?? 0),
                              free: Int64(v.volumeAvailableCapacity ?? 0), writable: !(v.volumeIsReadOnly ?? false))
        }
    }
}

public struct RealTools: Tools {
    let runner: ProcessRunner
    let timeout: TimeInterval
    public init(runner: ProcessRunner, timeout: TimeInterval) { self.runner = runner; self.timeout = timeout }
    public func available(_ name: String) async -> Bool { runner.which(name) != nil }
    public func dockerUsage() async throws -> DockerUsage {
        let df = try await runner.runReadOnly(["docker", "system", "df", "--format", "{{json .}}"], timeout: 15).stdout
        var u = Self.parseDockerDF(df)
        u.serverVersion = (try? await runner.runReadOnly(["docker", "version", "--format", "{{.Server.Version}}"], timeout: 10).stdout)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        u.context = (try? await runner.runReadOnly(["docker", "context", "show"], timeout: 10).stdout)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        return u
    }

    /// `docker system df --format '{{json .}}'`: one JSON object per line with
    /// Type and Reclaimable (or Size). Unknown lines are skipped.
    static func parseDockerDF(_ out: String) -> DockerUsage {
        var u = DockerUsage()
        for line in out.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let type = (row["Type"] as? String)?.lowercased() else { continue }
            let bytes = parseSize((row["Reclaimable"] as? String) ?? (row["Size"] as? String) ?? "")
            if type.contains("build cache") { u.buildCache = bytes }
            else if type.contains("image") { u.unusedImages = bytes }
            else if type.contains("container") { u.stoppedContainers = bytes }
            else if type.contains("volume") { u.anonymousVolumes = bytes }
        }
        return u
    }

    public func version(_ tool: String) async -> String? {
        guard runner.which(tool) != nil else { return nil }
        return (try? await runner.runReadOnly([tool, "--version"], timeout: 10).stdout)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Read-only listings, one per rule. Formats are parsed tolerantly: an
    /// unrecognised line is skipped, never guessed.
    public func items(_ ruleKey: String) async throws -> [ToolItem] {
        switch ruleKey {
        case "xcode.simulators-unavailable":
            return Self.parseSimctlDevices(try await runner.runReadOnly(["xcrun", "simctl", "list", "devices", "unavailable", "-j"], timeout: 20).stdout)
        case "xcode.simulator-runtime":
            // Both read-only; the device list says which runtimes simulators use.
            let runtimes = try await runner.runReadOnly(["xcrun", "simctl", "runtime", "list", "-j"], timeout: 20).stdout
            let devices = try await runner.runReadOnly(["xcrun", "simctl", "list", "devices", "-j"], timeout: 20).stdout
            return Self.parseSimctlRuntimes(runtimes, devices: devices)
        case "ollama.model":
            return Self.parseOllamaList(try await runner.runReadOnly(["ollama", "list"], timeout: 15).stdout)
        case "android.avd":
            return Self.parseAVDList(try await runner.runReadOnly(["avdmanager", "list", "avd", "-c"], timeout: 30).stdout)
        case "nuget.http-cache", "nuget.temp", "nuget.global-packages":
            let name = String(ruleKey.dropFirst("nuget.".count))
            return Self.parseNugetLocals(try await runner.runReadOnly(["dotnet", "nuget", "locals", "all", "--list"], timeout: 20).stdout).filter { $0.name == name }
        default:
            // Listings whose output format is not yet confirmed on this Mac
            // (Hugging Face repositories, conda, Yarn 2+)
            // offer nothing until it is (T-009, T-052).
            return []
        }
    }

    /// `xcrun simctl list devices … -j`: {"devices": {runtime: [{udid, dataPath, …}]}}.
    static func parseSimctlDevices(_ out: String) -> [ToolItem] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any], let devices = root["devices"] as? [String: Any] else { return [] }
        return devices.values.flatMap { ($0 as? [[String: Any]]) ?? [] }.compactMap { d in
            guard let udid = d["udid"] as? String else { return nil }
            return ToolItem(name: udid, path: d["dataPath"] as? String, note: d["name"] as? String)
        }.sorted { $0.name < $1.name }
    }

    /// `simctl runtime list -j` (format checked on macOS 27, T-009): an object
    /// of disk images keyed by UUID, each with `identifier`,
    /// `runtimeIdentifier`, `platformIdentifier`, `version`, `build`,
    /// `sizeBytes` and `deletable`. Kept: the newest version per platform,
    /// any runtime a simulator uses (`simctl list devices -j` keys devices by
    /// runtime identifier), and any image the tool says it cannot delete. An
    /// image missing a field is skipped, never guessed.
    static func parseSimctlRuntimes(_ out: String, devices: String) -> [ToolItem] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] else { return [] }
        let used: Set<String> = {
            guard let d = try? JSONSerialization.jsonObject(with: Data(devices.utf8)) as? [String: Any],
                  let byRuntime = d["devices"] as? [String: Any] else { return [] }
            return Set(byRuntime.filter { (($0.value as? [Any]) ?? []).isEmpty == false }.keys)
        }()
        struct Image { let id, runtime, platform, version, build: String; let bytes: Int64; let deletable: Bool }
        let images: [Image] = root.values.compactMap { v in
            guard let i = v as? [String: Any], let id = i["identifier"] as? String, let runtime = i["runtimeIdentifier"] as? String,
                  let platform = i["platformIdentifier"] as? String, let version = i["version"] as? String,
                  let size = (i["sizeBytes"] as? NSNumber)?.int64Value else { return nil }
            return Image(id: id, runtime: runtime, platform: platform, version: version, build: i["build"] as? String ?? "",
                         bytes: size, deletable: (i["deletable"] as? Bool) ?? false)
        }
        var newest: [String: String] = [:]
        for (platform, group) in Dictionary(grouping: images, by: \.platform) {
            newest[platform] = group.max { Rules.versionNumbers($0.version).lexicographicallyPrecedes(Rules.versionNumbers($1.version)) }?.id
        }
        return images.map { im in
            let os = (im.runtime.split(separator: ".").last.map(String.init) ?? im.runtime).split(separator: "-").first.map(String.init) ?? ""
            let keep: String? = newest[im.platform] == im.id ? "newest_kept" : used.contains(im.runtime) ? "in_use" : !im.deletable ? "not_deletable" : nil
            return ToolItem(name: im.id, bytes: im.bytes, keep: keep, note: "\(os) \(im.version)\(im.build.isEmpty ? "" : " (\(im.build))")")
        }.sorted { $0.name < $1.name }
    }

    /// `ollama list`: a header, then NAME ID SIZE MODIFIED columns.
    static func parseOllamaList(_ out: String) -> [ToolItem] {
        out.split(separator: "\n").dropFirst().compactMap { line in
            let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard cols.count >= 4, let size = cols.firstIndex(where: { ["KB", "MB", "GB", "TB"].contains($0.uppercased()) }), size >= 1 else { return nil }
            return ToolItem(name: cols[0], bytes: parseSize(cols[size - 1] + " " + cols[size]))
        }
    }

    /// `dotnet nuget locals all --list`: "http-cache: /path" per line (the path is measured).
    static func parseNugetLocals(_ out: String) -> [ToolItem] {
        out.split(separator: "\n").compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces), path = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard ["http-cache", "temp", "global-packages", "plugins-cache"].contains(name), path.hasPrefix("/") else { return nil }
            return ToolItem(name: name, path: path)
        }
    }

    /// `avdmanager list avd -c`: one AVD name per line.
    static func parseAVDList(_ out: String) -> [ToolItem] {
        out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.range(of: #"^[A-Za-z0-9._-]{1,100}$"#, options: .regularExpression) != nil }.map { ToolItem(name: $0) }
    }

    static func parseSize(_ s: String) -> Int64 {
        guard let m = s.firstMatch(of: /([\d.]+)\s*([KMGT]?B)/), let v = Double(m.1) else { return 0 }
        let mult: Double = ["B": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][m.2.uppercased()] ?? 1
        return Int64(v * mult)
    }
    public func run(_ argv: [String], target: String) async throws { _ = try await runner.run(argv, timeout: timeout) }
}

public struct RealLaunchd: Launchd {
    let runner: ProcessRunner, home: String
    public init(runner: ProcessRunner, home: String) { self.runner = runner; self.home = home }
    private var uid: String { String(getuid()) }
    public func list() async throws -> [StartupItemInfo] {
        var disabled = Set<String>()
        if let out = try? await runner.runReadOnly(["/bin/launchctl", "print-disabled", "gui/\(uid)"], timeout: 5).stdout {
            for m in out.matches(of: /"([^"]+)"\s*=>\s*(true|disabled)/) { disabled.insert(String(m.1)) }
        }
        var items: [StartupItemInfo] = []
        for (dir, domain) in [((home as NSString).appendingPathComponent("Library/LaunchAgents"), "user_agent"), ("/Library/LaunchAgents", "global_agent"), ("/Library/LaunchDaemons", "daemon")] {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names.sorted() where name.hasSuffix(".plist") {
                let path = (dir as NSString).appendingPathComponent(name)
                let dict = NSDictionary(contentsOfFile: path) as? [String: Any] ?? [:]
                let label = dict["Label"] as? String ?? String(name.dropLast(6))
                let program = dict["Program"] as? String ?? (dict["ProgramArguments"] as? [String])?.first
                var signer = "unknown"
                if let program, FileManager.default.fileExists(atPath: program) {
                    if let r = try? await runner.run(["/usr/bin/codesign", "-dv", program], timeout: 5) {
                        signer = r.stderr.contains("Authority=Apple") ? "apple" : (r.stderr.firstMatch(of: /TeamIdentifier=(\w+)/).map { String($0.1) } ?? "signed")
                    } else { signer = "unsigned" }
                }
                items.append(StartupItemInfo(domain: domain, label: label, plist: path, program: program, signer: signer, loaded: !disabled.contains(label), disabled: disabled.contains(label)))
            }
        }
        return items
    }
    public func setDisabled(_ label: String, _ disabled: Bool) async throws -> [String] {
        let argv = ["/bin/launchctl", disabled ? "disable" : "enable", "gui/\(uid)/\(label)"]
        _ = try await runner.run(argv, timeout: 10)
        return argv
    }
    public func isDisabled(_ label: String) async throws -> Bool { try await list().contains { $0.label == label && $0.disabled } }
}

public struct RealBackups: Backups {
    let runner: ProcessRunner
    public init(runner: ProcessRunner) { self.runner = runner }
    public func setExcluded(_ path: String, _ excluded: Bool) async throws -> [String] {
        let argv = ["/usr/bin/tmutil", excluded ? "addexclusion" : "removeexclusion", path]
        _ = try await runner.run(argv, timeout: 10)
        return argv
    }
    public func isExcluded(_ path: String) async throws -> Bool {
        try await runner.runReadOnly(["/usr/bin/tmutil", "isexcluded", path], timeout: 10).stdout.contains("[Excluded]")
    }
}

public struct RealNotifier: Notifier {
    public init() {}
    public func post(_ n: KosaNotification) async throws {
        let center = UNUserNotificationCenter.current()
        // The answer matters: adding a request macOS will not show succeeds
        // silently, and the check would record an alert nobody saw (T-009).
        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert])
            settings = await center.notificationSettings()
        }
        // Allowed, and shown somewhere: as a banner or in Notification Centre.
        // A Focus can still hold banners back; macOS does not tell apps (T-009).
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
              settings.alertSetting == .enabled || settings.notificationCenterSetting == .enabled else { throw Monitor.notificationsOff }
        let content = UNMutableNotificationContent()
        content.title = n.title; content.body = n.body
        content.interruptionLevel = switch n.level { case .passive: .passive; case .active: .active; case .timeSensitive: .timeSensitive }
        if let c = n.category { content.categoryIdentifier = c }
        if let t = n.thread { content.threadIdentifier = t }
        try await center.add(UNNotificationRequest(identifier: ID.make(), content: content, trigger: nil))
    }
}

public struct RealAuthenticator: Authenticator {
    public init() {}
    public func confirm(reason: String) async throws {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            throw KosaError("auth_unavailable", "This Mac cannot confirm your identity right now (\(err?.localizedDescription ?? "no password set")).")
        }
        do { _ = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) }
        catch { throw KosaError("auth_cancelled", "Cleanup was not started because your identity was not confirmed.") }
    }
}

/// The privacy control is applied when a file is opened, so the check must be
/// an actual open: permission bits (`access`, `isReadableFile`) say nothing
/// about it. A folder is opened with opendir and closed without reading an
/// entry; a file with open(O_RDONLY) and closed without reading a byte.
public struct RealAccessProbe: AccessProbe {
    public init() {}
    public func probe(_ paths: [String]) -> [AccessResult] {
        paths.map { path in
            var st = Darwin.stat()
            guard stat(path, &st) == 0 else { return AccessResult(path: path, state: Self.state(errno)) }
            if st.st_mode & S_IFMT == S_IFDIR {
                guard let dir = opendir(path) else { return AccessResult(path: path, state: Self.state(errno)) }
                closedir(dir)
            } else {
                let fd = open(path, O_RDONLY)
                guard fd >= 0 else { return AccessResult(path: path, state: Self.state(errno)) }
                close(fd)
            }
            return AccessResult(path: path, state: .readable)
        }
    }
    static func state(_ err: Int32) -> AccessState {
        switch err {
        case EPERM: .needsFullDiskAccess
        case EACCES: .notPermitted
        case ENOENT, ENOTDIR: .missing
        default: .error(err)
        }
    }
}

public struct RealSnapshots: Snapshots {
    let runner: ProcessRunner
    public init(runner: ProcessRunner) { self.runner = runner }
    public func list(volume: String) async throws -> [LocalSnapshot] {
        Self.parse(try await runner.runReadOnly(["/usr/bin/tmutil", "listlocalsnapshots", volume], timeout: 10).stdout)
    }

    /// `tmutil listlocalsnapshots` prints a header and one name per line. Time
    /// Machine names carry a date; any other single-word name is listed as
    /// made by something else; anything else is ignored (the format may change).
    static func parse(_ out: String) -> [LocalSnapshot] {
        var list: [LocalSnapshot] = []
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.timeZone = .current; fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        for raw in out.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.contains(" "), !line.hasSuffix(":") else { continue }
            if let m = line.wholeMatch(of: /com\.apple\.TimeMachine\.(\d{4}-\d{2}-\d{2}-\d{6})\.local/) {
                list.append(LocalSnapshot(name: line, date: fmt.date(from: String(m.1)), creator: .timeMachine))
            } else if line.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil {
                let creator = line.split(separator: ".").prefix(4).joined(separator: ".")
                list.append(LocalSnapshot(name: line, date: nil, creator: .other(creator)))
            }
        }
        return list
    }
}

/// COUPLED to libproc, isolated here: `proc_pidinfo` and `proc_pidfdinfo`
/// are declared in libproc.h but documented there as private and "subject to
/// change". Each of this user's processes is asked for its open files and its
/// working folder; a file inside the target means it is in use. If the calls
/// fail, the answer is `.unknown`, never `.free`. Its one caller is
/// Cleanup.execute (see the note there). Run only for selected items, just
/// before they are removed.
public struct RealInUseProbe: InUseProbe {
    public init() {}

    /// Build services whose running means their tool's folders are in use
    /// (a judgement list, reviewed in the task). Node is left out on purpose:
    /// a node process says nothing about which project it serves.
    static let producers: [String: Set<String>] = [
        "Xcode": ["xcodebuild", "XCBBuildService", "SWBBuildService", "swift-frontend"],
        "SwiftPM": ["swift-build", "swift-frontend"],
        "Simulator": ["Simulator", "CoreSimulatorService"],
    ]

    public func holders(of path: String, tool: String) -> InUseResult {
        let target = (try? PathSafety.realpath(path)) ?? path
        let pids = Self.allPids()
        guard !pids.isEmpty else { return .unknown }
        var holders = Set<Int32>()
        var asked = 0
        for pid in pids where pid > 0 {
            guard let open = Self.openPaths(pid) else { continue }   // not ours to ask (another user, or gone)
            asked += 1
            if open.contains(where: { PathSafety.isWithin(root: target, $0) }) { holders.insert(pid) }
        }
        guard asked > 0 else { return .unknown }
        if let names = Self.producers[tool] { holders.formUnion(pids.filter { names.contains(Self.name($0)) }) }
        let list = holders.sorted()
        return list.isEmpty ? .free : .inUse(pids: list, names: Array(Set(list.map(Self.name))).sorted())
    }

    /// A process's open file paths and working folder; nil when it cannot be asked.
    static func openPaths(_ pid: Int32) -> [String]? {
        var paths: [String] = []
        var vinfo = proc_vnodepathinfo()
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vinfo, Int32(MemoryLayout<proc_vnodepathinfo>.size)) == Int32(MemoryLayout<proc_vnodepathinfo>.size) {
            paths.append(withUnsafeBytes(of: vinfo.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) })
        }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return paths.isEmpty ? nil : paths }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return paths.isEmpty ? nil : paths }
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let n = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
            guard n == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { continue }
            paths.append(withUnsafeBytes(of: info.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) })
        }
        return paths
    }

    static func allPids() -> [Int32] {
        var pids = [Int32](repeating: 0, count: 4096)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return n > 0 ? Array(pids.prefix(Int(n))) : []
    }
    static func name(_ pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : "process \(pid)"
    }
}

/// Before any probe exists (older call sites): always unknown.
public struct UnknownInUseProbe: InUseProbe {
    public init() {}
    public func holders(of path: String, tool: String) -> InUseResult { .unknown }
}

// MARK: - Sandbox fakes (debug and tests only)

/// State the fakes keep inside the sandbox home, so it survives restarts like the real system.
public struct SandboxState: Codable, Sendable {
    public struct Volume: Codable, Sendable { public var capacity: Int64; public var baselineFree: Int64; public var baselineBytes: Int64; public var extraReclaimed: Int64; public var others: [Other]
        /// Space macOS could purge (optional so older sandboxes still decode).
        public var purgeable: Int64? = nil
        /// Freed space macOS has not returned yet (T-014): up to this many of the
        /// bytes removed since the sandbox was built do not show as free.
        public var releaseLag: Int64? = nil }
    public struct Other: Codable, Sendable { public var name: String; public var mount: String; public var total: Int64; public var free: Int64; public var writable: Bool }
    public struct ToolState: Codable, Sendable { public var available: [String]; public var failures: [String: String]; public var dockerBuilderCacheBytes: Int64
        /// T-033: the rest of Docker's report (optional so older sandboxes decode).
        public var docker: DockerUsage? = nil
        /// T-030: what each per-item rule's listing returns, by rule key.
        public var items: [String: [ToolItem]]? = nil
        /// `<tool> --version` answers.
        public var versions: [String: String]? = nil }
    public struct LaunchState: Codable, Sendable { public var items: [StartupItemInfo]
        /// Scripted failure: every change is refused (optional so older sandboxes decode).
        public var failChanges: Bool? = nil }
    public var volume: Volume
    public var tools: ToolState
    public var launchd: LaunchState
    public var excluded: [String]
    public var notifications: [String]
    public var authAllowed: Bool
    /// Scripted probe answers by path ("~/…" or "*" for every path): "eperm",
    /// "eacces" or "missing". Absent means the sandbox's own file system answers.
    /// Optional so sandboxes written before it still decode.
    public var access: [String: String]? = nil
    /// Local snapshots the fake lists (T-011). Nil: none. "fail" in
    /// `snapshotFailure` makes listing fail, as a timeout would.
    public var snapshots: [LocalSnapshot]? = nil
    public var snapshotFailure: String? = nil
    /// Scripted in-use answers by display path ("~/…"): process names, or
    /// ["?"] for "could not tell" (T-039). Absent: free.
    public var inUse: [String: [String]]? = nil
    /// The level of each notification posted (T-062), in order.
    public var notificationLevels: [String]? = nil
    /// Scripted: notifications are switched off for the app (T-009).
    public var notificationsOff: Bool? = nil
}

/// One shared store for all fakes, guarded by a lock and persisted as JSON.
public final class SandboxStore: @unchecked Sendable {
    public let home: String
    private let lock = NSLock()
    private var file: String { (home as NSString).appendingPathComponent(".kosa-sandbox.json") }
    public init(home: String) { self.home = home }
    public func read() throws -> SandboxState {
        lock.lock(); defer { lock.unlock() }
        return try JSONDecoder().decode(SandboxState.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
    }
    public func update<T>(_ body: (inout SandboxState) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        var s = try JSONDecoder().decode(SandboxState.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        let out = try body(&s)
        try JSONEncoder().encode(s).write(to: URL(fileURLWithPath: file))
        return out
    }
    public func write(_ s: SandboxState) throws {
        lock.lock(); defer { lock.unlock() }
        try JSONEncoder().encode(s).write(to: URL(fileURLWithPath: file))
    }
}

public struct FakeVolumes: Volumes {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func primary() async throws -> VolumeInfo {
        let s = try store.read()
        let now = PathSafety.measure(store.home, mode: .apparent).bytes
        let freed = (s.volume.baselineBytes - now) + s.volume.extraReclaimed
        let free = s.volume.baselineFree + freed - min(max(0, s.volume.releaseLag ?? 0), max(0, freed))
        return VolumeInfo(name: "Macintosh HD", mount: "/", total: s.volume.capacity, free: free, writable: true, availableIfPurged: free + (s.volume.purgeable ?? 0))
    }
    public func mounted() async throws -> [VolumeInfo] {
        let s = try store.read()
        return [try await primary()] + s.volume.others.map { VolumeInfo(name: $0.name, mount: $0.mount, total: $0.total, free: $0.free, writable: $0.writable) }
    }
}

public struct FakeTools: Tools {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func available(_ name: String) async -> Bool { (try? store.read().tools.available.contains(name)) ?? false }
    /// Like the real tool, a Docker that is not running cannot report anything.
    public func dockerUsage() async throws -> DockerUsage {
        let s = try store.read()
        if s.tools.failures["docker"] == "daemon_not_running" {
            throw ProcessError(code: .exitNonZero, message: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?", exitCode: 1)
        }
        var u = s.tools.docker ?? DockerUsage(serverVersion: "27.3.1", context: "desktop-linux")
        u.buildCache = s.tools.dockerBuilderCacheBytes
        return u
    }
    public func items(_ ruleKey: String) async throws -> [ToolItem] {
        let s = try store.read()
        if s.tools.failures[ruleKey] == "listing_failed" { throw ProcessError(code: .exitNonZero, message: "the listing failed", exitCode: 1) }
        return s.tools.items?[ruleKey] ?? []
    }
    public func version(_ tool: String) async -> String? { (try? store.read())?.tools.versions?[tool] }
    /// Simulates the tool's effect on the sandbox, or its scripted failure.
    public func run(_ argv: [String], target: String) async throws {
        let s = try store.read()
        let tool = argv[0]
        guard s.tools.available.contains(tool) else { throw ProcessError(code: .notFound, message: "\(tool) is not installed") }
        switch s.tools.failures[tool] {
        case "daemon_not_running": throw ProcessError(code: .exitNonZero, message: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?", exitCode: 1)
        case "timeout": throw ProcessError(code: .timeout, message: "\(tool) did not finish within 120 s")
        case "busy": throw ProcessError(code: .exitNonZero, message: "\(tool): another process holds the lock", exitCode: 1)
        case "frees_nothing": return   // succeeds but keeps everything, as a tool may
        default: break
        }
        if target.hasPrefix("tool://docker") {
            try store.update { s in
                switch target {
                case "tool://docker/builder-cache": s.volume.extraReclaimed += s.tools.dockerBuilderCacheBytes; s.tools.dockerBuilderCacheBytes = 0
                case "tool://docker/images-dangling": s.volume.extraReclaimed += s.tools.docker?.danglingImages ?? 0; s.tools.docker?.danglingImages = 0
                case "tool://docker/images-unused": s.volume.extraReclaimed += s.tools.docker?.unusedImages ?? 0; s.tools.docker?.unusedImages = 0
                case "tool://docker/containers-stopped": s.volume.extraReclaimed += s.tools.docker?.stoppedContainers ?? 0; s.tools.docker?.stoppedContainers = 0
                case "tool://docker/volumes-anonymous": s.volume.extraReclaimed += s.tools.docker?.anonymousVolumes ?? 0; s.tools.docker?.anonymousVolumes = 0
                default: break
                }
            }
        } else if target.hasPrefix("tool://") {
            // A per-item or whole-listing tool command (T-030): the fake removes
            // the named item (or every item) from its listing, freeing its bytes.
            let rest = String(target.dropFirst("tool://".count))
            let tool = String(rest.prefix { $0 != "/" }), item = rest.contains("/") ? String(rest[rest.index(after: rest.firstIndex(of: "/")!)...]) : ""
            try store.update { s in
                guard var items = s.tools.items else { return }
                // tool://<tool>/<rule key> acts on a whole listing; tool://<tool>/<item> on one item.
                for key in items.keys where Self.ruleTool[key] == tool {
                    let all = key == item
                    let gone = items[key]!.filter { all || $0.name == item }
                    s.volume.extraReclaimed += gone.compactMap(\.bytes).reduce(0, +)
                    // Items kept in a folder: the tool empties it, as the real one would.
                    for p in gone.compactMap(\.path) where PathSafety.isWithin(root: store.home, p) {
                        for name in (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? [] { try? FileManager.default.removeItem(atPath: (p as NSString).appendingPathComponent(name)) }
                    }
                    items[key]!.removeAll { all || $0.name == item }
                }
                s.tools.items = items
            }
        } else {
            for name in try FileManager.default.contentsOfDirectory(atPath: target).sorted() {
                try FileManager.default.removeItem(atPath: (target as NSString).appendingPathComponent(name))
            }
        }
    }
}

extension FakeTools {
    /// Which tool owns each per-item rule's listing (sandbox bookkeeping only).
    static let ruleTool: [String: String] = [
        "xcode.simulators-unavailable": "xcrun", "xcode.simulator-runtime": "xcrun", "hf.repo": "hf", "hf.cache-prune": "hf", "ollama.model": "ollama", "android.avd": "avdmanager",
        "conda.cache": "conda", "nuget.http-cache": "dotnet", "nuget.temp": "dotnet", "nuget.global-packages": "dotnet", "yarn.berry-mirror": "yarn",
    ]
}

public struct FakeLaunchd: Launchd {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func list() async throws -> [StartupItemInfo] { try store.read().launchd.items }
    public func setDisabled(_ label: String, _ disabled: Bool) async throws -> [String] {
        try store.update { s in
            if s.launchd.failChanges == true { throw ProcessError(code: .exitNonZero, message: "Operation not permitted") }
            guard let i = s.launchd.items.firstIndex(where: { $0.label == label }) else { throw ProcessError(code: .exitNonZero, message: "No service named \(label)") }
            s.launchd.items[i].disabled = disabled; s.launchd.items[i].loaded = !disabled
        }
        return ["/bin/launchctl", disabled ? "disable" : "enable", "gui/501/\(label)"]
    }
    public func isDisabled(_ label: String) async throws -> Bool { try store.read().launchd.items.contains { $0.label == label && $0.disabled } }
}

public struct FakeBackups: Backups {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func setExcluded(_ path: String, _ excluded: Bool) async throws -> [String] {
        try store.update { s in s.excluded.removeAll { $0 == path }; if excluded { s.excluded.append(path) } }
        return ["/usr/bin/tmutil", excluded ? "addexclusion" : "removeexclusion", path]
    }
    public func isExcluded(_ path: String) async throws -> Bool { try store.read().excluded.contains(path) }
}

public struct FakeNotifier: Notifier {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func post(_ n: KosaNotification) async throws {
        if try store.read().notificationsOff == true { throw Monitor.notificationsOff }
        try store.update { $0.notifications.append("\(n.title): \(n.body)"); $0.notificationLevels = ($0.notificationLevels ?? []) + [n.level.rawValue] }
    }
}

public struct FakeAccessProbe: AccessProbe {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func probe(_ paths: [String]) -> [AccessResult] {
        let scripted = (try? store.read().access) ?? [:]
        return paths.map { path in
            let key = PathSafety.display(path, home: store.home)
            switch scripted[key] ?? scripted["*"] {
            case "eperm": return AccessResult(path: path, state: .needsFullDiskAccess)
            case "eacces": return AccessResult(path: path, state: .notPermitted)
            case "missing": return AccessResult(path: path, state: .missing)
            default: return RealAccessProbe().probe([path])[0]
            }
        }
    }
}

public struct FakeSnapshots: Snapshots {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func list(volume: String) async throws -> [LocalSnapshot] {
        let s = try store.read()
        if s.snapshotFailure != nil { throw ProcessError(code: .timeout, message: "tmutil did not finish within 10 s") }
        return s.snapshots ?? []
    }
}

public struct FakeInUseProbe: InUseProbe {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func holders(of path: String, tool: String) -> InUseResult {
        guard let names = (try? store.read())?.inUse?[PathSafety.display(path, home: store.home)] else { return .free }
        return names == ["?"] ? .unknown : .inUse(pids: names.indices.map { Int32(1000 + $0) }, names: names)
    }
}

public struct FakeAuthenticator: Authenticator {
    let store: SandboxStore
    public init(store: SandboxStore) { self.store = store }
    public func confirm(reason: String) async throws {
        guard try store.read().authAllowed else { throw KosaError("auth_cancelled", "Cleanup was not started because your identity was not confirmed.") }
    }
}
