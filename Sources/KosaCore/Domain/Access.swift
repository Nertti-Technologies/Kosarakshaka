import Foundation

/// Whether Kośarakṣaka can read what it scans. macOS offers no API that says
/// "Full Disk Access is granted", and the system privacy database cannot be
/// read on macOS 27 even when it is. So the question is answered for the
/// locations the scan actually reads: opened once each, closed, nothing read.
public enum AccessStatus: Sendable, Equatable {
    /// Every location that exists can be opened.
    case granted
    /// These locations exist and macOS's privacy control refuses them.
    case notGranted(locations: [String])
    /// None of the locations exists yet, so there is nothing to ask about.
    case unknown

    public var needsFullDiskAccess: Bool { if case .notGranted = self { true } else { false } }
}

public enum Access {
    /// Folders that belong to another app (`~/Library/Containers`, `~/Library/Group
    /// Containers`). Opening one can make macOS ask the owner whether Kośarakṣaka
    /// may "access data from other apps", so the background check leaves them
    /// to the scan, which reports a refusal on the item itself.
    static let otherAppsData = ["~/Library/Containers", "~/Library/Group Containers"]

    /// The single definition of what Kośarakṣaka needs to read: the root of
    /// every active rule (tool rules and per-project templates have no fixed
    /// root) and the owner's project folders.
    /// COUPLING: Scanner reads exactly these roots (Scanner.run resolves each
    /// rule's rootTemplate and walks projectRoots). If the scanner starts
    /// reading somewhere new, add it here, or the access check will say
    /// "granted" for a location the scan is refused.
    public static func locations(rules: [SafetyRule], projectRoots: [String], home: String) -> [String] {
        let skip = otherAppsData.map { PathSafety.expandHome($0, home: home) }
        var out: [String] = []
        for template in rules.map(\.rootTemplate) + projectRoots where !template.hasPrefix("tool:") && !template.hasPrefix("project:") && !template.isEmpty {
            let path = PathSafety.expandHome(template, home: home)
            if skip.contains(where: { PathSafety.isWithin(root: $0, path) }) || out.contains(path) { continue }
            out.append(path)
        }
        return out
    }

    /// EPERM anywhere means Full Disk Access is missing; EACCES is ordinary
    /// permissions and does not count. Missing locations do not count either way.
    public static func evaluate(_ results: [AccessResult]) -> AccessStatus {
        let refused = results.filter { $0.state == .needsFullDiskAccess }.map(\.path)
        if !refused.isEmpty { return .notGranted(locations: refused) }
        return results.contains { $0.state != .missing } ? .granted : .unknown
    }

    /// Probes and evaluates in one step, for callers that only want the status.
    public static func check(_ s: Services, projectRoots: [String]) -> (status: AccessStatus, results: [AccessResult]) {
        let rules = (try? Rules.active(s.db)) ?? Rules.v1
        let results = s.access.probe(locations(rules: rules, projectRoots: projectRoots, home: s.config.home))
        return (evaluate(results), results)
    }
}
