import SwiftUI
import TipKit
import KosaCore

/// The main screen: disk overview and scan results on the terrain.
struct WatershedView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @Namespace private var glass
    let insets: EdgeInsets

    var body: some View {
        @Bindable var model = model
        GeometryReader { geo in
            let compact = AppModel.isCompact(geo.size)
            let showList = model.showList
            ZStack(alignment: .topLeading) {
                MapFacts()
                // Spoken through MapFacts instead, which lists every fact.
                MapLabels(size: geo.size, insets: insets, fillAmount: model.mapFills(geo.size) ? 1 : 0, zoom: model.effectiveZoom, pan: model.effectivePan,
                          heading: model.effectiveHeading, pitch: model.effectivePitch, compact: compact).accessibilityHidden(true)
                HStack(spacing: 0) {
                    Spacer()
                    if showList && !compact {
                        TargetList().frame(width: 380).padding(.top, 72).padding(.trailing, 16).padding(.bottom, 96)
                            .transition(motion.transition(.slide(.trailing)))
                    }
                }
                // One container for the whole bottom cluster, so the compact list,
                // its summary and the action bar's controls can morph into each
                // other. Glass here samples the map: its steady cost depends on
                // RenderPacer reaching a calm or static frame when idle (C5,
                // RenderPacing.swift). Keep shapes few and inside this container.
                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 12) {
                        Spacer()
                        if compact {
                            if model.compactListExpanded {
                                TargetList(collapse: { motion.animate(.glass) { model.compactListExpanded = false } }, glass: glass)
                                    .frame(maxHeight: geo.size.height * 0.55).padding(.horizontal, 12)
                            } else {
                                CompactSummary(glass: glass) { motion.animate(.glass) { model.compactListExpanded = true } }.padding(.horizontal, 12)
                            }
                        }
                        ActionBar(showList: compact ? $model.compactListExpanded : $model.showList, compact: compact, glass: glass).padding(.horizontal, 12).padding(.bottom, 12)
                    }
                }
                #if DEBUG || KOSA_TEST_HOOKS
                // Debug only (-KosaDemoRefit): toggle the list every 2 s, to record the re-fit.
                if ProcessInfo.processInfo.arguments.contains("-KosaDemoRefit") {
                    Color.clear.frame(width: 0, height: 0).task {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(2))
                            motion.animate(.large) { model.showList.toggle() }
                        }
                    }
                }
                #endif
                // The report arrives with a small scale and a fade (opacity only under
                // Reduce Motion), once the map has settled (D-15, AppModel.finishRun).
                // A ZStack, not a Group: an empty Group carries no modifiers, so its
                // animation would not be there when the report is inserted.
                ZStack {
                    if model.showReport, let run = model.run, run.isFinished {
                        // On the land side (left), so the sea and the uncovered flats
                        // (bottom right) stay in view.
                        ReportLens(run: run, items: model.runItems).frame(maxWidth: 560).padding(.horizontal, 40).padding(.vertical, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .transition(motion.transition(.scale(0.97)))
                    }
                }
                .motion(.large, value: model.showReport)
                #if DEBUG || KOSA_TEST_HOOKS
                // UI tests: present only while a finished run's report waits for the map.
                if model.reportPending {
                    Color.clear.frame(width: 1, height: 1).accessibilityElement().accessibilityAddTraits(.isStaticText)
                        .accessibilityLabel("report-pending").accessibilityIdentifier("report-pending")
                }
                #endif
            }
            .background(PresentOnAnyInput(active: model.reportPending) { model.presentReportNow() })
        }
    }
}

/// While `active`, the first click or key press in this window calls `action`.
/// The click is used up (it means "show me", not a click on the map behind);
/// key presses pass on, so shortcuts still work.
struct PresentOnAnyInput: NSViewRepresentable {
    let active: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(active: active, view: view, action: action)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.update(active: false, view: nil, action: {}) }
    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        private var monitor: Any?
        func update(active: Bool, view: NSView?, action: @escaping () -> Void) {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard active, let view else { return }
            // The window is read when the event arrives: at install time the view may not be in one yet.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak view] event in
                guard let window = view?.window, event.window === window else { return event }
                action()
                return event.type == .keyDown ? event : nil
            }
        }
    }
}

