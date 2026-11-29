import Foundation
import Darwin

/// Path safety. Business rule 1: only allow-listed locations are scanned; every
/// target resolves to an absolute canonical path; symlinks and descendants
/// that escape their allowed root are rejected. The scanner and the cleanup
/// runner decide whether a path may be touched only through these functions.
public enum PathSafety {
    /// Raw values are stored (cleanup_run_items.skip_reason): add, never rename.
    /// permissionDenied is EACCES (permission bits); needsFullDiskAccess is EPERM
    /// (macOS's privacy control, which Full Disk Access lifts).
    public enum Failure: String, Sendable { case missing, permissionDenied = "permission_denied", needsFullDiskAccess = "needs_full_disk_access", cloudStorage = "cloud_storage", symlinkLoop = "symlink_loop", ioError = "io_error", rootOutsideHome = "root_outside_home", becameSymlink = "became_symlink", pathChanged = "path_changed", outsideRoot = "outside_root" }

    static func failure(_ err: Int32) -> Failure {
        switch err {
        case ENOENT, ENOTDIR: .missing
        case EACCES: .permissionDenied
        case EPERM: .needsFullDiskAccess
        case ELOOP: .symlinkLoop
        default: .ioError
        }
    }

    public static func expandHome(_ template: String, home: String) -> String {
        if template == "~" { return home }
        if template.hasPrefix("~/") { return (home as NSString).appendingPathComponent(String(template.dropFirst(2))) }
        return URL(fileURLWithPath: template).standardizedFileURL.path
    }

    /// Component-wise containment: "/a/bc" is not inside "/a/b". Equal paths are inside.
    public static func isWithin(root: String, _ candidate: String) -> Bool {
        let r = URL(fileURLWithPath: root).standardizedFileURL.pathComponents
        let c = URL(fileURLWithPath: candidate).standardizedFileURL.pathComponents
        return c.count >= r.count && Array(c.prefix(r.count)) == r
    }

    public static func display(_ abs: String, home: String) -> String {
        for h in [home, (try? realpath(home)) ?? home] where isWithin(root: h, abs) {
            let rest = String(abs.dropFirst(h.count))
            return "~" + rest
        }
        return abs
    }

    /// realpath(3): resolves every symlink in the path. Throws the errno.
    public static func realpath(_ path: String) throws(PathError) -> String {
        guard let r = Darwin.realpath(path, nil) else { throw PathError(failure: failure(errno)) }
        defer { free(r) }
        return String(cString: r)
    }

    public struct PathError: Error, Sendable { public let failure: Failure }

    public struct Stat: Sendable {
        public let isDir: Bool, isFile: Bool, isSymlink: Bool
        public let size: Int64, blocks: Int64, mtime: Double
        /// st_flags, st_dev, st_ino, st_nlink (dataless detection; hard links, T-004).
        public var flags: UInt32 = 0, dev: Int32 = 0, ino: UInt64 = 0, nlink: UInt16 = 1
        /// Kept only in iCloud or another File Provider: reading it downloads it,
        /// and deleting it deletes it from the cloud (SF_DATALESS, sys/stat.h).
        public var isDataless: Bool { flags & UInt32(SF_DATALESS) != 0 }
    }

    /// Where iCloud Drive and File Provider apps keep their files. Nothing inside
    /// is scanned as a project folder or removed.
    public static let fileProviderRoots = ["~/Library/Mobile Documents", "~/Library/CloudStorage"]

    /// True for a path inside a File Provider root of any home (compared by
    /// components, so it holds for the canonical path of a target too).
    public static func isInsideFileProvider(_ path: String) -> Bool {
        let c = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        for marker in [["Library", "Mobile Documents"], ["Library", "CloudStorage"]] where c.count > marker.count {
            for i in 0...(c.count - marker.count) where Array(c[i..<(i + marker.count)]) == marker { return true }
        }
        return false
    }

