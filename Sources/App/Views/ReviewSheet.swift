import SwiftUI
import KosaCore

/// The confirmation boundary: exact resolved paths, commands, warnings and the
/// estimate. Confirming asks macOS to confirm it is you, then runs exactly
/// this plan (its fingerprint is checked again on the server side of the app).
struct ReviewSheet: View {
    @Environment(AppModel.self) private var model
    /// Read once per opened review (not per render): the owner reads this sheet
    /// before committing, and nothing in it should flicker or re-query.
    @State private var needsAuthentication = true
    /// T-039: items something has files open in, by run item id, checked when the review opens.
    @State private var inUse: [String: String] = [:]

    var body: some View {
        let items = model.reviewItems
        let targets = Dictionary(uniqueKeysWithValues: model.targets.map { ($0.id, $0) })
        let protectedCount = model.targets.filter { $0.classification == .protected }.count
        let review = items.filter { targets[$0.targetId ?? ""]?.classification == .review }
        VStack(alignment: .leading, spacing: 16) {
            SectionHeading(title: "Review cleanup", subtitle: "These exact paths will be removed. Nothing else is touched.")
            HStack(spacing: 24) {
                stat("Items", "\(items.count)")
                // A range when hard links or clones share space with files elsewhere.
                let low = items.reduce(Int64(0)) { $0 + (targets[$1.targetId ?? ""]?.certainBytes ?? $1.estimatedBytes) }
                let high = model.reviewRun?.estimatedBytes ?? 0
                stat("Estimated recovery", low < high ? "between \(Bytes.format(low)) and \(Bytes.format(high))" : Bytes.format(high))
                stat("Protected, kept", "\(protectedCount)")
            }
            if !review.isEmpty {
                Label("\(review.count) item\(review.count == 1 ? " needs" : "s need") your judgement: \(review.map(\.displayPath).joined(separator: ", ")).", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            List(items) { item in
                let t = targets[item.targetId ?? ""]
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if let t { SafetyBadge(classification: t.classification) }
                        Text(t?.shortName ?? item.displayPath).font(.callout.weight(.semibold))
                        Spacer()
                        Text(Bytes.format(item.estimatedBytes)).monospacedDigit()
                    }
                    Text.path(item.path)
                    Text(item.action == "tool_command" ? "Runs: \(item.argv?.joined(separator: " ") ?? "")"
                         : item.action == "hold" ? "Moves this folder to the holding area for 7 days, where you can put it back. Space is freed only when you purge it."
                         : (item.action == "remove_file" ? "Removes this one file." : "Removes this folder. Links inside are removed, never followed."))
                        .font(.caption).foregroundStyle(.secondary)
                    if let back = t?.comesBack {
                        Text(back).font(.caption).foregroundStyle(.secondary)
                    }
                    if let names = inUse[item.id] {
                        Label("In use by \(names) now. It will be skipped unless that finishes first.", systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .contextMenu {
                    if let t, t.targetType == "path" {
                        Button("Quick Look") { model.preview(t) }.disabled(t.reasonCode == "cloud_placeholder")
                        Button("Show in Finder") { model.revealInFinder(item.path) }
                    }
                }
            }
            .frame(minHeight: 220)
            .accessibilityIdentifier("review-list")
            Text("Each path is checked again just before it is touched. If a tool fails, only items that depend on it are skipped; everything is recorded, and the report shows the space actually recovered.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel", role: .cancel) { model.cancelReview() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("review-cancel")
                Spacer()
                Button { model.confirmReview() } label: {
                    Label("Confirm and clean \(Bytes.format(model.reviewRun?.estimatedBytes))", systemImage: needsAuthentication ? "touchid" : "checkmark")
                }
                    .buttonStyle(.glassProminent)
                    .disabled(model.reviewRun?.status != "draft")
                    .accessibilityIdentifier("review-confirm")
            }
            if needsAuthentication {
                Text("This includes items marked for review, so macOS will ask for your password or Touch ID.").font(.caption).foregroundStyle(.secondary)
            }
            // The expiry note's space is always reserved, so the sheet never
            // resizes under the owner's eyes when a review goes stale; it fades in.
            let expired = model.reviewRun?.status == "expired"
            Text("This review is more than 15 minutes old. Cancel and review again so the paths are current.").font(.callout).foregroundStyle(.orange)
                .opacity(expired ? 1 : 0)
                .accessibilityHidden(!expired)
                .motion(.standard, value: expired)
                .accessibilityIdentifier("review-expired")
        }
        // When the review's time is up, mark it expired while the sheet is open.
        .task(id: model.reviewRun?.id) {
            guard let created = Stamp.parse(model.reviewRun?.createdAt) else { return }
            let remaining = created.addingTimeInterval(Cleanup.draftTTL).timeIntervalSinceNow + 0.2
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            guard !Task.isCancelled else { return }
            model.checkReviewExpiry()
        }
        .task(id: model.reviewRunId) {
            guard let s = model.services, let id = model.reviewRunId else { return }
            needsAuthentication = (try? Cleanup.requiresOwnerAuthentication(s.db, runId: id)) ?? true
            // Off the main actor: the probe asks every process for its open files.
            let paths = items.filter { $0.action != "tool_command" }.map { ($0.id, $0.path, targets[$0.targetId ?? ""]?.ownerTool ?? "") }
            let probe = s.inUse
            inUse = await Task.detached(priority: .utility) {
                var found: [String: String] = [:]
                for (id, path, tool) in paths { if case .inUse(_, let names) = probe.holders(of: path, tool: tool) { found[id] = names.prefix(2).joined(separator: ", ") } }
                return found
            }.value
        }
        .padding(24)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 520)
    }

    func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading) {
            Text(value).font(.title2.weight(.bold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }
}

/// The before-and-after report, shown over the map when a run finishes.
struct ReportLens: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    let run: CleanupRun
    let items: [RunItem]

    var body: some View {
        let removed = items.filter { $0.outcome == "removed" }, failed = items.filter { $0.outcome == "failed" }, skipped = items.filter { $0.outcome == "skipped" }
        let held = items.filter { $0.outcome == "held" }
        VStack(alignment: .leading, spacing: 10) {
            Text("Verified by measuring every path and the disk again").font(.caption).foregroundStyle(.secondary)
            Text("\(Bytes.format(run.verifiedBytes)) of tidal flats uncovered").font(.title.weight(.bold)).accessibilityIdentifier("report-verified")
            Text("Free space \(Bytes.format(run.freeBefore)) → \(Bytes.format(run.freeAfter)). The estimate was \(Bytes.format(run.estimatedBytes)).").font(.callout)
            SettleFigures(run: run, items: items)
            if run.measuredWithEarlierMethod {
                Text("Measured with the earlier method, which counted space macOS could purge as free.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                Label("\(removed.count) removed", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
                Label("\(failed.count) failed", systemImage: "xmark.octagon.fill").foregroundStyle(failed.isEmpty ? .secondary : Color.red)
                Label("\(skipped.count) skipped", systemImage: "arrow.uturn.right.circle").foregroundStyle(.secondary)
                if !held.isEmpty {
                    Label("\(held.count) held", systemImage: "tray.and.arrow.down.fill").foregroundStyle(.indigo)
                        .help("Held for 7 days in the holding area; space is not freed until you purge them in History.")
                }
            }.font(.callout)
            ForEach(failed + skipped) { i in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { OutcomeBadge(outcome: i.outcome); Text(i.displayPath).font(.caption.weight(.semibold)) }
                    Text(i.errorMessage ?? i.skipReason ?? "").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("The dry riverbeds on the map mark exactly what was removed. Each run is listed in History.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Export CSV", systemImage: "square.and.arrow.down") { model.exportReport(run) }.buttonStyle(.glass)
                Spacer()
                Button("Done") { motion.animate(.standard) { model.showReport = false } }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier("report-done")
            }
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("report")
    }
}

/// T-014: what was removed, how much free space changed now, and how much once
/// macOS had time to settle; and, when free space grew by less, the likely reasons.
struct SettleFigures: View {
    @Environment(AppModel.self) private var model
    let run: CleanupRun
    let items: [RunItem]

    var body: some View {
        let measures = model.settles[run.id] ?? []
        let settled = Cleanup.settledDelta(run, measures)
        let clones = items.compactMap { $0.targetId.flatMap { model.targetsById[$0]?.cloneSharedBytes } }.reduce(0, +)
        let reasons = Cleanup.shortfallReasons(removed: run.removedBytes, delta: settled ?? run.freeDeltaNow,
                                               snapshotsPresent: model.snapshots.map { !$0.isEmpty }, cloneSharedBytes: clones)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 20) {
                figure("Removed", run.removedBytes.map(Bytes.format) ?? "—", id: "report-removed")
                figure("Free space change now", run.freeDeltaNow.map(Self.signed) ?? "—", id: "report-delta-now")
                if let settled {
                    figure("Settled after 45 min", Self.signed(settled), id: "report-settled")
                } else if measures.contains(where: { $0.status == "pending" }) {
                    figure("Settled", "measured again in about 45 min", id: "report-settled")
                }
            }
            if !reasons.isEmpty {
                Text("Free space grew by less than was removed. Most likely: " + reasons.map(Self.sentence).joined(separator: "; ") + ".")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("report-why-less")
            }
        }
    }

    func figure(_ label: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isStaticText).accessibilityIdentifier(id)
    }

    static func signed(_ n: Int64) -> String { (n > 0 ? "+" : "") + Bytes.format(n) }

    static func sentence(_ r: Cleanup.ShortfallReason) -> String {
        switch r {
        case .snapshot: "a local snapshot still holds the removed files until macOS deletes it"
        case .clones: "some files shared their space with copies elsewhere"
        case .openFiles: "an app may still have files open; the space returns when it closes them"
        case .trash: "items in the Trash still use space"
        }
    }
}
