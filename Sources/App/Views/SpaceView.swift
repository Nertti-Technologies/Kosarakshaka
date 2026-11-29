import SwiftUI
import KosaCore

/// Space: where the used space on the startup disk goes (T-012). Every figure
/// says whether it was measured, estimated or not known; nothing here can be
/// selected for removal.
struct SpaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @State private var confirmingWalk = false
    @State private var showingFinder = false

    var body: some View {
        let walking = model.walk?.status == "running"
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom) {
                SectionHeading(title: "Space", subtitle: "Where the used space goes: what Kośarakṣaka measured, what it could not see, and what is left over.")
                Spacer()
                Button("Why doesn't this match Finder?") { showingFinder = true }
                    .buttonStyle(.glass).accessibilityIdentifier("finder-mismatch")
            }
            if let v = model.primary {
                Text("\(Bytes.format(v.total - v.free)) used of \(Bytes.format(v.total)) on \(v.name).")
                    .foregroundStyle(.secondary).accessibilityIdentifier("space-used")
            }
            if let buckets = model.spaceBuckets {
                Form {
                    SwiftUI.Section {
                        ForEach(buckets) { BucketRow(bucket: $0) }
                    } footer: {
                        Text(model.scan == nil ? "Scan on the Watershed to measure Kośarakṣaka's locations." : "Figures marked as estimates come from macOS and may change on their own.")
                    }
                    if let entries = model.walkEntries, !entries.isEmpty {
                        SwiftUI.Section("Measured folders") {
                            ForEach(entries.prefix(15), id: \.display) { e in
                                LabeledContent {
                                    Text(Bytes.format(e.bytes)).monospacedDigit()
                                } label: {
                                    Label {
                                        Text(e.display).lineLimit(1).truncationMode(.middle)
                                        if e.truncated || e.denied > 0 { Text("partly read, so this is low").font(.caption).foregroundStyle(.secondary) }
                                    } icon: { Image(systemName: "folder").foregroundStyle(.secondary) }
                                }
                            }
                            if model.services?.config.mode == .real {
                                LabeledContent("macOS", value: "sealed system volume, not measured").foregroundStyle(.secondary)
                            }
                        }
                    }
                    SwiftUI.Section {
                        HStack {
                            if walking {
                                LoadingIndicator()
                                Text(model.walk?.progress ?? "Measuring…").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("Stop") { model.cancelMeasureFolders() }.accessibilityIdentifier("walk-stop")
                            } else {
                                Text(model.walkEntries == nil ? "Measure the folders in your home folder to explain more of the used space." : "Measured \(formatInstant(model.walk?.finishedAt, tz: TimeZone.current.identifier)).")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Measure Folders…") { confirmingWalk = true }.accessibilityIdentifier("walk-start")
                            }
                        }
                        .motion(.standard, value: walking)
                    } header: {
                        Text("Folders")
                    } footer: {
                        Text("Only sizes are read. Nothing measured here can be removed by Kośarakṣaka.")
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            } else {
                LoadingIndicator()
            }
        }
        .padding(.horizontal, 40).padding(.top, 84).padding(.bottom, 24)
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("Measure the folders in your home folder?", isPresented: $confirmingWalk) {
            Button("Measure Folders") { model.measureFolders() }
        } message: {
            Text("Kośarakṣaka reads the size of every folder in your home folder\(model.isSandbox ? "" : ", Applications and Library"). It reads no file contents and changes nothing. It can take several minutes, and you can stop it at any time.")
        }
        .sheet(isPresented: $showingFinder) { FinderMismatchSheet() }
    }
}

private struct BucketRow: View {
    @Environment(AppModel.self) private var model
    let bucket: Reconcile.Bucket