    /// lstat(2): never follows a link.
    public static func lstat(_ path: String) throws(PathError) -> Stat {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0 else { throw PathError(failure: failure(errno)) }
        let mode = st.st_mode & S_IFMT
        return Stat(isDir: mode == S_IFDIR, isFile: mode == S_IFREG, isSymlink: mode == S_IFLNK, size: Int64(st.st_size), blocks: Int64(st.st_blocks),
                    mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9,
                    flags: st.st_flags, dev: st.st_dev, ino: st.st_ino, nlink: st.st_nlink)
    }

    public struct Root: Sendable { public let declared: String; public let real: String; public let isDir: Bool }

    /// Resolves a rule root. A root that is itself a link is followed only if it stays inside home.
    public static func resolveRoot(_ template: String, home: String) -> Result<Root, PathError> {
        let declared = expandHome(template, home: home)
        do {
            let real = try realpath(declared)
            let realHome = try realpath(home)
            guard isWithin(root: realHome, real) else { return .failure(PathError(failure: .rootOutsideHome)) }
            return .success(Root(declared: declared, real: real, isDir: try lstat(real).isDir))
        } catch { return .failure(error) }
    }

    public enum Entry: Sendable { case dir(Stat), file(Stat), symlink(escapes: Bool, destination: String?), other }