/// The free-space reading: the one number everything else explains.
struct FreeSpaceReading: View {
    @Environment(AppModel.self) private var model
    /// Free now is the headline; what macOS could purge is only mentioned, because
    /// it is not free until macOS decides to purge it.
    private var help: String {
        var lines = ["Space free now on \(model.primary?.name ?? "this Mac"). On the map it is the dry tidal flats the sea has uncovered."]
        if let p = model.primary, let purge = p.availableIfPurged, purge > p.free {
            lines.append("Up to \(Bytes.format(purge)) if macOS purges its caches and local snapshots, which it does on its own when space is needed.")
        }
        return lines.joined(separator: " ")
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(Bytes.format(model.primary?.free)).font(.system(size: 22, weight: .bold, design: .rounded)).rollingBytes(model.primary?.free ?? 0)
                .accessibilityIdentifier("free-space")
            Text("free now of \(Bytes.format(model.primary?.total))").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .motion(.data(.placeholder), value: model.primary?.free)
        .accessibilityElement(children: .combine)
        .help(help)
    }
}

/// Volumes and scan status, shown at the top of the list.
struct ScanStatus: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let scan = model.scan { Text(scanLine(scan)).font(.caption).foregroundStyle(scan.status == "failed" ? Color.red : Self.caption).accessibilityIdentifier("scan-status") }
            ForEach(model.volumes.dropFirst()) { v in
                Text("\(v.name): \(Bytes.format(v.free)) free\(v.writable ? "" : " · read-only")").font(.caption2).foregroundStyle(Self.caption)
            }
        }
    }
    /// Small text on glass over the map: .secondary is too faint there for the
    /// contrast the accessibility audit requires.
    static let caption = Color.white.opacity(0.8)

    func scanLine(_ s: Scan) -> String {
        switch s.status {
        case "queued", "running": return "Scanning… \(s.progress ?? "")"
        case "succeeded": return "Scanned \(formatInstant(s.finishedAt, tz: s.tzName))" + (s.isFresh() ? "" : " · over a day old, scan again before cleaning")
        case "failed": return "The last scan failed: \(s.errorMessage ?? "unknown error"). Try again."
        case "interrupted": return "The last scan was interrupted. Scan again."
        default: return ""
        }
    }
}

/// Labels on the terrain, positioned through the same layout the renderer uses.
///
/// COUPLED, layout in time (C3): labels animate the stage transform's INPUTS
/// (insets and fill amount, through `Animatable`), never their own end
/// positions. TerrainView is Animatable over the same inputs, so SwiftUI hands
/// both the same interpolated values from the same transaction on every frame.
/// If either side animated differently, labels would float off their rivers.
/// Extends the note on BasinLayout.
struct MapLabels: View, Animatable {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    let size: CGSize
    var insets: EdgeInsets
    var fillAmount: CGFloat
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero
    var heading: Float = 0
    var pitch: Float = MapCamera.defaultPitch
    let compact: Bool

    /// COUPLED (C3): the same inputs, in the same shape, as AnimatedTerrain's.
    nonisolated var animatableData: MapAnimatable {
        get { MapAnimation.pack(insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan, heading: heading, pitch: pitch) }
        set { (insets, fillAmount, zoom, pan, heading, pitch) = MapAnimation.unpack(newValue) }
    }

