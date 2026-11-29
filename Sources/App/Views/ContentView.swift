import SwiftUI
import QuickLook
import TipKit
import KosaCore

struct ContentView: View {
    /// T-043: the window remembers its section and whether the list shows.
    @SceneStorage("section") private var savedSection = Section.watershed.rawValue
    @SceneStorage("showList") private var savedShowList = true
    @Environment(\.openWindow) private var openWindow
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion

    var body: some View {
        @Bindable var model = model
        GeometryReader { geo in
        ZStack {
            AnimatedTerrain(model: model.terrain, insets: model.mapInsets(for: geo.size), fillAmount: model.mapFills(geo.size) ? 1 : 0,
                            zoom: model.effectiveZoom, pan: model.effectivePan, heading: model.effectiveHeading, pitch: model.effectivePitch,
                            onFieldReady: { model.fieldReady($0) },
                            onHeights: { model.mapHeights = $0 },
                            // Zoom is held back until the 3D map is approved (ADR-0003): no gestures otherwise.
                            gestures: !MapMode.threeD ? MapGestures() : MapGestures(
                                zoom: { f, at in model.zoomMap(by: f, about: at, size: geo.size) },
                                pan: { d in model.panMap(by: d, size: geo.size) },
                                toggle: { at in motion.animate(.large) { model.toggleMapZoom(at: at, size: geo.size) } },
                                turn: { model.turnMap(by: $0) },
                                tilt: { model.tiltMap(by: $0) }))
                .onGeometryChange(for: CGSize.self) { $0.size } action: { model.mapSize = $0 }
                .ignoresSafeArea()
                // Decorative for VoiceOver. Debug builds can expose it (-KosaExposePacing)
                // so UI tests can read the frame policy.
                .accessibilityHidden(!Self.exposePacing)

            // One scrim for every text section, so the map dims and brightens
            // instead of flashing as sections swap.
            Rectangle().fill(.black)
                .opacity(model.section == .watershed ? 0 : 0.62)
                .ignoresSafeArea()
                .allowsHitTesting(model.section != .watershed)
                .accessibilityHidden(true)
                #if DEBUG || KOSA_TEST_HOOKS
                .accessibilityIdentifier("section-scrim")
                #endif

            Group {
                switch model.section {
                case .watershed: WatershedView(insets: model.mapInsets(for: geo.size))
                case .space: SpaceView()
                case .worktrees: WorktreesView()
                case .history: HistoryView()
                case .optimize: OptimizeView()
                case .monitor: MonitorView()
                }
            }
            .id(model.section)
            .transition(motion.transition(.lift))

            VStack {
                TopBar()
                if let banner = model.banner {
                    BannerView(banner: banner) { model.banner = nil }
                        // A new banner is a new view: the old one leaves and the new one arrives.
                        .id(banner.id)
                        .transition(motion.transition(.rise(.top)))
                        .accessibilityIdentifier("banner")
                        #if DEBUG || KOSA_TEST_HOOKS
                        // UI tests check which transition the seam resolved.
                        .accessibilityValue("transition=\(motion.resolved(.rise(.top)).name)")
                        #endif
                }
                Spacer()
            }
            .padding(.top, 12)
            .motion(.standard, value: model.banner)

            if let error = model.bootError {
                Scrim {
                    ContentUnavailableView {
                        Label("Kośarakṣaka could not start", systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { model.boot() }.buttonStyle(.glassProminent).accessibilityIdentifier("boot-retry")
                    }
                }
                .transition(motion.transition(.fade))
            }
        }
        }
        .motion(.standard, value: model.bootError)
        .frame(minWidth: 720, minHeight: 560)
        // The window's root group: named, so assistive technology (and the
        // accessibility audit) can describe it.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Kośarakṣaka, \(model.section.rawValue)")
        .accessibilityIdentifier("window-root")
        .sheet(isPresented: Binding(get: { model.reviewRunId != nil }, set: { if !$0 { model.cancelReview() } })) { ReviewSheet() }
        // T-043: a folder from the Services menu or the Dock is added only after the owner agrees.
        .confirmationDialog("Add as a project folder?", isPresented: Binding(get: { !model.proposedFolders.isEmpty }, set: { if !$0 { model.proposedFolders = [] } })) {
            Button("Add \(model.proposedFolders.count == 1 ? "Folder" : "\(model.proposedFolders.count) Folders")") { model.acceptProposedFolders() }
        } message: {
            Text("\(model.proposedFolders.joined(separator: ", ")) will be looked at for build output and git worktrees in the next scan. Nothing is scanned now.")
        }
        // T-043: Space previews the path chosen with "Quick Look" (never for files kept only in iCloud).
        .quickLookPreview(Binding(get: { model.quickLook }, set: { model.quickLook = $0 }))
        .task {
            if model.services == nil { model.boot() }
            // T-044: the first launch opens the welcome window beside the main one (never instead of it).
            if model.needsOnboarding { openWindow(id: "welcome") }
            if let s = Section(rawValue: savedSection) { model.section = s }
            model.showList = savedShowList
        }
        .onChange(of: model.section) { _, s in savedSection = s.rawValue }
        .onChange(of: model.showList) { _, v in savedShowList = v }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshAccess()
        }
        #if DEBUG || KOSA_TEST_HOOKS
        .onAppear { Self.applyDebugWindowSize() }
        .modifier(DemoDriver())
        #endif
    }
}

