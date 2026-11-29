import SwiftUI
import TipKit
import KosaCore

/// History: every cleanup and worktree removal, newest first, with the space
/// measured afterwards. Each run opens to show its items.
struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @State private var expanded: Set<String> = []
    @State private var comparing = false

    var body: some View {
        let verified = model.history.compactMap(\.verifiedBytes).reduce(0, +)

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom) {
                SectionHeading(title: "History", subtitle: "Every cleanup, with the space measured afterwards. Records are kept until you delete them.")
                Spacer()
                if model.scanHistory.filter({ ["succeeded", "archived"].contains($0.status) }).count >= 2 {
                    Button("Compare Scans…") { comparing = true }.buttonStyle(.glass).accessibilityIdentifier("compare-scans")
                        .popoverTip(CompareTip(), arrowEdge: .top)
                }
            }
            if !model.history.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Bytes.format(verified)).font(.title.weight(.semibold)).rollingBytes(verified)
                        .motion(.standard, value: verified)
                    Text("recovered in \(model.history.count) run\(model.history.count == 1 ? "" : "s"), measured on disk").foregroundStyle(.secondary)
                }
            }

            if !model.held.isEmpty { HoldingSummary() }

            if model.history.isEmpty {
                ContentUnavailableView("No cleanups yet", systemImage: "clock", description: Text("Runs appear here after you confirm a cleanup."))
                    .transition(motion.transition(.fade))
            } else {
                Form {
                    SwiftUI.Section {
                        ForEach(model.history) { run in
                            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(run.id) }, set: { on in
                                // Through the seam, so rows below slide rather than jump (instant under the test policy).
                                motion.animate(.standard) { if on { expanded.insert(run.id) } else { expanded.remove(run.id) } }
                            })) {
                                details(run)
                            } label: {
                                summary(run)
                            }
                            // A grouped-form disclosure reports no press action to
                            // accessibility on macOS 27 (the audit's "Action is
                            // missing"), so VoiceOver could not open it: give it one.
                            .accessibilityAction {
                                motion.animate(.standard) { if expanded.contains(run.id) { expanded.remove(run.id) } else { expanded.insert(run.id) } }
                            }
                            .accessibilityIdentifier("history-\(run.id)")
                        }
                    } footer: {
                        if model.scanHistory.contains(where: { $0.status == "archived" }) {
                            Text("Archived scans are kept for 90 days.")
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
        }
        .motion(.standard, value: model.history.isEmpty)
        .padding(.horizontal, 40).padding(.top, 84).padding(.bottom, 24)
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $comparing) { CompareScansSheet() }
    }

    private func summary(_ run: CleanupRun) -> some View {
        HStack(spacing: 12) {
            // A running run's symbol turns (the one place rotation is literal); it settles into its outcome.
            Image(systemName: statusIcon(run.status))
                .activitySymbol(.busy, isActive: run.status == "running")
                .statusSymbolChange()
                .foregroundStyle(statusColor(run.status)).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(run.kind == "worktree" ? "Worktree removal" : "Cleanup") · \(statusText(run.status))").fontWeight(.medium)
                Text(formatInstant(run.createdAt, tz: run.tzName)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Bytes.format(run.verifiedBytes)).monospacedDigit()
                Text("estimated \(Bytes.format(run.estimatedBytes))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if let settled = Cleanup.settledDelta(run, model.settles[run.id] ?? []) {
                    Text("settled \(SettleFigures.signed(settled))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private func details(_ run: CleanupRun) -> some View {
        LabeledContent("Free space") {
            Text("\(Bytes.format(run.freeBefore)) → \(Bytes.format(run.freeAfter))").monospacedDigit()
        }
        if run.measuredWithEarlierMethod {
            Text("Measured with the earlier method, which counted space macOS could purge as free.").font(.caption).foregroundStyle(.secondary)
        }
        RunItemsList(run: run)
        HStack {
            Spacer()
            Button("Export CSV…", systemImage: "square.and.arrow.down") { model.exportReport(run) }
        }
    }

    private func statusText(_ s: String) -> String {
        ["succeeded": "Completed", "partial": "Partly completed", "failed": "Failed", "interrupted": "Interrupted", "running": "Running",
         "confirmed": "Starting", "cancelled": "Cancelled", "expired": "Expired", "draft": "Not started"][s] ?? s.capitalized
    }
    private func statusIcon(_ s: String) -> String {
        ["succeeded": "checkmark.circle.fill", "partial": "circle.lefthalf.filled", "failed": "xmark.octagon.fill", "interrupted": "pause.circle.fill",
         "running": "arrow.triangle.2.circlepath"][s] ?? "circle"
    }
    private func statusColor(_ s: String) -> Color {
        ["succeeded": .green, "partial": .orange, "failed": .red, "interrupted": .orange][s] ?? .secondary
    }
}

/// A run's items, read when the run is opened and again only when that run's
/// status or measured space changes (a running cleanup). The read never runs
/// inside `body`, so an expand animation does no database work per frame.
private struct RunItemsList: View {
    @Environment(AppModel.self) private var model
    let run: CleanupRun
    @State private var items: [RunItem]?

    var body: some View {
        Group {
            if let items {
                ForEach(items) { i in
                    HStack(alignment: .top, spacing: 10) {
                        OutcomeBadge(outcome: i.outcome).frame(width: 96, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(i.displayPath).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            if let m = i.errorMessage ?? i.note { Text(m).font(.caption).foregroundStyle(.secondary) }
                            if let b = i.branch { Text("Branch \(b) kept at \(i.headSha?.prefix(10) ?? "")").font(.caption).foregroundStyle(.secondary) }
                        if i.outcome == "held", model.held.contains(where: { $0.runItemId == i.id }) {
                            Button("Put Back") { model.restoreHeld(i.id) }.buttonStyle(.borderless).font(.caption)
                                .accessibilityIdentifier("restore-\(i.id)")
                        }
                        }
                        Spacer()
                        Text(Bytes.format(i.verifiedBytes)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    // Item outcomes are records, not events: they never animate.
                    .symbolEffectsRemoved()
                    .contextMenu {
                        Button("Show in Finder") { model.revealInFinder(FileManager.default.fileExists(atPath: i.path) ? i.path : (i.path as NSString).deletingLastPathComponent) }
                    }
                    .accessibilityIdentifier("run-item")
                }
            } else {
                LoadingIndicator()
            }
        }
        .task(id: "\(run.id)|\(run.status)|\(run.verifiedBytes)") {
            guard let db = model.services?.db else { return }
            let id = run.id
            // Off the main actor: Database serialises its own access.
            let loaded = await Task.detached(priority: .userInitiated) { try? Cleanup.items(db, runId: id) }.value
            if let loaded, loaded != items { items = loaded }
        }
    }
}

/// Items in the holding area (T-040): what they keep, and a purge for the ones
/// whose seven days are over. Purging always asks for the owner's password or
/// Touch ID; nothing is purged on its own.
private struct HoldingSummary: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let bytes = model.held.reduce(Int64(0)) { $0 + $1.bytes }
        let due = model.held.filter { $0.isDue() }
        HStack(spacing: 10) {
            Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.indigo)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.held.count) held item\(model.held.count == 1 ? "" : "s"), \(Bytes.format(bytes))").fontWeight(.medium)
                Text("Space is not freed until you purge. Open a run below to put an item back.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !due.isEmpty {
                Button("Purge \(due.count) Now…") { model.purgeHeld(due.map(\.runItemId)) }
                    .buttonStyle(.glass).accessibilityIdentifier("purge-held")
                    .help("These have been held for 7 days. You will be asked to confirm with your password or Touch ID.")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("holding-summary")
    }
}

/// T-041: what grew since an earlier scan. Two scans are chosen; the list is
/// ordered by growth, so what grew most comes first and what went comes last.
private struct CompareScansSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var from: String = ""
    @State private var to: String = ""
    @State private var changes: [KosaCore.Scanner.Change] = []

    var body: some View {
        let scans = model.scanHistory.filter { ["succeeded", "archived"].contains($0.status) }
        VStack(alignment: .leading, spacing: 14) {
            Label("Compare scans", systemImage: "arrow.left.arrow.right").font(.title3.weight(.semibold))
            HStack {
                Picker("From", selection: $from) { ForEach(scans) { Text(formatInstant($0.createdAt, tz: $0.tzName)).tag($0.id) } }
                Picker("To", selection: $to) { ForEach(scans) { Text(formatInstant($0.createdAt, tz: $0.tzName)).tag($0.id) } }
            }
            if changes.isEmpty {
                Text(from == to ? "Choose two different scans." : "Nothing changed by more than 5% (and 50 MB) between these scans.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                List(changes) { c in
                    HStack(spacing: 10) {
                        Image(systemName: symbol(c.kind)).foregroundStyle(color(c.kind)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.display).lineLimit(1).truncationMode(.middle)
                            Text(caption(c)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text((c.growth > 0 ? "+" : "") + Bytes.format(c.growth)).monospacedDigit().foregroundStyle(c.growth > 0 ? .orange : .secondary)
                    }
                    .accessibilityElement(children: .combine).accessibilityAddTraits(.isStaticText).accessibilityIdentifier("compare-row")
                }
                .frame(minHeight: 260)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("compare-done") }
        }
        .padding(24).frame(width: 620)
        .preferredColorScheme(.dark)
        .onAppear {
            if scans.count >= 2 { to = scans[0].id; from = scans[1].id }
        }
        .task(id: from + "|" + to) {
            guard let db = model.services?.db, !from.isEmpty, from != to else { changes = []; return }
            let (a, b) = (from, to)
            changes = await Task.detached { (try? KosaCore.Scanner.compare(db, from: a, to: b)) ?? [] }.value
        }
    }

    func symbol(_ k: KosaCore.Scanner.Change.Kind) -> String { switch k { case .new: "plus.circle"; case .grown: "arrow.up.circle"; case .shrunk: "arrow.down.circle"; case .gone: "minus.circle" } }
    func color(_ k: KosaCore.Scanner.Change.Kind) -> Color { switch k { case .new, .grown: .orange; case .shrunk, .gone: .teal } }
    func caption(_ c: KosaCore.Scanner.Change) -> String {
        let base: String
        switch c.kind {
        case .new: base = "New since the earlier scan"
        case .gone: base = "Gone since the earlier scan"
        case .grown, .shrunk: base = "\(Bytes.format(c.before)) → \(Bytes.format(c.after))"
        }
        return base + (c.ruleChanged ? " · the rule for it changed between scans" : "")
    }
}