    var body: some View {
        let terrain = model.terrain
        let layout = BasinLayout(sources: terrain.sources, lakeThreshold: terrain.lakeThreshold)
        let tf = StageTransform(size: size, insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan)
        #if DEBUG || KOSA_TEST_HOOKS
        let _ = TerrainRenderer.traceRefit ? print(String(format: "REFIT labels %.4f %.2f", CACurrentMediaTime(), insets.trailing)) : ()
        #endif
        let byId = model.targetsById
        // The 3D map projects through its camera onto the ground (ADR-0003).
        let heights = model.mapHeights
        let cam = MapCamera(size: size, insets: insets, zoom: zoom, pan: pan, heading: heading, pitch: pitch,
                            groundHeight: MapCamera.groundHeight(pan: pan, heights: heights))
        let project: (SIMD2<Float>) -> CGPoint? = MapMode.threeD
            ? { p in
                let h = max(heights?.height(at: p) ?? MapCamera.datum, MapCamera.datum)
                if let heights, !cam.canSee(p, height: h, heights: heights) { return nil }   // behind a hill
                return cam.point(p, height: h)
            }
            : { tf.point($0) }
        let placed = Self.place(layout: layout, project: project, size: size, compact: compact)
        ZStack(alignment: .topLeading) {
            ForEach(placed, id: \.source.id) { p in
                if p.showText {
                    label(for: p.source, members: p.members, target: byId[p.source.id], at: p.point)
                } else {
                    pin(for: p.source, target: byId[p.source.id], at: p.point)
                }
            }
            ForEach(layout.rejected, id: \.source.id) { r in
                Label("\(r.source.path) → rejected link", systemImage: "link.badge.plus")
                    .font(.caption2).foregroundStyle(.white)
                    .modifier(MapTextBacking())
                    .position(project(r.at + SIMD2(140, -14)) ?? CGPoint(x: -999, y: -999))
                    .accessibilityLabel("Rejected link \(r.source.path). It points outside its folder, so it and its destination are never touched.")
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    struct Placed { let source: MapSource; let members: [String]?; let point: CGPoint; let showText: Bool }

    /// Larger sources claim their label space first; a label that would overlap
    /// one already placed (or a floating control) becomes a pin. Compact windows
    /// name only the six largest.
    static func place(layout: BasinLayout, tf: StageTransform, size: CGSize, compact: Bool) -> [Placed] {
        place(layout: layout, project: { tf.point($0) }, size: size, compact: compact)
    }
    static func place(layout: BasinLayout, project: (SIMD2<Float>) -> CGPoint?, size: CGSize, compact: Bool) -> [Placed] {
        var items: [(MapSource, [String]?, CGPoint)] = layout.springs.compactMap { s in project(s.at).map { (s.source, s.members, $0) } }
        items += layout.lakes.compactMap { l in project(l.center - SIMD2(0, l.radius + 10)).map { (l.source, nil, $0) } }
        items.sort { $0.0.bytes > $1.0.bytes }
        var taken: [CGRect] = [CGRect(x: 0, y: 0, width: size.width, height: 56)]   // the top bar
        var out: [Placed] = []
        for (i, item) in items.enumerated() {
            let p = item.2
            guard p.x > -20, p.y > 40, p.x < size.width + 20, p.y < size.height - 20 else { continue }
            let width = CGFloat(min(26, item.0.name.count) * 7 + 70)
            let rect = CGRect(x: p.x - width / 2, y: p.y - 44, width: width, height: compact ? 26 : 40)
            // Text only where the whole label is inside the window; otherwise a pin.
            let inside = rect.minX >= 4 && rect.maxX <= size.width - 4
            let fits = (!compact || i < 6) && inside && !taken.contains { $0.intersects(rect) }
            if fits { taken.append(rect) }
            out.append(Placed(source: item.0, members: item.1, point: p, showText: fits))
        }
        return out
    }

    func pin(for s: MapSource, target: Target?, at p: CGPoint) -> some View {
        let selectable = s.kind != .protected && target != nil && model.run.map(\.isFinished) != false
        return Button { if let t = target, selectable { motion.animate(.quick) { model.toggle(t) } } } label: {
            Circle().fill(s.state == .selected ? Color.teal : .white).frame(width: 9, height: 9)
                .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!selectable)
        .help("\(s.name) · \(Bytes.format(s.bytes))")
        .position(p)
        .accessibilityLabel("\(s.name), \(Bytes.format(s.bytes)), \(s.kind.rawValue)\(s.state == .selected ? ", selected" : "")")
        .accessibilityIdentifier("map-\(s.name)")
    }

    @ViewBuilder
    func label(for s: MapSource, members: [String]?, target: Target?, at p: CGPoint) -> some View {
        let selectable = s.kind != .protected && members == nil && target != nil && model.run.map(\.isFinished) != false
        Button {
            if let t = target, selectable { motion.animate(.quick) { model.toggle(t) } }
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 5) {
                    if s.state == .selected { Image(systemName: "checkmark").font(.caption2.weight(.bold)).transition(motion.transition(.scale(0.8))) }
                    if s.kind == .protected { Image(systemName: "lock.fill").font(.caption2) }
                    if s.state == .removed { Image(systemName: "checkmark.circle.fill").font(.caption2) }
                    if s.state == .failed { Image(systemName: "xmark.octagon.fill").font(.caption2).foregroundStyle(.red) }
                    Text(s.name).font(.caption.weight(.semibold))
                    Text(Bytes.format(s.bytes)).font(.caption).opacity(0.85)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                // A dark backing under the glass keeps white text readable on any
                // ground: winter snow, parched summer land, bright hills.
                .background(.black.opacity(Self.backing), in: .capsule)
                .glassEffect(s.state == .selected ? .regular.tint(.teal.opacity(0.35)).interactive() : (selectable ? .clear.interactive() : .clear), in: .capsule)
                if !compact, let c = caption(s) {
                    // T-082: the caption cross-fades once the front has run (C1).
                    Text(c).font(.caption2).contentTransition(.opacity).modifier(MapTextBacking())
                        .motion(.data(DataAnimation.timing(front: s.bytes)), value: c)
                }
                Circle().fill(.white).frame(width: 6, height: 6).shadow(radius: 1)
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 2)
        }
        .buttonStyle(.plain)
        // Not `.disabled`: that fades the label, and protected names must stay
        // as readable as the rest. The action already ignores them.
        .allowsHitTesting(selectable)
        .onHover { model.setReading($0) }
        .position(x: p.x, y: p.y - 18)
        .accessibilityLabel("\(s.name), \(Bytes.format(s.bytes)), \(s.kind.rawValue)\(s.state == .selected ? ", selected" : "")")
        .accessibilityHint(selectable ? "Toggles whether this is included in the cleanup." : "")
        .accessibilityIdentifier("map-\(s.name)")
    }

    /// How dark the backing under map text is. Measured against the brightest
    /// ground (winter snow): white text stays above 4.5:1.
    static let backing = 0.5

    /// Captions only where they add something: states, protection, review, lakes.
    func caption(_ s: MapSource) -> String? {
        // The age overlay names the age in words too (it is not only a colour).
        if model.showAge, s.state == .idle || s.state == .selected, let d = s.ageDays, d >= 30 {
            return d >= 60 ? "untouched \(d / 30) months" : "untouched a month"
        }
        return switch (s.kind, s.state) {
        case (_, .removed): "drained · dry bed remains"
        case (_, .failed): "failed · its water stays"
        case (.protected, _): s.single ? "one file · dammed" : "protected · dammed"
        case (.review, _): "review first"
        default: s.single ? "one file → lake" : nil
        }
    }
}

/// The accessible mirror of the map: every river and lake as a row.
struct TargetList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    /// Which of the list's states shows (empty, scanning, nothing matches, rows):
    /// changes between them fade.
    private var filtering: Bool { model.filterCategory != nil || model.filterSafety != nil || model.filterConfidence != nil || model.filterIdleDays != nil }
    private var filterKey: String { "\(String(describing: model.filterCategory))|\(String(describing: model.filterSafety))|\(String(describing: model.filterConfidence))|\(String(describing: model.filterIdleDays))" }
    private var listPhase: Int {
        if model.scan == nil { return 0 }
        if model.scan?.isActive == true || !model.rowsArmed { return 1 }
        return model.visibleTargets.isEmpty ? 2 : 3
    }
    var collapse: (() -> Void)? = nil
    /// In a compact window the list morphs from and into CompactSummary.
    var glass: Namespace.ID? = nil

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Rivers and lakes").font(.headline).popoverTip(QuickLookTip(), arrowEdge: .leading)
                    ScanStatus()
                }
                Spacer()
                Menu {
                    Picker("TargetCategory", selection: $model.filterCategory) {
                        Text("All categories").tag(TargetCategory?.none)
                        ForEach(TargetCategory.allCases) { Text($0.label).tag(TargetCategory?.some($0)) }
                    }
                    Picker("Safety", selection: $model.filterSafety) {
                        Text("Any safety").tag(Classification?.none)
                        ForEach(Classification.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Classification?.some($0)) }
                    }
                    Picker("Confidence", selection: $model.filterConfidence) {
                        Text("Any confidence").tag(Confidence?.none)
                        ForEach(Confidence.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Confidence?.some($0)) }
                    }
                    Toggle("Show age on the map", isOn: $model.showAge)
                    // Nothing is selected by this filter; it only narrows the list.
                    Picker("Project activity", selection: $model.filterIdleDays) {
                        Text("Any project activity").tag(Int?.none)
                        Text("Projects untouched for 30 days").tag(Int?.some(30))
                        Text("Projects untouched for 90 days").tag(Int?.some(90))
                    }
                } label: { Label("Filter", systemImage: filtering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle").statusSymbolChange() }
                .menuStyle(.button).buttonStyle(.glass).fixedSize()
                .accessibilityLabel("Filter")
                .accessibilityIdentifier("filter-menu")
                if let collapse {
                    Button("Collapse list", systemImage: "chevron.down", action: collapse).labelStyle(.iconOnly).buttonStyle(.glass).statusSymbolChange().accessibilityIdentifier("collapse-list")
                }
            }
            Group {
            if model.scan == nil {
                ContentUnavailableView("No scan yet", systemImage: "drop", description: Text("Choose what to look at below, then Scan. Nothing is removed until you review the exact paths."))
                    .transition(motion.transition(.fade))
            } else if model.scan?.isActive == true || !model.rowsArmed {
                // Scanning, or the map is still drawing the new results (C8).
                ProgressView(model.scan?.progress ?? "Scanning…").frame(maxWidth: .infinity, alignment: .center).padding()
                    .transition(motion.transition(.fade))
            } else if model.visibleTargets.isEmpty {
                ContentUnavailableView("Nothing here", systemImage: "line.3.horizontal.decrease", description: Text(model.targets.isEmpty ? "The scan found no cleanup candidates in the chosen locations." : "No item matches these filters."))
                    .transition(motion.transition(.fade))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        let stagger = model.staggerScanId == model.scan?.id
                        ForEach(Array(model.visibleTargets.enumerated()), id: \.element.id) { i, t in
                            if stagger { TargetRow(target: t).motionStagger(index: i, armed: model.rowsArmed) } else { TargetRow(target: t) }
                        }
                        if !model.coverageGaps.isEmpty { NotScannedSection() }
                    }
                    .motion(.standard, value: filterKey)
                }
                .accessibilityIdentifier("target-list")
            }
            }
            .motion(.standard, value: listPhase)
        }
        .padding(16)
        // A dimming layer under the glass (the guidelines' answer for glass over
        // bright content): without it, small captions over the light hills fell
        // below the contrast the accessibility audit requires.
        .background(.black.opacity(0.35), in: .rect(cornerRadius: 26))
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .modifier(OptionalGlassID(id: "list", namespace: glass))
        // The reading guard (T-024): map changes the owner did not cause wait.
        .onHover { model.setReading($0) }
        #if DEBUG || KOSA_TEST_HOOKS
        .accessibilityValue(model.rowsArmed ? "rows-armed" : "rows-waiting")
        #endif
    }
}

