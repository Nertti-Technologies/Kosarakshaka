import SwiftUI
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
import simd
import KosaCore

enum Section: String, CaseIterable, Identifiable {
    case watershed = "Watershed", space = "Space", worktrees = "Worktrees", history = "History", optimize = "Optimise", monitor = "Monitor"
    var id: String { rawValue }
    var symbol: String {
        switch self { case .watershed: "drop"; case .space: "chart.pie"; case .worktrees: "arrow.triangle.branch"; case .history: "clock.arrow.circlepath"; case .optimize: "slider.horizontal.3"; case .monitor: "eye" }
    }
}

struct Banner: Equatable, Identifiable {
    enum Kind { case info, success, warning, error }
    let id = UUID()
    let kind: Kind
    let text: String
}

/// The app's single source of truth. Every value is read back from the
/// database after an action, so a relaunch shows exactly the same state.
@MainActor @Observable
final class AppModel {
    private(set) var services: Services?
    private(set) var bootError: String?
    var section: Section = .watershed
    var banner: Banner?

    var settings = AppSettings(explanationLevel: .detailed, projectRoots: ["~/Code"], integrationRef: "origin/main", lakeThresholdGB: 5, tzName: TimeZone.current.identifier)
    // `primary`, `scan`, `targets`, `runItems`, `settled` and `settings` feed the
    // stored `terrain`: whoever writes them must call rebuildTerrain() (COUPLING).
    private(set) var primary: VolumeInfo?
    private(set) var volumes: [VolumeInfo] = []
    private(set) var scan: Scan?
    private(set) var targets: [Target] = []
    var scope: Set<TargetCategory> = Set(TargetCategory.scannable)
    var filterCategory: TargetCategory?
    var filterSafety: Classification?
    var filterConfidence: Confidence?
    /// Project build output whose project has not changed for at least this many days (T-016).
    var filterIdleDays: Int?
    /// The age overlay (T-041): rivers untouched for months read as still, overgrown water.
    var showAge = false { didSet { rebuildTerrain() } }

    private(set) var run: CleanupRun?
    private(set) var runItems: [RunItem] = []
    /// Later measurements of free space after each run (T-014), by run id.
    private(set) var settles: [String: [Cleanup.Remeasure]] = [:]
    /// The local snapshots the latest scan saw; nil when they could not be listed (T-011).
    private(set) var snapshots: [LocalSnapshot]?
    private var settleScheduler: SettleScheduler?
    private var backgroundWork: BackgroundWork?
    /// The latest folder walk (T-012), its folders when one finished, and the running task.
    /// The reading guard (T-024): while the pointer is over the list or the map
    /// labels, and for a second after, map changes the owner did not cause
    /// wait. Changes within 10 s of an owner action (Scan, Confirm, a
    /// selection) always play at once.
    private(set) var holdMapChanges = false
    /// C8 (T-078): the shape key of the last field the map has drawn, and the
    /// scan whose rows arrive staggered (the owner's own, not the first ever,
    /// not while the reading guard holds). Rows show once the map has drawn
    /// the same data, so list and map arrive together.
    private(set) var readyFieldKey: String?
    private(set) var staggerScanId: String?
    private var armFallback = false
    /// Rows may show: the map has drawn this data (or could not draw at all).
    var rowsArmed: Bool { armFallback || readyFieldKey == terrain.shapeKey || terrain.sources.isEmpty }
    func fieldReady(_ key: String) { if key != readyFieldKey { readyFieldKey = key } }

    /// Sources new since the owner's previous scan (T-028), and the scan that was compared.
    private(set) var newSources: Set<String> = []
    private var diffedScanId: String?
    private var reading = false
    private var lastOwnerAction = Date.distantPast
    /// The holding area (T-040): items held from cleanups, and what it keeps.
    private(set) var held: [Holding.Item] = []
    /// T-063: targets that grew back after an earlier cleanup, by target id.
    private(set) var regrowth: [String: Regrowth.Estimate] = [:]
    private(set) var walk: SpaceWalk.Walk?
    private(set) var walkEntries: [Reconcile.WalkEntry]?
    private var walkTask: Task<Void, Never>?
    private let walkCancel = CancelFlag()
    /// Items of this scan a cleanup already dealt with (Cleanup.settled): shown as done, never selectable.
    private(set) var settled: [String: RunItem] = [:]
    /// Locations the latest scan could not fully read (Scanner.coverage, gaps only).
    private(set) var coverageGaps: [Coverage] = []
    var reviewRunId: String?
    private(set) var reviewRun: CleanupRun?
    private(set) var reviewItems: [RunItem] = []
    var showReport = false
    /// The run has finished and its report is waiting for the map to settle
    /// (D-15). Any click or key in the window presents it at once.
    private(set) var reportPending = false
    private var reportTask: Task<Void, Never>?
    var showList = true
    /// In a compact window the list starts collapsed to one line.
    var compactListExpanded = false
    static let compactWidth: CGFloat = 1000, compactHeight: CGFloat = 680

    static func isCompact(_ size: CGSize) -> Bool { size.width < compactWidth || size.height < compactHeight }

    /// The part of the window covered by floating controls; the map is fitted into the rest.
    /// Compact windows fill the whole window instead (see StageTransform.fillAmount).
    func mapInsets(for size: CGSize) -> EdgeInsets {
        guard section == .watershed, !Self.isCompact(size) else { return EdgeInsets(top: 48, leading: 0, bottom: 56, trailing: 0) }
        return EdgeInsets(top: 72, leading: 56, bottom: 80, trailing: showList ? 410 : 0)
    }
    func mapFills(_ size: CGSize) -> Bool { section != .watershed || Self.isCompact(size) }