extension ContentView {
    #if DEBUG || KOSA_TEST_HOOKS
    static let exposePacing = ProcessInfo.processInfo.arguments.contains("-KosaExposePacing")
    #else
    static let exposePacing = false
    #endif
}

#if DEBUG || KOSA_TEST_HOOKS
extension ContentView {
    /// Debug only: `-KosaWindowSize 760x600` lets UI tests check the compact layout.
    static func applyDebugWindowSize() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-KosaWindowSize"), i + 1 < args.count else { return }
        let parts = args[i + 1].split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return }
        DispatchQueue.main.async {
            guard let w = NSApp.windows.first(where: { $0.isVisible }) else { return }
            w.setContentSize(NSSize(width: parts[0], height: parts[1]))
        }
    }
}
#endif

/// Floating Liquid Glass navigation, free-space readout and Full Disk Access status.
struct TopBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.motion) private var motion
    @Namespace private var nav

    var body: some View {
        @Bindable var model = model
        GeometryReader { geo in
        let narrow = geo.size.width < 1000
        // Glass here samples the map. Its steady cost depends on RenderPacer
        // reaching a calm or static frame when idle (C5, RenderPacing.swift).
        // Keep shapes few and inside this container.
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 2) {
                    ForEach(Section.allCases) { s in
                        // `large`: a section switch re-fits the map, and map and labels
                        // must move on the same spring (C3, StageTransition).
                        Button { motion.animate(.large) { model.section = s } } label: {
                            Label(s.rawValue, systemImage: s.symbol)
                                .labelStyle(AnyLabelStyle(narrow ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon)))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background {
                                    // One highlight, which slides to the chosen section.
                                    if model.section == s {
                                        Capsule().fill(.white.opacity(0.18)).matchedGeometryEffect(id: "nav-sel", in: nav)
                                            #if DEBUG || KOSA_TEST_HOOKS
                                            .accessibilityElement().accessibilityAddTraits(.isStaticText).accessibilityLabel("Selected section").accessibilityIdentifier("nav-highlight")
                                            #endif
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help(s.rawValue)
                        .accessibilityLabel(s.rawValue)
                        .accessibilityIdentifier("nav-\(s.rawValue)")
                        .accessibilityAddTraits(model.section == s ? .isSelected : [])
                        // ⌘1…⌘6 live in the View menu (KosarakshakaApp), one owner per shortcut.
                    }
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)
                .popoverTip(SpaceTip(), arrowEdge: .top)

                Spacer(minLength: 8)
                if model.section == .watershed || model.primary != nil {
                    FreeSpaceReading().motionGlassID("free", in: nav).transition(motion.transition(.fade))
                        .popoverTip(TideTip(), arrowEdge: .top)
                }

                if case .notGranted(let locations) = model.access {
                    Button { model.openFullDiskAccessSettings() } label: {
                        Label("Grant Full Disk Access", systemImage: "lock.shield").padding(.horizontal, 12).padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(.orange.opacity(0.35)).interactive(), in: .capsule)
                    .motionGlassID("fda", in: nav)
                    .transition(motion.transition(.fade))
                    .help("macOS refuses \(locations.count == 1 ? "one location" : "\(locations.count) locations") Kośarakṣaka scans, so their caches cannot be measured or removed. Kośarakṣaka never reads your personal files.")
                    .accessibilityIdentifier("fda-capsule")
                }
                if model.isSandbox && !narrow {
                    Text("Sandbox").font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 6).glassEffect(.regular, in: .capsule)
                        .accessibilityIdentifier("sandbox-badge")
                }
            }
            .padding(.horizontal, 16)
            // When access is granted the capsule dissolves and its neighbours close the gap.
            .motion(.standard, value: model.access)
            .motion(.standard, value: model.primary == nil)
        }
        }
        .frame(height: 48)
    }
}

/// Icon + title when there is room, icon only (with the title kept for VoiceOver) when narrow.
struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits {
            HStack(spacing: 6) { configuration.icon; configuration.title }
            configuration.icon
        }
    }
}