/// A glass morph identity only when there is a namespace to morph in.
struct OptionalGlassID: ViewModifier {
    let id: String
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        if let namespace { content.motionGlassID(id, in: namespace) } else { content }
    }
}

/// Locations the scan could not read, or read only partly. Without this they
/// would simply have no rows, and "not scanned" would look like "empty".
struct NotScannedSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().padding(.vertical, 4)
            Label("Not fully scanned", systemImage: "eye.slash").font(.callout.weight(.semibold))
            ForEach(model.coverageGaps) { c in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(c.rootDisplay).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Text(label(c)).font(.caption).foregroundStyle(c.state == .notScannedFDA ? Color.orange : .secondary)
                    }
                    if let note = c.note, model.settings.explanationLevel != .plain { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .combine)
            }
            if model.coverageGaps.contains(where: { $0.state == .notScannedFDA || $0.note?.contains("Full Disk Access allows") == true }) {
                Button("Grant Full Disk Access…", systemImage: "lock.shield") { model.openFullDiskAccessSettings() }.buttonStyle(.glass).controlSize(.small)
            }
        }
        .accessibilityIdentifier("coverage-section")
    }
    private func label(_ c: Coverage) -> String {
        switch c.state {
        case .notScannedFDA: "Not scanned · needs access"
        case .notReadable: "Not scanned · permissions"
        case .partial: "Partly scanned · \(c.deniedCount) folder\(c.deniedCount == 1 ? "" : "s") skipped"
        default: c.state.rawValue
        }
    }
}

