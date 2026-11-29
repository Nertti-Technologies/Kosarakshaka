import Foundation

/// Where the used space on the startup disk goes (T-012): an honest account
/// that says what Kośarakṣaka measured, what it could not see, and what is
/// left over. Pure: every input is passed in.
public enum Reconcile {
    public struct Bucket: Sendable, Equatable, Identifiable {
        public enum Kind: String, Sendable, CaseIterable { case locations, measured, holding, snapshots, purgeable, notScanned = "not_scanned", unexplained }
        public var id: String { kind.rawValue }
        public let kind: Kind
        /// Bytes, when known. For `locations` the upper bound; `low` holds the certain part.
        public let bytes: Int64?
        public let low: Int64?
        /// A count (snapshots, locations not scanned), when that is the honest figure.
        public let count: Int?
        public let note: String?
        public let isEstimate: Bool
        init(_ kind: Kind, bytes: Int64?, low: Int64? = nil, count: Int? = nil, note: String? = nil, estimate: Bool = false) {
            self.kind = kind; self.bytes = bytes; self.low = low; self.count = count; self.note = note; self.isEstimate = estimate
        }
    }

    /// What a folder walk found (D-6 b).
    public struct WalkEntry: Sendable, Equatable {
        public let display: String, bytes: Int64, files: Int, dataless: Int, denied: Int, truncated: Bool
        public init(display: String, bytes: Int64, files: Int = 0, dataless: Int = 0, denied: Int = 0, truncated: Bool = false) {
            self.display = display; self.bytes = bytes; self.files = files; self.dataless = dataless; self.denied = denied; self.truncated = truncated
        }
    }

    /// Kośarakṣaka's own locations from a scan's targets: the certain and the
    /// upper figure (targets are already de-duplicated by the scan).
    public static func accounted(_ targets: [Target]) -> (low: Int64, high: Int64) {
        targets.reduce((Int64(0), Int64(0))) { ($0.0 + $1.certainBytes, $0.1 + $1.sizeBytes) }
    }

    public static func buckets(volume: VolumeInfo, accounted: (low: Int64, high: Int64), coverage: [Coverage],
                               snapshots: [LocalSnapshot]?, walk: [WalkEntry]?, held: Int64? = nil) -> [Bucket] {
        let used = max(0, volume.total - volume.free)
        var out: [Bucket] = []
        out.append(Bucket(.locations, bytes: accounted.high, low: accounted.low,
                          note: walk == nil ? nil : "Included in the measured folders below."))
        let walked = walk.map { $0.reduce(Int64(0)) { $0 + $1.bytes } }
        if let walk, let walked {
            let partial = walk.contains { $0.truncated || $0.denied > 0 }
            out.append(Bucket(.measured, bytes: walked, count: walk.count,
                              note: partial ? "Some folders could not be read completely, so this is low." : nil))
        }
        // T-040: the holding area keeps what was held until the owner purges it.
        if let held, held > 0 {
            out.append(Bucket(.holding, bytes: held, note: walk == nil ? "Not freed until you purge it in History." : "Included in the measured folders above."))
        }
        let snapBytes = snapshots?.compactMap(\.bytes).reduce(0, +)
        let allSized = snapshots.map { $0.allSatisfy { $0.bytes != nil } } ?? false
        out.append(Bucket(.snapshots, bytes: snapshots == nil ? nil : (allSized ? snapBytes : nil), count: snapshots?.count,
                          note: snapshots == nil ? "Could not be listed." : (snapshots!.isEmpty ? nil : (allSized ? nil : "macOS does not report their size."))))
        let purgeable = volume.availableIfPurged.map { max(0, $0 - volume.free) }
        out.append(Bucket(.purgeable, bytes: purgeable, note: purgeable == nil ? "macOS did not report it." : nil, estimate: true))
        let gaps = coverage.filter(\.isGap)
        out.append(Bucket(.notScanned, bytes: nil, count: gaps.count, note: gaps.isEmpty ? nil : "Their size is unknown."))
        // What is left: used space nothing above explains. Unknowns are not
        // subtracted (they are unknown), so they stay inside this figure.
        let explained = (walked ?? (accounted.high + (held ?? 0))) + (allSized ? (snapBytes ?? 0) : 0) + (purgeable ?? 0)
        let rest = used - explained
        out.append(Bucket(.unexplained, bytes: max(0, rest),
                          note: rest < 0 ? "The figures above overlap (shared or cloned files are counted in more than one place)." : nil))
        return out
    }
}