    // MARK: Map zoom (StageTransform)

    /// Zoom and pan of the Watershed map; 1 and zero is the overview. Other
    /// sections show the overview behind their scrim, so leaving Watershed
    /// zooms out and coming back returns here.
    var mapZoom: CGFloat = 1
    var mapPan: CGPoint = .zero
    /// The map's view size, for zooming from the menu (about the centre).
    var mapSize: CGSize = .zero
    /// The 3D camera's turn and tilt (ADR-0003; MapCamera).
    var mapHeading: Float = 0
    var mapPitch: Float = MapCamera.defaultPitch
    /// Field heights for standing labels on the 3D ground (one copy per bake).
    var mapHeights: HeightGrid? {
        didSet {
            #if DEBUG || KOSA_TEST_HOOKS
            // -KosaFallProbe: print the ground's height along the waterfall's river.
            if ProcessInfo.processInfo.arguments.contains("-KosaFallProbe"), let g = mapHeights, let w = waterfall {
                for u in stride(from: Float(-60), through: 80, by: 4) {
                    let p = w.lip + w.dir * u
                    FileHandle.standardError.write(Data(String(format: "FALLPROBE u=%5.0f h=%.4f world=%6.1f\n", u, g.smoothHeight(at: p), (g.smoothHeight(at: p) - MapCamera.datum) * MapCamera.verticalScale).utf8))
                }
                FileHandle.standardError.write(Data(String(format: "FALLPROBE drop=%.4f width=%.1f throw=%.1f pool=%.1f\n", w.drop, w.width, w.throwLength, w.poolRadius).utf8))
                let c = SIMD2(Float(BasinLayout.sea.cx), Float(BasinLayout.sea.cy)), r = Float(BasinLayout.sea.r)
                FileHandle.standardError.write(Data(String(format: "FALLPROBE item=%@ along=%.2f lip=(%.0f,%.0f) d=%.2f pool d=%.2f\n", w.sourceId, w.along, w.lip.x, w.lip.y,
                    simd_length(w.lip - c) / r, simd_length(w.poolCentre - c) / r).utf8))
            }
            #endif
        }
    }
    var effectiveZoom: CGFloat { section == .watershed ? mapZoom : 1 }
    var effectivePan: CGPoint { section == .watershed ? mapPan : .zero }
    var effectiveHeading: Float { section == .watershed ? mapHeading : 0 }
    var effectivePitch: Float { section == .watershed ? mapPitch : MapCamera.defaultPitch }

    private func mapCamera(_ size: CGSize) -> MapCamera {
        MapCamera(size: size, insets: mapInsets(for: size), zoom: mapZoom, pan: mapPan, heading: mapHeading, pitch: mapPitch,
                  groundHeight: MapCamera.groundHeight(pan: mapPan, heights: mapHeights))
    }
    func turnMap(by radians: Float) { guard section == .watershed else { return }; mapHeading = (mapHeading + radians).truncatingRemainder(dividingBy: 2 * .pi) }
    func tiltMap(by radians: Float) { guard section == .watershed else { return }; mapPitch = min(MapCamera.pitchRange.upperBound, max(MapCamera.pitchRange.lowerBound, mapPitch + radians)) }

    private func mapTransform(_ size: CGSize) -> StageTransform {
        StageTransform(size: size, insets: mapInsets(for: size), fillAmount: mapFills(size) ? 1 : 0, zoom: mapZoom, pan: mapPan)
    }
    /// Pinch, ⌘-scroll or a menu command: zoom about a view point.
    func zoomMap(by factor: CGFloat, about anchor: CGPoint? = nil, size: CGSize? = nil) {
        let size = size ?? mapSize
        guard section == .watershed, size.width > 0 else { return }
        if MapMode.threeD {
            let cam = mapCamera(size)
            if let anchor { (mapZoom, mapPan) = cam.zoomed(by: factor, toward: anchor) } else { mapZoom = cam.zoomed(by: factor) }
            return
        }
        let tf = mapTransform(size)
        let z = tf.zoomed(by: factor, about: anchor ?? tf.freeCentre)
        if z.zoom != mapZoom || z.pan != mapPan { mapZoom = z.zoom; mapPan = z.pan }
    }
    /// A drag or two-finger scroll, in view points.
    func panMap(by delta: CGSize, size: CGSize? = nil) {
        let size = size ?? mapSize
        if MapMode.threeD { guard section == .watershed, size.width > 0 else { return }; mapPan = mapCamera(size).panned(by: delta); return }
        guard section == .watershed, mapZoom > 1, size.width > 0 else { return }
        let p = mapTransform(size).panned(by: delta)
        if p != mapPan { mapPan = p }
    }
    func resetMapZoom() { mapZoom = 1; mapPan = .zero; mapHeading = 0; mapPitch = MapCamera.defaultPitch }
    /// Close up on a stage point (the overview's centre is the stage's centre).
    func zoomMap(to stage: SIMD2<Float>, zoom: CGFloat) {
        let pan = CGPoint(x: CGFloat(stage.x) - BasinLayout.stage.width / 2, y: CGFloat(stage.y) - BasinLayout.stage.height / 2)
        if MapMode.threeD { mapZoom = min(MapCamera.maxZoom, max(1, zoom)); mapPan = pan; return }
        let c = StageTransform.clamped(zoom: zoom, pan: pan)
        mapZoom = c.zoom; mapPan = c.pan
    }
    /// Where the waterfall is, and whose it is (Waterfall.swift).
    var waterfall: Waterfall? {
        let layout = BasinLayout(sources: terrain.sources, lakeThreshold: terrain.lakeThreshold)
        return Waterfall.place(layout: layout, geometry: RiverGeometry(layout: layout))
    }
    /// Double-click: close up on that spot, or back to the overview.
    func toggleMapZoom(at anchor: CGPoint, size: CGSize? = nil) {
        if mapZoom > 1.05 { resetMapZoom() } else { zoomMap(by: 3.5, about: anchor, size: size) }
    }