struct TargetRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    let target: Target
    var body: some View {
        let level = model.settings.explanationLevel
        let locked = target.classification == .protected || model.run.map(\.isFinished) == false
        let done = model.settled[target.id]
        HStack(alignment: .top, spacing: 10) {
            if let done {
                // Already dealt with in this scan: the result, not a checkbox.
                Image(systemName: done.outcome == "removed" ? "checkmark.circle.fill" : done.outcome == "held" ? "tray.and.arrow.down.fill" : "minus.circle")
                    .statusSymbolChange()
                    .transition(motion.transition(.scale(0.8)))
                    .foregroundStyle(done.outcome == "removed" ? Color.green : .secondary)
                    .help(done.errorMessage ?? "Removed")
                    .accessibilityLabel(doneText(done))
            } else {
                Toggle(isOn: Binding(get: { target.selected }, set: { _ in motion.animate(.quick) { model.toggle(target) } })) { EmptyView() }
                    .toggleStyle(.checkbox).labelsHidden().disabled(locked)
                    .accessibilityLabel("Include \(target.shortName)")
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(target.shortName).font(.callout.weight(.semibold))
                    Spacer()
                    if let done {
                        // "Freed X" rolls its digits in; the dim below rides the same transaction.
                        Text(doneText(done)).font(.callout).rollingBytes(done.verifiedBytes ?? 0)
                            .foregroundStyle(done.outcome == "removed" ? Color.green : .secondary)
                    } else {
                        Text(target.certainBytes < target.sizeBytes ? "up to \(Bytes.format(target.sizeBytes))" : Bytes.format(target.sizeBytes))
                            .font(.callout.monospacedDigit())
                            .help(target.certainBytes < target.sizeBytes ? "At least \(Bytes.format(target.certainBytes)) is freed for certain. The rest is shared with hard links or clones elsewhere, which keep it in use." : "")
                    }
                }
                if let done, done.outcome != "removed", done.outcome != "held", let m = done.errorMessage {
                    Text(m).font(.caption).foregroundStyle(.secondary).transition(motion.transition(.rise(.top)))
                }
                HStack(spacing: 8) {
                    SafetyBadge(classification: target.classification)
                    Text(target.isSingleFile ? "one file" : target.targetType == "tool" ? "managed by \(target.ownerTool)" : "\(target.fileCount) file\(target.fileCount == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                    if level != .plain { Text("\(target.ownerTool) · \(target.confidence.rawValue) confidence").font(.caption).foregroundStyle(.secondary) }
                }
                Text(target.explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let r = model.regrowth[target.id] {
                    Label("Cleaning this is temporary: it grows back to most of its size in about \(r.daysToRegrowText).", systemImage: "arrow.trianglehead.2.clockwise")
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("regrowth")
                }
                if let back = target.comesBack {
                    Label(back, systemImage: "arrow.counterclockwise").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("comes-back")
                }
                if level != .plain { Text.path(target.displayPath) }
                if level == .raw {
                    Text.path(target.canonicalPath)
                    if let argv = target.cleanupArgv { Text.path("$ " + argv.joined(separator: " ")) }
                    if let rk = target.ruleKey { Text("rule \(rk) v\(target.ruleVersion ?? 0) · reason \(target.reasonCode)").font(.caption2).foregroundStyle(.tertiary) }
                }
                if model.excluded.contains(target.canonicalPath) {
                    Label("Excluded from Time Machine and Spotlight", systemImage: "externaldrive.badge.minus").font(.caption2).foregroundStyle(.secondary)
                        .transition(motion.transition(.rise(.top)))
                }
            }
        }
        .motion(.standard, value: model.excluded.contains(target.canonicalPath))
        // T-082: the row says "done" when this river's front has reached the
        // sea, on the map's own timing (C1). Under Reduce Motion: at once.
        .motion(.data(DataAnimation.timing(front: target.sizeBytes)), value: done?.outcome)
        .padding(.vertical, 4)
        .opacity(done == nil ? 1 : 0.6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("row-\(target.shortName)")
        .contextMenu {
            if target.classification != .protected && target.targetType == "path" {
                let isExcluded = model.excluded.contains(target.canonicalPath)
                Button(isExcluded ? "Include in backups and Spotlight" : "Exclude from backups and Spotlight") { model.setExcluded(target, !isExcluded) }
            }
            if target.targetType == "path" {
                Button("Quick Look") { model.preview(target) }.disabled(target.reasonCode == "cloud_placeholder")
                Button("Show in Finder") { model.revealInFinder(target.canonicalPath) }
            }
            Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(target.canonicalPath, forType: .string) }
        }
    }

    private func doneText(_ i: RunItem) -> String {
        switch (i.outcome, i.skipReason) {
        case ("removed", _): return "Freed \(Bytes.format(i.verifiedBytes ?? 0))"
        case ("held", _): return "Held · can be put back"
        case (_, "missing"): return "Already gone"
        default: return "Nothing freed"
        }
    }
}