    /// Inspects a directory entry without following it.
    public static func inspect(_ path: String, allowedRoot: String) throws(PathError) -> Entry {
        let st = try lstat(path)
        if st.isSymlink {
            var dest: String? = nil
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                dest = target.hasPrefix("/") ? target : ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
            }
            let real = try? realpath(path)
            let escapes = real == nil || !isWithin(root: allowedRoot, real!)
            return .symlink(escapes: escapes, destination: real ?? dest)
        }
        if st.isDir { return .dir(st) }
        if st.isFile { return .file(st) }
        return .other
    }

    /// Re-validates a target immediately before it is acted on.
    public static func revalidate(_ canonical: String, allowedRoot: String) -> Result<Bool, PathError> {
        do {
            if isInsideFileProvider(canonical) { return .failure(PathError(failure: .cloudStorage)) }
            let st = try lstat(canonical)
            if st.isSymlink { return .failure(PathError(failure: .becameSymlink)) }
            let real = try realpath(canonical)
            guard real == canonical else { return .failure(PathError(failure: .pathChanged)) }
            guard isWithin(root: try realpath(allowedRoot), real) else { return .failure(PathError(failure: .outsideRoot)) }
            return .success(st.isDir)
        } catch { return .failure(error) }
    }

    public enum SizeMode: String, Sendable { case allocated, apparent }

    /// denied counts every folder that could not be listed; deniedFDA is the part
    /// of it refused by macOS's privacy control (EPERM) rather than permissions.
    public struct Measurement: Sendable { public var bytes: Int64 = 0; public var files = 0; public var newest: Double = 0; public var truncated = false; public var denied = 0; public var deniedFDA = 0
        /// Files kept only in the cloud: counted here, never in bytes or files.
        public var datalessFiles = 0
        /// Bytes of files with more than one hard link (counted once each).
        public var hardlinkBytes: Int64 = 0
        /// Bytes a removal certainly frees: a file with several hard links counts
        /// only if all of them are inside this tree.
        public var lowBytes: Int64 = 0
        /// Bytes not shared with any APFS clone; nil when not measured.
        public var privateBytes: Int64? = nil }

    /// Remembers which (volume, inode) pairs a scan has already counted, so a
    /// file reached twice (hard links, or two rules) is counted once. Not
    /// thread-safe: one ledger per scan, used by one task.
    public final class InodeLedger: @unchecked Sendable {
        private var seen = Set<VolumeTopology.Identity>()
        public init() {}
        /// True the first time an identity is offered.
        public func claim(_ id: VolumeTopology.Identity) -> Bool { seen.insert(id).inserted }
    }

    /// Unshared bytes of one file (APFS: ATTR_CMNEXT_PRIVATESIZE, checked on
    /// macOS 27 with clonefile: a fresh clone and its original are both 0).
    /// nil when the file system does not report it.
    public static func privateSize(_ path: String) -> Int64? {
        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        al.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buf = [UInt8](repeating: 0, count: 64)
        let r = buf.withUnsafeMutableBytes { getattrlist(path, &al, $0.baseAddress, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) }
        guard r == 0 else { return nil }
        return buf.withUnsafeBytes { p -> Int64? in
            let returned = p.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            return p.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int64.self)
        }
    }

    /// Measures a tree with lstat. Links are counted as themselves, never followed.
    /// `stat` is a seam for tests (dataless flags cannot be made on demand).
    /// `ledger`: shared across a scan so a file is counted once however it is
    /// reached. COUPLING (no visible seam): with a ledger, a target's size
    /// depends on which targets were measured before it; Scanner.run fixes that
    /// order (rules by key, entries sorted) so results are repeatable.
    /// `privateSize`: when given, clone-shared bytes are measured too (slower:
    /// one extra call per file), so only rules marked cloneAware pass it.
    public static func measure(_ path: String, mode: SizeMode, entryCap: Int = 2_000_000, cancelled: () -> Bool = { false },
                               stat: (String) -> Stat? = { try? PathSafety.lstat($0) },
                               ledger: InodeLedger? = nil, privateSize: ((String) -> Int64?)? = nil) -> Measurement {
        var m = Measurement()
        let sizeOf: (Stat) -> Int64 = { mode == .apparent ? $0.size : $0.blocks * 512 }
        var linksSeen: [VolumeTopology.Identity: (seen: Int, nlink: Int, bytes: Int64)] = [:]
        var priv: Int64? = privateSize == nil ? nil : 0
        // Adds one regular file; returns false if it was already counted.
        func count(_ p: String, _ st: Stat) {
            let id = VolumeTopology.Identity(device: st.dev, inode: st.ino)
            if st.nlink > 1 {
                var e = linksSeen[id] ?? (0, Int(st.nlink), sizeOf(st)); e.seen += 1; linksSeen[id] = e
                if e.seen > 1 { return }   // another link to a file already counted here
            }
            if let ledger, !ledger.claim(id) { return }   // counted by an earlier target in this scan
            m.bytes += sizeOf(st); m.files += 1
            if st.nlink > 1 { m.hardlinkBytes += sizeOf(st) }
            if let privateSize, priv != nil { if let v = privateSize(p) { priv! += min(v, sizeOf(st)) } else { priv = nil } }
        }
        func finish() -> Measurement {
            let outside = linksSeen.values.filter { $0.seen < $0.nlink }.reduce(Int64(0)) { $0 + $1.bytes }
            m.lowBytes = max(0, m.bytes - outside)
            m.privateBytes = priv
            return m
        }
        guard let root = stat(path) else { return m }
        if !root.isDir {
            if root.isDataless { m.datalessFiles = 1; return m }
            m.newest = root.mtime
            count(path, root)
            return finish()
        }
        var stack = [path], entries = 0
        let fm = FileManager.default
        outer: while let dir = stack.popLast() {
            if cancelled() { m.truncated = true; break }
            let names: [String]
            do { names = try fm.contentsOfDirectory(atPath: dir) } catch {
                // Foundation folds EPERM and EACCES into one error code, so the
                // POSIX cause is read with one more open (only on failure).
                let posix = Self.listingErrno(dir)
                if posix == EPERM { m.denied += 1; m.deniedFDA += 1 } else if posix == EACCES || (error as NSError).code == NSFileReadNoPermissionError { m.denied += 1 }
                continue
            }
            for name in names {
                entries += 1
                if entries > entryCap { m.truncated = true; break outer }
                let p = (dir as NSString).appendingPathComponent(name)
                guard let st = stat(p) else { continue }
                if st.isDataless { m.datalessFiles += 1; continue }
                m.newest = max(m.newest, st.mtime)
                if st.isDir { stack.append(p) } else { count(p, st) }
            }
        }
        return finish()
    }

    /// The errno of listing a folder (0 when it can be opened). Nothing is read.
    public static func listingErrno(_ dir: String) -> Int32 {
        guard let d = opendir(dir) else { return errno }
        closedir(d); return 0
    }
}