    private(set) var worktreeScanId: String?
    private(set) var audits: [WorktreeAudit] = []
    private(set) var history: [CleanupRun] = []
    private(set) var scanHistory: [Scan] = []
    private(set) var startupItems: [StartupItem] = []
    private(set) var changes: [OptimizationChange] = []
    private(set) var excluded: Set<String> = []
    var monitor = MonitorSettings(enabled: false, intervalMinutes: 360, lowSpaceBytes: 25_000_000_000, quietStart: "22:00", quietEnd: "07:00", tzName: TimeZone.current.identifier, armed: true)
    private(set) var monitorRuns: [MonitorRun] = []
    private(set) var agentStatus = "Not installed"
    /// Whether Kośarakṣaka can read what it scans (KosaCore Access).
    private(set) var access: AccessStatus = .unknown
    private(set) var accessResults: [AccessResult] = []
    private(set) var busy: String?

    private var poller: Task<Void, Never>?

    var isSandbox: Bool { services?.config.mode == .sandbox }

    // MARK: Boot

    func boot() {
        bootError = nil
        do {
            #if DEBUG || KOSA_TEST_HOOKS
            // Debug only: `-KosaFailBoot` makes the first start fail, to test Try Again.
            if ProcessInfo.processInfo.arguments.contains("-KosaFailBoot") && !Self.failedOnce {
                Self.failedOnce = true
                throw KosaError("boot_failed", "the test asked the first start to fail")
            }
            #endif
            let config = try Self.configuration()
            services = try Services.boot(config)
            #if DEBUG || KOSA_TEST_HOOKS
            Self.applyDebugAccess(services)
            // Debug only: `-KosaReviewTTL <seconds>` shortens how long a review stays valid.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-KosaReviewTTL"), i + 1 < args.count, let ttl = Double(args[i + 1]) { Cleanup.draftTTL = ttl }
            Self.applyDebugLaunchd(services)
            #endif
            KosaTips.configure(sandbox: services?.config.mode == .sandbox)
            refreshAll()
            refreshAccess()
            followMacTimeZone()
            if let s = services {
                let settle = SettleScheduler(services: s)
                settle.onChange = { [weak self] in self?.refreshAll() }
                settle.start()
                settleScheduler = settle
                let work = BackgroundWork(services: s)
                work.onChange = { [weak self] in self?.refreshAll() }
                work.update(monitor)
                backgroundWork = work
                reregisterAgentIfUpdated(s)
            }
            NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { NSTimeZone.resetSystemTimeZone(); self?.followMacTimeZone() }
            }
            Task { await refreshVolumes() }
            #if DEBUG || KOSA_TEST_HOOKS
            // Debug only: start with a finished scan (UI tests, screenshots).
            if ProcessInfo.processInfo.arguments.contains("-KosaSeedHistory"), let s = services {
                Task { try? await SandboxBuilder.seedHistory(s); self.refreshAll() }
            }
            if ProcessInfo.processInfo.arguments.contains("-KosaAutoScan"), scan == nil, let s = services {
                let id = try Scanner.create(s, categories: TargetCategory.scannable, projectRoots: settings.projectRoots, idempotencyKey: ID.key())
                Task {
                    await Scanner.run(s, scanId: id); self.refreshAll(); await self.refreshVolumes()
                    // Debug only: select every safe item (screenshots of the selected map).
                    if ProcessInfo.processInfo.arguments.contains("-KosaSelectSafe") { self.selectAllSafe() }
                    // Debug only: also clean every safe item (screenshots of the drained map).
                    if ProcessInfo.processInfo.arguments.contains("-KosaAutoClean") {
                        self.selectAllSafe(); self.review(); self.refreshAll(); self.confirmReview()
                    }
                }
            }
            #endif
            startPollingIfNeeded()
        } catch {
            bootError = "Kośarakṣaka could not open its data: \(error.localizedDescription)"
        }
    }

    #if DEBUG || KOSA_TEST_HOOKS
    private static var failedOnce = false
    #endif

    static func configuration() throws -> KosaConfig {
        #if DEBUG || KOSA_TEST_HOOKS
        // Debug builds only: run against a sandbox home (used by the UI tests and for development).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-KosaSandbox"), i + 1 < args.count {
            let root = args[i + 1]
            let reset = args.contains("-KosaSandboxReset")
            if reset || !FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent("home/.kosa-sandbox.json")) {
                try SandboxBuilder.build(root: root, scale: 1)
            }
            return .sandbox(root: root)
        }
        // Hosting unit tests (AppTests): never touch the real home folder.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil {
            let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-apptests-\(ProcessInfo.processInfo.processIdentifier)")
            try SandboxBuilder.build(root: root, scale: 1)
            return .sandbox(root: root)
        }
        #endif
        return .standard()
    }

    /// Checked at launch and again whenever the app becomes active, so a grant
    /// made in System Settings is seen as soon as the owner comes back. Only the
    /// locations Kośarakṣaka scans are opened, once each; nothing is read.
    func refreshAccess() {
        guard let s = services else { return }
        let checked = Access.check(s, projectRoots: settings.projectRoots)
        // Assigned only on change: Diagnostics re-checks every 2 s, and an equal
        // assignment would still redraw every view that reads these. Animations
        // are scoped to `access` (T-079, T-087); an equal assignment must not
        // restart them. Keep this guard even if @Observable skips equal values.
        if access != checked.status { access = checked.status }
        if accessResults != checked.results { accessResults = checked.results }
    }

    #if DEBUG || KOSA_TEST_HOOKS
    /// Debug only: `-KosaAccess denied|granted|unknown` scripts the sandbox probe
    /// for UI tests. "denied" refuses every location, "unknown" hides them all.
    static func applyDebugAccess(_ s: Services?) {
        let args = ProcessInfo.processInfo.arguments
        guard let s, s.config.mode == .sandbox, let i = args.firstIndex(of: "-KosaAccess"), i + 1 < args.count else { return }
        let scripted: [String: String]? = ["denied": ["*": "eperm"], "unknown": ["*": "missing"]][args[i + 1]]
        try? SandboxStore(home: s.config.home).update { $0.access = scripted }
    }

    /// `-KosaFailStartupToggle`: the sandbox refuses every startup change.
    static func applyDebugLaunchd(_ s: Services?) {
        guard let s, s.config.mode == .sandbox else { return }
        let fail = ProcessInfo.processInfo.arguments.contains("-KosaFailStartupToggle")
        try? SandboxStore(home: s.config.home).update { $0.launchd.failChanges = fail ? true : nil }
    }
    #endif

    // MARK: Refresh (always from the database)

    /// Re-reads everything. Each property is assigned only when its value
    /// changed: this runs twice a second during a scan or cleanup, and an equal
    /// assignment would still re-render every view that reads it.
    func refreshAll() {
        guard let s = services else { return }
        do {
            set(\.settings, try SettingsStore.load(s.db))
            let scan = try Scanner.latest(s.db)
            set(\.scan, scan)
            set(\.targets, try scan.map { try Scanner.targets(s.db, scanId: $0.id) } ?? [])
            // T-028: a scan the owner ran in this session, compared with the one before.
            // The first refresh only records the scan (nothing is new at launch).
            if let scan, scan.status == "succeeded", scan.id != diffedScanId {
                if diffedScanId != nil, scan.trigger == "user", let prev = try Scanner.previous(s.db, before: scan.id) {
                    set(\.newSources, try Scanner.diff(s.db, from: prev.id, to: scan.id).new)
                    if !holdMapChanges { set(\.staggerScanId, scan.id) }
                } else { set(\.newSources, []) }
                diffedScanId = scan.id
                // If the map cannot draw (no GPU), rows still show after a second.
                armFallback = false
                Task { try? await Task.sleep(for: .seconds(1)); self.armFallback = true }
            } else if diffedScanId == nil {
                diffedScanId = scan?.id ?? ""
                Task { try? await Task.sleep(for: .seconds(1)); self.armFallback = true }
            }
            let run = try Cleanup.active(s.db) ?? Cleanup.history(s.db, limit: 1).first.flatMap { $0.scanId == scan?.id ? $0 : nil }
            set(\.run, run)
            set(\.runItems, try run.map { try Cleanup.items(s.db, runId: $0.id) } ?? [])
            set(\.settled, try scan.map { try Cleanup.settled(s.db, scanId: $0.id) } ?? [:])
            set(\.coverageGaps, try scan.map { try Scanner.coverage(s.db, scanId: $0.id).filter(\.isGap) } ?? [])
            set(\.history, try Cleanup.history(s.db))
            set(\.settles, try Cleanup.remeasuresByRun(s.db))
            set(\.walk, try SpaceWalk.latest(s.db))
            set(\.held, try Holding.items(s.db, state: "held"))
            set(\.regrowth, try scan.flatMap { $0.status == "succeeded" ? try Regrowth.estimates(s.db, scan: $0) : nil } ?? [:])
            set(\.walkEntries, try SpaceWalk.latestEntries(s.db))
            set(\.snapshots, try scan.flatMap { try Scanner.snapshots(s.db, scanId: $0.id) })
            set(\.scanHistory, try Scanner.history(s.db))
            if let wt = try Scanner.latest(s.db, kind: "worktree") { set(\.worktreeScanId, wt.id); set(\.audits, try Worktrees.audits(s.db, scanId: wt.id)) }
            set(\.startupItems, try Optimize.latestStartupItems(s.db))
            set(\.changes, try Optimize.recentChanges(s.db))
            set(\.excluded, try Optimize.excludedPaths(s.db))
            set(\.monitor, try Monitor.settings(s.db))
            set(\.monitorRuns, try Monitor.recentRuns(s.db))
            if let id = reviewRunId { set(\.reviewRun, try Cleanup.run(s.db, id)); set(\.reviewItems, try Cleanup.items(s.db, runId: id)) }
            set(\.agentStatus, agentStatusText())
        } catch { show(.error, "Could not read your data: \(error.localizedDescription)") }
        // T-064: what the tips' rules read.
        KosaTips.hasScanned = scan?.status == "succeeded"
        KosaTips.hasCleaned = !history.isEmpty
        KosaTips.scans = scanHistory.filter { $0.status == "succeeded" || $0.status == "archived" }.count
        KosaTips.running = (run.map { !$0.isFinished } ?? false) || scan?.isActive == true
        // COUPLING (ordering, inside AppModel): see rebuildTerrain().
        rebuildTerrain()
    }

    func refreshVolumes() async {
        guard let s = services else { return }
        set(\.primary, try? await s.volumes.primary())
        set(\.volumes, (try? await s.volumes.mounted()) ?? [])
        // COUPLING (ordering, inside AppModel): see rebuildTerrain().
        rebuildTerrain()
    }

    /// Assigns only on change, so observers of an unchanged value are not woken.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    /// While a scan or cleanup is in progress, re-read it twice a second.
    func startPollingIfNeeded() {
        guard poller == nil, scan?.isActive == true || (run.map { !$0.isFinished } ?? false) else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                let wasRunning = self.run.map { !$0.isFinished } ?? false
                self.refreshAll()
                // Before the await: the finished state and the pending report land in one update.
                if wasRunning, let r = self.run, r.isFinished { self.finishRun(r) }
                await self.refreshVolumes()
                let active = self.scan?.isActive == true || (self.run.map { !$0.isFinished } ?? false)
                if !active { self.poller = nil; return }
            }
        }
    }

    /// The run has finished. The announcement and the finished state are
    /// immediate; only the report's presentation waits for the map (D-15).
    ///
    /// COUPLED, timing (C2): the wait is DataAnimation.settleDuration for this
    /// run's drying fronts and the sea's move, the same functions the renderer
    /// animates with; both start in this same poll (refreshVolumes moved the
    /// free space). There is no callback from the renderer by design (ADR-0002
    /// §2.10); if the renderer stops taking its timing from DataAnimation, the
    /// report lands mid-tide. Other side: Sources/App/Terrain/DataAnimation.swift.
    private func finishRun(_ r: CleanupRun) {
        announce("Cleanup finished. \(Bytes.format(r.verifiedBytes)) verified.")
        let fronts = runItems.filter { $0.outcome == "removed" || $0.outcome == "held" }.map(\.estimatedBytes)
        let settle = DataAnimation.settleDuration(frontBytes: fronts, freed: r.freeDeltaNow ?? r.verifiedBytes ?? 0)
        let delay = Self.reportDelay(policy: MotionPolicy.current, reduceMotion: MotionPolicy.reduceMotionNow, settle: settle)
        reportTask?.cancel()
        guard delay > 0 else { showReport = true; return }
        reportPending = true
        reportTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.presentReportNow()
        }
    }

    /// Presents a waiting report at once (a click or key press during the wait).
    func presentReportNow() {
        guard reportPending else { return }
        reportTask?.cancel(); reportTask = nil
        reportPending = false
        showReport = true
    }

    /// How long the report waits after a run finishes (D-15): until the sea has
    /// settled, never longer than `reportDelayCap`; at once under Reduce Motion
    /// or the instant test policy, where the map does not animate.
    nonisolated static func reportDelay(policy: MotionPolicy, reduceMotion: Bool, settle: Double) -> Double {
        if policy != .system || reduceMotion { return 0 }
        return min(max(0, settle), reportDelayCap)
    }
    /// D-15, decided 2026-10-12: at most 3 s.
    nonisolated static let reportDelayCap: Double = 3

    func show(_ kind: Banner.Kind, _ text: String) { banner = Banner(kind: kind, text: text); announce(text) }

    /// Speaks asynchronous results to VoiceOver.
    func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }

    private func perform(_ label: String, _ body: @escaping @Sendable (Services) async throws -> Void) {
        guard let s = services else { return }
        busy = label
        Task {
            do { try await body(s) } catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
            busy = nil
            refreshAll()
            await refreshVolumes()
            startPollingIfNeeded()
        }
    }

    // MARK: Watershed

    var visibleTargets: [Target] {
        targets.filter { t in
            (filterCategory == nil || t.category == filterCategory || (filterCategory == .protected && t.classification == .protected))
            && (filterSafety == nil || t.classification == filterSafety)
            && (filterConfidence == nil || t.confidence == filterConfidence)
            && (filterIdleDays.map { days in (t.projectIdleDays() ?? -1) >= days } ?? true)
        }
    }
    var selectedTargets: [Target] { targets.filter(\.selected) }
    var selectedBytes: Int64 { selectedTargets.reduce(0) { $0 + $1.sizeBytes } }

    /// What the map shows. Stored, not computed, so a poll that changed nothing
    /// does not re-render the map and its labels.
    private(set) var terrain = TerrainModel(sources: [], free: 0, total: 1, lakeThreshold: 5_000_000_000)
    /// Targets by id, for the map's labels; rebuilt with `terrain`.
    private(set) var targetsById: [String: Target] = [:]

    /// COUPLING (ordering, inside AppModel): `terrain` is derived from `targets`,
    /// `settled`, `runItems`, `primary`, `scan` and `settings`. Any new writer of
    /// those must call rebuildTerrain() afterwards, or the map shows stale facts.
    /// Today they are written only in refreshAll() and refreshVolumes(), which both
    /// end with this call. A computed property would avoid the ordering, but it
    /// re-renders the map on every 500 ms poll (T-070).
    private func rebuildTerrain() {
        var t = Self.terrain(targets: targets, settled: settled, runItems: runItems, primary: primary, scan: scan, settings: settings)
        t.holdChanges = holdMapChanges
        t.newSources = newSources
        t.showAge = showAge
        set(\.terrain, t)
        if targetsById.count != targets.count || targets.contains(where: { targetsById[$0.id] != $0 }) {
            targetsById = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        }
    }

    /// The pointer entered or left something the owner reads (list rows, labels).
    func setReading(_ on: Bool) {
        reading = on
        if on { updateHold(); return }
        Task { try? await Task.sleep(for: .seconds(1)); if !self.reading { self.updateHold() } }
    }

    /// Records an action whose map changes should play at once.
    func ownerActed() { lastOwnerAction = Date(); updateHold() }

    private func updateHold() {
        let hold = reading && Date().timeIntervalSince(lastOwnerAction) > 10
        if hold != holdMapChanges { holdMapChanges = hold; rebuildTerrain() }
    }

    static func terrain(targets: [Target], settled: [String: RunItem], runItems: [RunItem], primary: VolumeInfo?, scan: Scan?, settings: AppSettings) -> TerrainModel {
        // A held item has left its place (T-040): on the map its river has dried.
        var outcome = settled.mapValues { $0.outcome == "removed" || $0.outcome == "held" ? "removed" : "skipped" }
        for i in runItems { if let t = i.targetId { outcome[t] = i.outcome } }
        let sources = targets.map { t -> MapSource in
            let state: MapSource.State
            switch outcome[t.id] {
            case "removed", "held": state = .removed
            case "failed": state = .failed
            case "running": state = .running
            case "skipped": state = .skipped
            default: state = t.selected ? .selected : .idle
            }
            return MapSource(id: t.id, name: t.shortName, bytes: t.sizeBytes, kind: MapSource.Kind(rawValue: t.classification.rawValue) ?? .protected,
                             single: t.isSingleFile, category: t.category.rawValue, path: t.displayPath, tool: t.ownerTool, rejected: t.isRejectedLink, state: state,
                             project: t.projectRoot, ageDays: Stamp.parse(t.newestMtime).map { Int(Date().timeIntervalSince($0) / 86400) })
        }
        return TerrainModel(sources: sources, free: primary?.free ?? scan?.volumeFree ?? 0, total: primary?.total ?? scan?.volumeTotal ?? 1,
                            lakeThreshold: Int64(settings.lakeThresholdGB * 1e9),
                            purgeable: primary.flatMap { p in p.availableIfPurged.map { max(0, $0 - p.free) } } ?? 0)
    }

    func startScan() {
        ownerActed()
        let cats = Array(scope), roots = settings.projectRoots
        guard !cats.isEmpty else { show(.warning, "Choose at least one kind of location to scan."); return }
        perform("Scanning") { s in
            let id = try Scanner.create(s, categories: cats, projectRoots: roots, idempotencyKey: ID.key())
            Task.detached { await Scanner.run(s, scanId: id) }
        }
    }

    func setSelected(_ ids: [String], _ selected: Bool) {
        ownerActed()
        guard let s = services, let scan else { return }
        do { try Scanner.setSelected(s, scanId: scan.id, targetIds: ids, selected: selected); refreshAll() }
        catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
    }

    func toggle(_ t: Target) { setSelected([t.id], !t.selected) }

    /// Selects every safe item (what most people mean by "clean up").
    func selectAllSafe() { setSelected(Selection.safeDefaults(targets, settled: Set(settled.keys)), true) }

    func review() {
        guard let s = services, let scan else { return }
        do {
            reviewRunId = try Cleanup.createDraft(s, scanId: scan.id, idempotencyKey: ID.key())
            refreshAll()
        } catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
    }

    /// Marks the open review expired once its time is up (the sheet asks at
    /// that moment), so the owner sees why Confirm is no longer possible.
    func checkReviewExpiry() {
        guard let s = services, let run = reviewRun else { return }
        if (try? Cleanup.expireIfStale(s.db, run))?.status != run.status { refreshAll() }
    }

    func cancelReview() {
        if let s = services, let id = reviewRunId { try? Cleanup.cancel(s, runId: id) }
        reviewRunId = nil; reviewRun = nil; reviewItems = []
        refreshAll()
    }

    /// The confirmation boundary: the exact reviewed plan, plus macOS owner
    /// authentication when the run holds anything that is not "safe"
    /// (Cleanup.requiresOwnerAuthentication).
    func confirmReview() {
        ownerActed()
        guard let id = reviewRunId, let hash = reviewRun?.planHash else { return }
        let total = Bytes.format(reviewRun?.estimatedBytes ?? 0)
        perform("Cleaning") { s in
            if try Cleanup.requiresOwnerAuthentication(s.db, runId: id) {
                try await s.authenticator.confirm(reason: "remove \(total), including items marked for review")
            }
            _ = try Cleanup.confirm(s, runId: id, planHash: hash)
            Task.detached { await Cleanup.execute(s, runId: id) }
        }
        reviewRunId = nil
    }

    func stopRun() {
        guard let s = services, let r = run else { return }
        try? Cleanup.requestStop(s, runId: r.id)
        show(.info, "The cleanup will stop after the current item.")
    }

    func archiveScan() {
        guard let s = services, let scan else { return }
        do { try Scanner.archive(s, scanId: scan.id); refreshAll() } catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
    }

    /// Writes only. COUPLING: the process never materialises iCloud-only files
    /// (Services.boot); a change that reads user files here must allow for it.
    func exportReport(_ run: CleanupRun) {
        guard let s = services, let items = try? Cleanup.items(s.db, runId: run.id) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "kosarakshaka-cleanup-\(run.id.prefix(10)).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Cleanup.csv(run, items, remeasures: settles[run.id] ?? []).write(to: url, atomically: true, encoding: .utf8); show(.success, "Report saved.") }
        catch { show(.error, "The report could not be saved: \(error.localizedDescription)") }
    }

    // MARK: Worktrees

    func auditWorktrees() {
        let roots = settings.projectRoots, ref = settings.integrationRef
        perform("Auditing worktrees") { s in
            #if DEBUG || KOSA_TEST_HOOKS
            // Debug only: `-KosaSlowAudit <seconds>` makes the audit slow, to test the loading indicator.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-KosaSlowAudit"), i + 1 < args.count, let secs = Double(args[i + 1]) { try await Task.sleep(for: .seconds(secs)) }
            #endif
            let repos = Worktrees.discoverRepos(s, roots: roots)
            guard !repos.isEmpty else { throw KosaError("no_repos", "No git repositories were found in your project folders. Add folders in Settings.") }
            _ = try await Worktrees.audit(s, repos: repos.map { PathSafety.display($0, home: s.config.home) }, integrationRef: ref, idempotencyKey: ID.key())
        }
    }

    func removeWorktree(_ audit: WorktreeAudit, typed: String) {
        perform("Removing worktree") { s in
            try await s.authenticator.confirm(reason: "remove the worktree folder for \(audit.branch ?? "this branch")")
            let runId = try await Worktrees.remove(s, auditId: audit.id, typedBranch: typed, idempotencyKey: ID.key())
            if let r = try Cleanup.run(s.db, runId), r.status != "succeeded" {
                let msg = try Cleanup.items(s.db, runId: runId).first?.errorMessage ?? "It was left in place."
                throw KosaError("worktree_kept", msg)
            }
        }
    }

    // MARK: Holding (T-040)

    func restoreHeld(_ runItemId: String) {
        guard let s = services else { return }
        do { try Holding.restore(s, runItemId: runItemId); refreshAll(); show(.success, "Put back where it was.") }
        catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
    }

    /// Purges held items for good; Holding.purge asks for the owner's password or Touch ID first.
    func purgeHeld(_ ids: [String]) {
        perform("Purging held items") { s in
            let freed = try await Holding.purge(s, runItemIds: ids)
            await MainActor.run { self.show(.success, "Purged. \(Bytes.format(freed)) freed.") }
        }
    }

    // MARK: Folders from outside (T-043)

    /// Folders offered by the Services menu or a Dock drop, waiting for the
    /// owner's confirmation (ContentView asks). Only valid project folders.
    var proposedFolders: [String] = []

    /// T-043: the path Quick Look shows (Space bar). Never a target holding
    /// files kept only in iCloud: Quick Look runs in another process, outside
    /// this app's no-download policy (Services.boot), and could download them.
    var quickLook: URL?
    func preview(_ t: Target) {
        guard t.targetType == "path", t.reasonCode != "cloud_placeholder" else { return }
        quickLook = URL(fileURLWithPath: t.canonicalPath)
    }
    func revealInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }

    func proposeProjectFolders(_ paths: [String]) {
        let home = services?.config.home ?? NSHomeDirectory()
        let roots = paths.compactMap { FolderIntake.projectRoot($0, home: home) }.filter { !settings.projectRoots.contains($0) }
        if roots.isEmpty { show(.warning, "Only folders inside your home folder (not in iCloud or cloud storage) can be added as project folders."); return }
        proposedFolders = roots
        NSApp.activate()
    }

    func acceptProposedFolders() {
        var next = settings; next.projectRoots += proposedFolders.filter { !next.projectRoots.contains($0) }
        proposedFolders = []
        if let reason = applySettings(next) { show(.warning, reason) } else { show(.success, "Added. The next scan looks there.") }
    }

    // MARK: Space (T-012)

    /// The reconciliation buckets for the latest scan and volume.
    var spaceBuckets: [Reconcile.Bucket]? {
        guard let v = primary else { return nil }
        return Reconcile.buckets(volume: v, accounted: Reconcile.accounted(targets), coverage: coverageGaps, snapshots: snapshots, walk: walkEntries,
                                 held: held.reduce(0) { $0 + $1.bytes })
    }

    /// Owner-started folder measurement (D-6 b): sizes only, cancellable.
    func measureFolders() {
        guard let s = services, walkTask == nil else { return }
        do {
            let id = try SpaceWalk.start(s)
            walkCancel.reset()
            let flag = walkCancel
            refreshAll()
            walkTask = Task {
                let poll = Task { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)); self.refreshAll() } }
                await Task.detached(priority: .utility) { await SpaceWalk.run(s, walkId: id, cancelled: { flag.isSet }) }.value
                poll.cancel()
                self.walkTask = nil
                self.refreshAll()
            }
        } catch let e as KosaError { show(.warning, e.message) } catch { show(.error, error.localizedDescription) }
    }

    func cancelMeasureFolders() { walkCancel.set() }

    /// D-7: snapshots are listed only; Disk Utility is where they are managed.
    func openDiskUtility() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.DiskUtility") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: Optimise

    func auditStartup() { perform("Reading startup items") { s in _ = try await Optimize.auditStartupItems(s) } }
    func setStartup(_ item: StartupItem, disabled: Bool) { perform("Updating \(item.label)") { s in try await Optimize.toggle(s, itemId: item.id, disable: disabled, idempotencyKey: ID.key()) } }
    func setExcluded(_ t: Target, _ exclude: Bool) {
        perform(exclude ? "Excluding from backups" : "Including in backups") { s in _ = try await Optimize.setExclusions(s, targetIds: [t.id], exclude: exclude, idempotencyKey: ID.key()) }
    }

    // MARK: Monitor

    /// T-045: Kośarakṣaka Monitor, the login item at Contents/Library/LoginItems
    /// (Sources/Monitor). COUPLED: the identifier is its bundle identifier in
    /// project.yml (KosaMonitor target).
    private var agent: SMAppService { SMAppService.loginItem(identifier: "app.kosarakshaka.app.monitor") }

    /// The 0.2 launch agent (a bare tool that could not post notifications,
    /// T-009). An upgraded app unregisters it once; nothing registers it again.
    private func retireOldAgent() {
        let old = SMAppService.agent(plistName: "app.kosarakshaka.monitor.plist")
        if old.status != .notRegistered && old.status != .notFound { try? old.unregister() }
    }

    /// The agent's registration state. The sandbox (and the debug hook
    /// `-KosaAgentStatus enabled|requiresApproval|notFound|notRegistered`)
    /// never touches the real registration.
    var agentState: SMAppService.Status {
        #if DEBUG || KOSA_TEST_HOOKS
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-KosaAgentStatus"), i + 1 < args.count {
            switch args[i + 1] { case "enabled": return .enabled; case "requiresApproval": return .requiresApproval; case "notFound": return .notFound; default: return .notRegistered }
        }
        #endif
        if isSandbox { return monitor.enabled ? .enabled : .notRegistered }
        return agent.status
    }

    /// T-044: the welcome window shows until the owner finishes or skips it.
    var needsOnboarding: Bool {
        guard let s = services else { return false }
        #if DEBUG || KOSA_TEST_HOOKS
        // The sandbox shows it only when asked (UI tests and screenshots must not be interrupted).
        if isSandbox { return ProcessInfo.processInfo.arguments.contains("-KosaWelcome") && !Onboarding.done(s.db) }
        #endif
        return !Onboarding.done(s.db)
    }
    func finishOnboarding() { if let s = services { try? Onboarding.markDone(s.db) } }

    private func agentStatusText() -> String {
        if isSandbox { return monitor.enabled ? "Installed (sandbox)" : "Not installed" }
        switch agent.status {
        case .enabled: return "Installed"
        case .requiresApproval: return "Waiting for your approval in System Settings › General › Login Items"
        case .notFound: return "Not installed"
        case .notRegistered: return "Not installed"
        @unknown default: return "Unknown"
        }
    }

    /// Applied as soon as a control changes. Only turning the monitor on or off
    /// is announced; other changes are quiet, like any macOS setting.
    func saveMonitor(_ m: MonitorSettings) {
        guard let s = services else { return }
        let switched = m.enabled != monitor.enabled
        do {
            try Monitor.save(s.db, m)
            backgroundWork?.update(m)
            if !isSandbox {
                if m.enabled && agent.status != .enabled { try agent.register() }
                if !m.enabled && agent.status == .enabled { try agent.unregister() }
            }
            refreshAll()
            if switched { show(.success, m.enabled ? "Monitoring is on. It only reads; it never removes anything." : "Monitoring is off.") }
            // Ask for notifications now, while the owner is looking, not at the first alert.
            if switched && m.enabled && !isSandbox { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) } }
        } catch let e as KosaError { show(.warning, e.message) } catch { show(.error, "The monitor could not be changed: \(error.localizedDescription)"); refreshAll() }
    }

    func checkNow() { perform("Checking now") { s in _ = await Monitor.tick(s, manual: true) } }

    /// T-062: "Snooze 1 day" from a low-space alert.
    func snoozeAlerts(now: Date = Date()) {
        guard let s = services else { return }
        try? Monitor.snooze(s.db, until: now.addingTimeInterval(86400))
    }

    /// T-045: records this build for the monitor login item, and after a new
    /// version starts with monitoring on, registers it again so the new
    /// bundle's copy runs. COUPLED with the monitor's build check (Sources/
    /// Monitor/MonitorApp.swift) through Monitor.buildFile; see the note there.
    private func reregisterAgentIfUpdated(_ s: Services) {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let previous = Monitor.recordedAppBuild(s.config)
        Monitor.recordAppBuild(s.config, build: build)
        guard !isSandbox else { return }
        retireOldAgent()
        // Also when the login item is not yet registered: an upgrade from the old agent.
        guard monitor.enabled, previous != build || agent.status != .enabled else { return }
        try? agent.unregister()
        try? agent.register()
    }

    // MARK: Settings

    /// Times follow this Mac's time zone; there is no setting for it. The zone is
    /// still stored with the settings and the monitor settings (the records it
    /// stamps on scans and runs come from there), so it is updated here at launch
    /// and whenever the Mac's zone changes. The monitor reads the Mac's clock
    /// itself for quiet hours (Monitor.inQuietHours).
    func followMacTimeZone() {
        guard let s = services else { return }
        let zone = TimeZone.current.identifier
        var changed = false
        if settings.tzName != zone { var next = settings; next.tzName = zone; changed = (try? SettingsStore.save(s.db, next)) != nil || changed }
        if monitor.tzName != zone { var next = monitor; next.tzName = zone; changed = (try? Monitor.save(s.db, next)) != nil || changed }
        if changed { refreshAll() }
    }

    /// Settings take effect as they change, like any macOS Settings window, so
    /// there is no banner on success. Returns the reason when a value is refused,
    /// for the Settings window to show beside the control.
    @discardableResult
    func applySettings(_ new: AppSettings) -> String? {
        guard let s = services else { return "Kośarakṣaka has not finished starting." }
        do { try SettingsStore.save(s.db, new); refreshAll(); refreshAccess(); return nil }
        catch let e as KosaError { return e.message } catch { return error.localizedDescription }
    }

    func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

/// A thread-safe stop flag for work running off the main actor.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