/// The run's progress, in the Scan button's place: words that stay still,
/// digits that roll, and a bar driven by bytes verified against the estimate.
struct RunProgress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    /// Confirmed, but the run is not readable yet.
    let starting: Bool

    var body: some View {
        let items = model.runItems
        let done = items.filter { ["removed", "failed", "skipped"].contains($0.outcome) }.count
        let verified = items.compactMap(\.verifiedBytes).reduce(0, +)
        let estimated = max(1, model.run?.estimatedBytes ?? 1)
        let current = items.first { $0.outcome == "running" }
        HStack(spacing: 10) {
            if starting {
                ProgressView().controlSize(.small)
            } else {
                ProgressView(value: Double(min(verified, estimated)), total: Double(estimated))
                    .progressViewStyle(.linear).frame(width: 72)
                    .motion(.standard, value: verified)
            }
            VStack(alignment: .leading, spacing: 1) {
                if starting {
                    Text("Starting…")
                } else {
                    HStack(spacing: 0) {
                        Text("Draining ")
                        Text("\(done)").rollingCount(done)
                        Text(" of ")
                        Text("\(items.count)").rollingCount(items.count)
                        Text(" · ")
                        Text(Bytes.format(verified)).rollingBytes(verified)
                        Text(" verified")
                    }
                    .motionDigits(value: verified &+ Int64(done))
                }
                if let current {
                    Text("Removing \((current.displayPath as NSString).lastPathComponent)…")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .contentTransition(.opacity)
                }
            }
            .font(.callout)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("run-progress")
    }
}