    var body: some View {
        HStack(spacing: 8) {
            // The figure reads as one line of text; the Disk Utility button stays
            // its own control beside it.
            LabeledContent {
                Text(value).monospacedDigit().foregroundStyle(bucket.bytes == nil && bucket.count == nil ? .secondary : .primary)
            } label: {
                Label {
                    Text(title)
                    if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                } icon: { Image(systemName: symbol).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("bucket-\(bucket.kind.rawValue)")
            if bucket.kind == .snapshots, (bucket.count ?? 0) > 0 {
                Button("Open Disk Utility") { model.openDiskUtility() }.buttonStyle(.borderless)
                    .help("Local snapshots are backups. Kośarakṣaka lists them; Disk Utility manages them.")
            }
        }
    }

    /// The bucket's note, unless the value already says it ("size unknown").
    var note: String? {
        switch bucket.kind {
        case .notScanned: nil
        case .snapshots: bucket.count == nil ? bucket.note : nil
        default: bucket.note
        }
    }

    var title: String {
        switch bucket.kind {
        case .locations: "Kośarakṣaka's locations"
        case .measured: "Measured folders"
        case .holding: "Holding area"
        case .snapshots: "Local snapshots"
        case .purgeable: "Purgeable (estimate)"
        case .notScanned: "Not scanned"
        case .unexplained: "Everything else"
        }
    }

    var symbol: String {
        switch bucket.kind {
        case .locations: "drop"
        case .measured: "folder"
        case .holding: "tray.and.arrow.down"
        case .snapshots: "clock.arrow.circlepath"
        case .purgeable: "arrow.down.circle.dotted"
        case .notScanned: "eye.slash"
        case .unexplained: "questionmark.circle"
        }
    }

    var value: String {
        switch bucket.kind {
        case .locations:
            if let low = bucket.low, let high = bucket.bytes, low < high { return "\(Bytes.format(low)) – \(Bytes.format(high))" }
            return Bytes.format(bucket.bytes)
        case .snapshots:
            guard let n = bucket.count else { return "unknown" }
            if n == 0 { return "none" }
            return "\(n)" + (bucket.bytes.map { " · \(Bytes.format($0))" } ?? " · size not reported")
        case .notScanned:
            let n = bucket.count ?? 0
            return n == 0 ? "none" : "\(n) location\(n == 1 ? "" : "s") · size unknown"
        default:
            return bucket.bytes.map(Bytes.format) ?? "unknown"
        }
    }
}

/// T-013: the four usual reasons Finder and Kośarakṣaka disagree, with this
/// Mac's figures. One sentence per cause in Plain.
enum FinderMismatch {
    struct Row: Equatable { let title: String; let value: String; let text: String }

    static func rows(level: ExplanationLevel, purgeable: Int64?, snapshots: Int?, cloneShared: Int64?, residual: Int64?) -> [Row] {
        func v(_ n: Int64?) -> String { n.map { $0 > 0 ? Bytes.format($0) : "none found" } ?? "unknown" }
        let plain = level == .plain, raw = level == .raw
        return [
            Row(title: "Purgeable space", value: v(purgeable),
                text: plain ? "Finder counts space macOS can clear on its own as available; Kośarakṣaka shows only what is free now."
                    : "Finder's “Available” includes purgeable space (caches and local snapshots macOS removes when space is needed). Kośarakṣaka's headline is space free now\(raw ? " (volumeAvailableCapacity, not volumeAvailableCapacityForImportantUsage)" : "")."),
            Row(title: "Local snapshots", value: snapshots.map { $0 == 0 ? "none found" : "\($0)" } ?? "unknown",
                text: plain ? "Snapshots keep deleted files' space in use until macOS removes them."
                    : "A local snapshot holds the blocks of files deleted after it was taken, so removing files may not free space until the snapshot goes. Disk Utility lists them\(raw ? " (tmutil listlocalsnapshots /)" : "")."),
            Row(title: "Shared copies (clones)", value: v(cloneShared),
                text: plain ? "Copies that share their space are counted in full by each folder, but freed only once."
                    : "APFS clones share blocks with their original. Each folder reports the full size, but removing one frees only the part it does not share\(raw ? " (clone_shared_bytes in the last scan)" : "")."),
            Row(title: "System Data and the rest", value: v(residual),
                text: plain ? "Space no tool can attribute is shown as left over, not guessed."
                    : "Storage settings shows what it cannot attribute as System Data. Kośarakṣaka shows the same remainder as “Everything else” instead of guessing what it is."),
        ]
    }
}

private struct FinderMismatchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let buckets = model.spaceBuckets ?? []
        let byKind = Dictionary(uniqueKeysWithValues: buckets.map { ($0.kind, $0) })
        let clones = model.targets.compactMap(\.cloneSharedBytes).reduce(0, +)
        let rows = FinderMismatch.rows(level: model.settings.explanationLevel, purgeable: byKind[.purgeable]?.bytes, snapshots: byKind[.snapshots]?.count,
                                       cloneShared: model.scan == nil ? nil : clones, residual: byKind[.unexplained]?.bytes)
        VStack(alignment: .leading, spacing: 16) {
            Label("Why doesn't this match Finder?", systemImage: "questionmark.circle").font(.title3.weight(.semibold))
            Form {
                ForEach(rows, id: \.title) { r in
                    LabeledContent {
                        Text(r.value).monospacedDigit()
                    } label: {
                        Text(r.title)
                        Text(r.text).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("finder-row")
                }
            }
            .formStyle(.grouped).scrollDisabled(true)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("finder-done") }
        }
        .padding(24).frame(width: 600)
        .preferredColorScheme(.dark)
    }
}
