import Foundation
import Darwin

/// The boot disk is a sealed System volume and a Data volume joined by
/// firmlinks: /Users on the System side is /System/Volumes/Data/Users on the
/// Data side. The list changes between macOS releases (26.4 added /pkg), so it
/// is read from the system's own file rather than hard-coded.
public struct VolumeTopology: Sendable {
    public struct Firmlink: Sendable, Equatable { public let path: String; public let dataRelative: String }
    /// Where the Data volume is mounted.
    public static let dataVolumeMount = "/System/Volumes/Data"
    public let firmlinks: [Firmlink]

    /// Reads /usr/share/firmlinks (format checked on macOS 27: "/path<TAB>path
    /// relative to the Data volume", one per line). A missing file gives none.
    public init(file: String = "/usr/share/firmlinks") {
        self.init(parsing: (try? String(contentsOfFile: file, encoding: .utf8)) ?? "")
    }

    /// Unknown or malformed lines are skipped, not fatal.
    public init(parsing text: String) {
        firmlinks = text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: true)
            guard parts.count == 2, parts[0].hasPrefix("/"), !parts[1].hasPrefix("/") else { return nil }
            return Firmlink(path: String(parts[0]), dataRelative: String(parts[1]))
        }
    }

    /// The firmlink a path goes through, if any.
    public func firmlink(for path: String) -> Firmlink? {
        firmlinks.filter { PathSafety.isWithin(root: $0.path, path) }.max { $0.path.count < $1.path.count }
    }
    public func isFirmlinked(_ path: String) -> Bool { firmlink(for: path) != nil }

    /// The same place seen from the Data volume: /Users/x → /System/Volumes/Data/Users/x.
    public func dataVolumeTwin(_ path: String) -> String? {
        guard let f = firmlink(for: path) else { return nil }
        let rest = String(path.dropFirst(f.path.count))
        return (Self.dataVolumeMount as NSString).appendingPathComponent(f.dataRelative) + rest
    }

    /// Identifies a file or folder independently of the path used to reach it.
    /// Measured on macOS 27 (2026-10-11): the sealed System volume and the Data
    /// volume report the same st_dev and the same volumeIdentifier, so this
    /// identity is unique within the Data volume (where every target lives) but
    /// cannot tell the System side from the Data side. Use firmlink(for:) for that.
    public struct Identity: Hashable, Sendable { public let device: Int32; public let inode: UInt64 }

    /// The (volume, inode) of a path, without following a final link.
    public static func identity(_ path: String) -> Identity? {
        guard let st = try? PathSafety.lstat(path) else { return nil }
        return Identity(device: st.dev, inode: st.ino)
    }

    public static func sameVolume(_ a: String, _ b: String) -> Bool {
        guard let x = identity(a), let y = identity(b) else { return false }
        return x.device == y.device
    }
}