/// Primary and secondary actions, always in the same place.
struct ActionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @Binding var showList: Bool
    var compact = false
    /// The bottom cluster's morph namespace (WatershedView owns the container).
    let glass: Namespace.ID

    private var running: Bool { model.run.map { !$0.isFinished } ?? false }
    /// Confirm was clicked and the run is not readable yet (authentication, the
    /// first poll): the run cluster shows at once, saying "Starting…", so there
    /// is no dead gap between the sheet closing and the first progress.
    private var starting: Bool { model.busy == "Cleaning" && !running }

    var body: some View {
        @Bindable var model = model
        // Each control is its own glass (no glass behind glass buttons). The
        // Scan button becomes the run's progress capsule while a run drains.
            HStack(spacing: 10) {
                if starting || running {
                    RunProgress(starting: !running)
                        .motionGlassID("scan", in: glass)
                    Spacer()
                    Button("Stop after this item", systemImage: "stop.circle") { model.stopRun() }.buttonStyle(.glass)
                        .disabled(!running)
                } else {
                    Menu {
                        ForEach(TargetCategory.scannable) { c in
                            Toggle(c.label, isOn: Binding(get: { model.scope.contains(c) }, set: { on in if on { model.scope.insert(c) } else { model.scope.remove(c) } }))
                        }
                    } label: { Label("Scope: \(model.scope.count) of \(TargetCategory.scannable.count)", systemImage: "scope").labelStyle(compact ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon)) }
                    .menuStyle(.button).buttonStyle(.glass).fixedSize()
                    .accessibilityIdentifier("scope-menu")
                    Button { model.startScan() } label: {
                        Label(model.scan?.isActive == true ? "Scanning…" : "Scan", systemImage: "magnifyingglass")
                            .activitySymbol(.scanning, isActive: model.scan?.isActive == true)
                            .contentTransition(.opacity)
                            .padding(.horizontal, 12).padding(.vertical, 6).contentShape(.capsule)
                    }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .motionGlassID("scan", in: glass)
                        .disabled(model.scan?.isActive == true)
                        .keyboardShortcut("r", modifiers: .command)
                        .accessibilityIdentifier("scan-button")
                    Button { motion.animate(.large) { showList.toggle() } } label: { Label(showList ? "Hide list" : "Show list", systemImage: "list.bullet").labelStyle(.iconOnly) }
                        .buttonStyle(.glass).help(showList ? "Hide list" : "Show list")
                    Spacer(minLength: 4)
                    if !model.targets.isEmpty {
                        Button(compact ? "All safe" : "Select all safe") { motion.animate(.standard) { model.selectAllSafe() } }.buttonStyle(.glass).accessibilityIdentifier("select-safe")
                    }
                    if !(model.selectedTargets.isEmpty && compact) {
                        // Only the digits roll (toward the new total); the words stay still.
                        HStack(spacing: 0) {
                            if model.selectedTargets.isEmpty { Text("Nothing selected") }
                            else {
                                if !compact { Text("\(model.selectedTargets.count) selected · about ") }
                                Text(Bytes.format(model.selectedBytes)).rollingBytes(model.selectedBytes)
                            }
                        }
                            .motionDigits(value: model.selectedBytes)
                            .font(.callout).foregroundStyle(.primary).lineLimit(1)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .glassEffect(.regular, in: .capsule)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("selection-summary")
                    }
                    Button { model.review() } label: { Label(compact ? "Review" : "Review cleanup", systemImage: "list.bullet.clipboard") }
                        .buttonStyle(.glassProminent)
                        .disabled(model.selectedTargets.isEmpty || model.busy != nil)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("review-button")
                }
            }
            .motion(.glass, value: running || starting)
    }
}

/// Lets a view switch label styles at runtime.
struct AnyLabelStyle: LabelStyle {
    private let make: @MainActor (Configuration) -> AnyView
    init<S: LabelStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// The collapsed list in a compact window: one line, one tap to expand.
struct CompactSummary: View {
    @Environment(AppModel.self) private var model
    /// Morphs into the expanded TargetList (shared ID "list").
    let glass: Namespace.ID
    let expand: () -> Void
    var body: some View {
        Button(action: expand) {
            HStack(spacing: 10) {
                Image(systemName: "list.bullet")
                if model.scan == nil { Text("No scan yet — choose Scan below") }
                else if model.scan?.isActive == true { ProgressView().controlSize(.small); Text(model.scan?.progress ?? "Scanning…") }
                else {
                    Text("\(model.targets.count) rivers and lakes").fontWeight(.semibold)
                    Text(model.selectedTargets.isEmpty ? "nothing selected" : "\(model.selectedTargets.count) selected · \(Bytes.format(model.selectedBytes))").foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.up").statusSymbolChange()
            }
            .font(.callout).lineLimit(1)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .motionGlassID("list", in: glass)
        .accessibilityIdentifier("expand-list")
        .accessibilityHint("Shows every river and lake as a list.")
    }
}

/// Small text on the map (captions, notes): a soft dark capsule behind it, so
/// it reads on every season's ground.
struct MapTextBacking: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(.black.opacity(MapLabels.backing), in: .capsule)
    }
}

extension Regrowth.Estimate {
    var daysToRegrowText: String { daysTo80 == 1 ? "a day" : daysTo80 < 14 ? "\(daysTo80) days" : "\(daysTo80 / 7) weeks" }
}
