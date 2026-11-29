import MetalKit
import SwiftUI

/// Facts the map shows. The same facts are listed in the accessible sidebar.
struct TerrainModel: Equatable {
    var sources: [MapSource] = []
    var free: Int64 = 0
    var total: Int64 = 1
    var lakeThreshold: Int64 = 5_000_000_000
    /// Space macOS could purge (an estimate, T-012): drawn as a sandbar below the sea.
    var purgeable: Int64 = 0
    /// The reading guard (T-024): changes the owner did not cause wait while
    /// the owner is reading the list or the labels.
    var holdChanges = false
    /// Sources new since the owner's previous scan (T-028): their rivers run in.
    var newSources: Set<String> = []
    /// The age overlay (T-041).
    var showAge = false

    /// Identifies the map's shape: the field is rebaked when this changes.
    /// COUPLED (C8): AppModel compares the key the renderer reports when a new
    /// field is first drawn (onFieldReady) with this one to arm the list's
    /// rows; both must come from this one property.
    var shapeKey: String {
        sources.map { "\($0.id):\($0.bytes / 100_000_000):\($0.kind.rawValue):\($0.rejected)" }.joined(separator: ",") + "|\(lakeThreshold)"
    }
}

/// Maps the fixed 1440×1080 stage into the part of the view not covered by
/// floating controls (aspect fit), then zooms and pans it. The terrain
/// continues naturally beyond it.
///
/// Zoom 1 with no pan is exactly the fitted overview. `pan` moves the stage
/// point shown at the centre of the free area, in stage units, and is kept
/// inside the stage (`clamped`), so zooming out always returns to the overview.
struct StageTransform: Equatable {
    let size: CGSize
    var insets = EdgeInsets()
    /// 0 fits the stage into the free area, 1 fills it (compact windows fill,
    /// so the map never shrinks to a postage stamp). In between while a re-fit animates.
    var fillAmount: CGFloat = 0
    /// 1 is the overview; up to `maxZoom` close up.
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero

    static let maxZoom: CGFloat = 6

    init(size: CGSize, insets: EdgeInsets = EdgeInsets(), fillAmount: CGFloat, zoom: CGFloat = 1, pan: CGPoint = .zero) {
        self.size = size; self.insets = insets; self.fillAmount = fillAmount; self.zoom = zoom; self.pan = pan
    }
    init(size: CGSize, insets: EdgeInsets = EdgeInsets(), fill: Bool = false) {
        self.init(size: size, insets: insets, fillAmount: fill ? 1 : 0)
    }

    /// Stage-to-view scale of the overview (zoom 1).
    var baseScale: CGFloat {
        let w = max(1, size.width - insets.leading - insets.trailing), h = max(1, size.height - insets.top - insets.bottom)
        let fit = min(w / BasinLayout.stage.width, h / BasinLayout.stage.height), fill = max(w / BasinLayout.stage.width, h / BasinLayout.stage.height)
        return fit + (fill - fit) * fillAmount
    }
    var scale: CGFloat { baseScale * zoom }
    /// The centre of the area not covered by floating controls, in view points.
    var freeCentre: CGPoint {
        CGPoint(x: insets.leading + (size.width - insets.leading - insets.trailing) / 2, y: insets.top + (size.height - insets.top - insets.bottom) / 2)
    }
    /// The stage point at the free centre in the overview.
    private var overviewCentre: CGPoint {
        let w = size.width - insets.leading - insets.trailing, h = size.height - insets.top - insets.bottom
        let o = CGPoint(x: -(insets.leading + (w - BasinLayout.stage.width * baseScale) / 2) / baseScale, y: -(insets.top + (h - BasinLayout.stage.height * baseScale) / 2) / baseScale)
        return CGPoint(x: o.x + freeCentre.x / baseScale, y: o.y + freeCentre.y / baseScale)
    }
    /// The stage point shown at the view's top-left corner.
    var origin: CGPoint {
        let c = overviewCentre
        return CGPoint(x: c.x + pan.x - freeCentre.x / scale, y: c.y + pan.y - freeCentre.y / scale)
    }
    func point(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: (CGFloat(p.x) - origin.x) * scale, y: (CGFloat(p.y) - origin.y) * scale) }
    /// The stage point under a view point.
    func stagePoint(_ v: CGPoint) -> CGPoint { CGPoint(x: origin.x + v.x / scale, y: origin.y + v.y / scale) }

    /// Zoom and pan after scaling the zoom by `factor`, keeping the stage point
    /// under `anchor` (a view point: the pointer) where it is.
    func zoomed(by factor: CGFloat, about anchor: CGPoint) -> (zoom: CGFloat, pan: CGPoint) {
        let z = min(Self.maxZoom, max(1, zoom * factor))
        let under = stagePoint(anchor), c = overviewCentre, s = baseScale * z
        let target = CGPoint(x: under.x + (freeCentre.x - anchor.x) / s, y: under.y + (freeCentre.y - anchor.y) / s)
        return Self.clamped(zoom: z, pan: CGPoint(x: target.x - c.x, y: target.y - c.y))
    }
    /// Pan after dragging the map by `delta` view points.
    func panned(by delta: CGSize) -> CGPoint {
        Self.clamped(zoom: zoom, pan: CGPoint(x: pan.x - delta.width / scale, y: pan.y - delta.height / scale)).pan
    }
    /// The centre may move at most as far as keeps the stage's edge at the free
    /// area's edge: none at zoom 1, and the whole stage reachable close up.
    static func clamped(zoom: CGFloat, pan: CGPoint) -> (zoom: CGFloat, pan: CGPoint) {
        let z = min(maxZoom, max(1, zoom))
        let mx = (1 - 1 / z) * BasinLayout.stage.width / 2, my = (1 - 1 / z) * BasinLayout.stage.height / 2
        return (z, CGPoint(x: min(mx, max(-mx, pan.x)), y: min(my, max(-my, pan.y))))
    }
}

/// Whether the map is drawn in 3D (ADR-0003): the default since the owner
/// approved the 3D map (2026-10-12). Debug and Profile builds can still show
/// the top-down map with `-KosaMap2D`, for comparison.
enum MapMode {
    static let threeD: Bool = {
        #if DEBUG || KOSA_TEST_HOOKS
        return !ProcessInfo.processInfo.arguments.contains("-KosaMap2D")
        #else
        return true
        #endif
    }()
}

@MainActor
final class TerrainRenderer: NSObject, MTKViewDelegate, AnimationActivity {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let renderPipeline: MTLRenderPipelineState
    private let fieldPipeline: MTLComputePipelineState
    private let wetPipeline: MTLComputePipelineState
    private let litPipeline: MTLComputePipelineState
    /// The 3D map (ADR-0003): the ground grid, the sky behind it, depth.
    private var pipeline3D: MTLRenderPipelineState?
    private var skyPipeline: MTLRenderPipelineState?
    private var depthState: MTLDepthStencilState?
    private var gridIndices: MTLBuffer?
    private var gridIndexCount = 0
    /// Rivers' water surfaces (riverFragment), rebuilt with the layout.
    private var riverPipeline: MTLRenderPipelineState?
    private var waterDepthState: MTLDepthStencilState?, waterDepthReadOnly: MTLDepthStencilState?
    private var riverBuffer: MTLBuffer?
    private var riverVertexCount = 0
    /// Trees close up (placeTrees, treeVertex): a patch of `treeSide`² cells.
    private var treePlace: MTLComputePipelineState?
    private var treePipeline: MTLRenderPipelineState?
    private var treeBuffer: MTLBuffer?
    /// The trees' indirect draw arguments (vertex count, instance count, 0, 0):
    /// placeTrees counts the trees it writes into the second.
    private var treeArgs: MTLBuffer?
    /// What the trees and their shadow map were last made for: they are
    /// redone only when the view's target moves, the fade changes or a new
    /// field arrives, not every frame.
    private var treeKey: SIMD4<Float>?
    /// COUPLED: TREE_VERTS in Terrain.metal (22 leaf cards and a trunk, 6 vertices each).
    static let treeSide = 200, treeCell: Float = 2.4, treeVerts = 23 * 6
    /// The sun's shadow map of the trees (treeShadow in Terrain.metal), and a
    /// one-texel stand-in bound when there are no trees.
    private var shadowPipeline: MTLRenderPipelineState?
    private var shadowMap: MTLTexture?, noShadow: MTLTexture?
    /// The waterfall's falling sheet and its mist (fallVertex, mistVertex).
    private var fallPipeline: MTLRenderPipelineState?, mistPipeline: MTLRenderPipelineState?
    /// The waterfall's cliff as its own geometry (cliffVertex). COUPLED: CLIFF_VERTS.
    private var cliffPipeline: MTLRenderPipelineState?
    static let cliffVerts = 47 * 11 * 6
    /// COUPLED: FALL_VERTS and MIST_COUNT in Terrain.metal.
    static let fallVerts = 21 * 15 * 6, mistCount = 160, hazeVeils = 14
    static let shadowSize = 2048
    /// Half the width of ground the shadow map covers: the tree patch and a margin.
    static var shadowHalf: Float { Float(treeSide) * treeCell / 2 + 20 }
    /// C8-like: a CPU copy of the heights, once per bake, for labels (MapLabels).
    var onHeights: ((HeightGrid) -> Void)?
    /// The same height grid the labels get, for aiming the camera at the ground.
    private var heights: HeightGrid?
    /// Where water has been (T-020). Quarter resolution of the field's area.
    /// COUPLED, no visible seam: written by updateWetness and read by shade()
    /// (Terrain.metal, which documents the contract); this renderer owns it,
    /// dispatches the update while the data moves and for `dryingTime` after,
    /// and reports that time as animating so RenderPacing lets drying finish.
    private var wetness: MTLTexture?
    private var lastWetUpdate: CFTimeInterval = 0
    /// Until when the wetness still changes (drying), capped (see dryingTime).
    private var wetUntil: CFTimeInterval = -1
    /// How long wet ground takes to dry (seconds). Prototype, pending D-9.
    static let dryingTau: Float = 12
    /// After the last data change, keep updating (and drawing at full rate)
    /// for this long at most; by then wet ground is nearly dry.
    static let dryingTime: CFTimeInterval = 30
    /// The baked field (T-017): height, then the filtered channels, then the
    /// packed indices. Replaced as a whole when a newer bake completes.
    private var field: Field?
    struct Field { let height: MTLTexture, a: MTLTexture, b: MTLTexture, light: MTLTexture }
    private var bakes = BakeGate()
    /// Bumped when a new field is in place (the trees are placed again).
    private var fieldGeneration = 0
    /// C8: called on the main actor with the shape key when a newly baked field
    /// is first in place (TerrainModel.shapeKey; AppModel.fieldReady).
    var onFieldReady: ((String) -> Void)?
    private(set) var model = TerrainModel()
    private(set) var layout = BasinLayout(sources: [], lakeThreshold: 1)
    private var geometry = RiverGeometry(layout: BasinLayout(sources: [], lakeThreshold: 1))
    /// The waterfall on the largest item's river, if any (Waterfall.swift).
    private(set) var waterfall: Waterfall?
    private var shapeKey = "-"
    /// Every data animation on the map: fronts, lakes and the sea (T-024).
    private var anim = DataAnimator()
    private var seaTarget: Float = 0.3
    private var seaKnown = false
    /// Per river: surface speed and whether it starts at a confluence (T-018).
    private var flowUniforms = (speed: [Float](repeating: 20, count: 40), confluence: [Float](repeating: 0, count: 40))
    /// Per river, how long its source has been untouched (0 fresh … 1 at half
    /// a year or more), while the age overlay is on (T-041); otherwise 0.
    private func ageUniforms() -> [Float] {
        var a = [Float](repeating: 0, count: 40)
        guard model.showAge else { return a }
        let ages = Dictionary(uniqueKeysWithValues: model.sources.map { ($0.id, $0.ageDays) })
        for (i, r) in geometry.rivers.enumerated() where i < 40 {
            let ids = r.members ?? r.sourceId.map { [$0] } ?? []
            let days = ids.compactMap { ages[$0] ?? nil }.min()
            if let days { a[i] = Float(min(1, max(0, Double(days - 30) / 150))) }
        }
        return a
    }

    static func flowUniforms(_ g: RiverGeometry) -> (speed: [Float], confluence: [Float]) {
        var sp = [Float](repeating: 20, count: 40), cf = [Float](repeating: 0, count: 40)
        for (i, r) in g.rivers.enumerated() where i < 40 {
            sp[i] = RiverGeometry.speed(discharge: r.discharge, halfWidth: r.halfWidth)
            cf[i] = r.startsAtConfluence ? 1 : 0
        }
        return (sp, cf)
    }
    /// How far below the sea the purgeable sandbar reaches (T-012).
    private var purgeDrop: Float = 0
    private let start = CACurrentMediaTime()
    /// The land's season, re-read once an hour (a season blends over weeks).
    private var season: (look: SeasonLook, at: CFTimeInterval)?
    private func seasonLook() -> SeasonLook {
        let now = CACurrentMediaTime()
        if let s = season, now - s.at < 3600 { return s.look }
        let look = SeasonCalendar.current().look
        season = (look, now)
        return look
    }
    /// Reduce Motion from SwiftUI's environment; the system setting and the
    /// debug policy are read live as well (MotionPolicy), so a change in System
    /// Settings takes effect without waiting for SwiftUI to update the view.
    var environmentReduceMotion = false
    var reduceMotion: Bool { environmentReduceMotion || MotionPolicy.reduceMotionNow }
    private(set) var insets = EdgeInsets()
    private(set) var fillAmount: CGFloat = 0
    private(set) var zoom: CGFloat = 1
    private(set) var pan: CGPoint = .zero
    private(set) var heading: Float = 0
    private(set) var pitch: Float = MapCamera.defaultPitch
    /// When the stage last moved (a re-fit frame), for the pacer (C4).
    private var stageMovedAt: CFTimeInterval = -1
    #if DEBUG || KOSA_TEST_HOOKS
    static let traceRefit = ProcessInfo.processInfo.arguments.contains("-KosaDemoRefit")
    #endif

    /// The insets and fill to draw with. During a re-fit SwiftUI calls this on
    /// every animation frame with interpolated values (TerrainView is
    /// Animatable), the same values it gives MapLabels; the renderer keeps no
    /// clock of its own for the re-fit.
    func setStage(insets newInsets: EdgeInsets, fillAmount newFill: CGFloat, zoom newZoom: CGFloat = 1, pan newPan: CGPoint = .zero,
                  heading newHeading: Float = 0, pitch newPitch: Float = MapCamera.defaultPitch, now: CFTimeInterval = CACurrentMediaTime()) {
        guard newInsets != insets || newFill != fillAmount || newZoom != zoom || newPan != pan || newHeading != heading || newPitch != pitch else { return }
        insets = newInsets; fillAmount = newFill; zoom = newZoom; pan = newPan; heading = newHeading; pitch = newPitch
        stageMovedAt = now
    }

    /// How much of the waterfall's motion shows (Waterfall.visibility).
    static func waterfallVisibility(zoom: CGFloat) -> Float { Waterfall.visibility(zoom: zoom) }

    /// Close up on moving water (the waterfall in view): the pacer keeps 30 fps
    /// instead of the calm 15, so falling water does not stutter (RenderPacing).
    var isCloseUp: Bool {
        guard !reduceMotion, let w = waterfall, Self.waterfallVisibility(zoom: zoom) > 0 else { return false }
        let tf = StageTransform(size: viewSize, insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan)
        let p = tf.point(w.lip)
        return p.x > -200 && p.y > -200 && p.x < viewSize.width + 200 && p.y < viewSize.height + 200
    }
    private var viewSize: CGSize = .zero
    #if DEBUG || KOSA_TEST_HOOKS
    /// -KosaFrameTime: GPU time per frame, averaged and printed every 60 frames.
    static let traceFrameTime = ProcessInfo.processInfo.arguments.contains("-KosaFrameTime")
    static let noTrees = ProcessInfo.processInfo.arguments.contains("-KosaNoTrees")
    private let frameTimes = FrameTimes()
    final class FrameTimes: @unchecked Sendable {
        private let lock = NSLock(); private var sum = 0.0, worst = 0.0, n = 0
        func add(_ t: Double) {
            lock.lock(); defer { lock.unlock() }
            sum += t; worst = max(worst, t); n += 1
            if n == 60 { FileHandle.standardError.write(Data(String(format: "FRAMETIME avg %.2f ms worst %.2f ms\n", sum / 60 * 1000, worst * 1000).utf8)); sum = 0; worst = 0; n = 0 }
        }
    }
    #endif
    /// Supplies the shader's detail level (RenderPacing); the shader never sees the policy.
    weak var pacer: RenderPacer?

    /// A data change is still moving (DataAnimation, C2), or the stage is re-fitting. C4: while the stage transform
    /// interpolates (a section switch or list toggle) the pacer keeps full rate,
    /// so the map does not step while the SwiftUI labels glide (RenderPacing.swift).
    var isAnimating: Bool {
        if reduceMotion { return false }
        let now = CACurrentMediaTime()
        if now - stageMovedAt < 0.15 { return true }
        return anim.isAnimating(now: now) || now < wetUntil
    }

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let vs = library.makeFunction(name: "fullscreen"), let fs = library.makeFunction(name: "shade"), let kernel = library.makeFunction(name: "buildField"),
              let wetFn = library.makeFunction(name: "updateWetness"), let litFn = library.makeFunction(name: "bakeLighting") else { return nil }
        self.device = device; self.queue = queue
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs; desc.fragmentFunction = fs; desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let rp = try? device.makeRenderPipelineState(descriptor: desc), let cp = try? device.makeComputePipelineState(function: kernel),
              let wp = try? device.makeComputePipelineState(function: wetFn), let lp = try? device.makeComputePipelineState(function: litFn) else { return nil }
        renderPipeline = rp; fieldPipeline = cp; wetPipeline = wp; litPipeline = lp
        if MapMode.threeD, let tv = library.makeFunction(name: "terrainVertex"), let tf = library.makeFunction(name: "shade3D"), let sf = library.makeFunction(name: "sky3D") {
            let d3 = MTLRenderPipelineDescriptor()
            d3.vertexFunction = tv; d3.fragmentFunction = tf
            d3.colorAttachments[0].pixelFormat = .bgra8Unorm; d3.depthAttachmentPixelFormat = .depth32Float
            pipeline3D = try? device.makeRenderPipelineState(descriptor: d3)
            let ds = MTLRenderPipelineDescriptor()
            ds.vertexFunction = vs; ds.fragmentFunction = sf
            ds.colorAttachments[0].pixelFormat = .bgra8Unorm; ds.depthAttachmentPixelFormat = .depth32Float
            skyPipeline = try? device.makeRenderPipelineState(descriptor: ds)
            let dd = MTLDepthStencilDescriptor(); dd.depthCompareFunction = .less; dd.isDepthWriteEnabled = true
            depthState = device.makeDepthStencilState(descriptor: dd)
            if let rv = library.makeFunction(name: "riverVertex"), let rfn = library.makeFunction(name: "riverFragment") {
                let dr = MTLRenderPipelineDescriptor()
                dr.vertexFunction = rv; dr.fragmentFunction = rfn
                dr.colorAttachments[0].pixelFormat = .bgra8Unorm; dr.depthAttachmentPixelFormat = .depth32Float
                dr.colorAttachments[0].isBlendingEnabled = true
                dr.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha; dr.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                dr.colorAttachments[0].sourceAlphaBlendFactor = .one; dr.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                riverPipeline = try? device.makeRenderPipelineState(descriptor: dr)
                // Water at one level is drawn once: where strips overlap (a sharp
                // bend's inner side, a join) the second fails the depth test
                // instead of blending a second, darker layer.
                let dw = MTLDepthStencilDescriptor(); dw.depthCompareFunction = .less; dw.isDepthWriteEnabled = true
                waterDepthState = device.makeDepthStencilState(descriptor: dw)
                let dr2 = MTLDepthStencilDescriptor(); dr2.depthCompareFunction = .lessEqual; dr2.isDepthWriteEnabled = false
                waterDepthReadOnly = device.makeDepthStencilState(descriptor: dr2)
            }
            func blended(_ v: String, _ f: String) -> MTLRenderPipelineState? {
                guard let vf = library.makeFunction(name: v), let ff = library.makeFunction(name: f) else { return nil }
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = vf; d.fragmentFunction = ff
                d.colorAttachments[0].pixelFormat = .bgra8Unorm; d.depthAttachmentPixelFormat = .depth32Float
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha; d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].sourceAlphaBlendFactor = .one; d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                return try? device.makeRenderPipelineState(descriptor: d)
            }
            fallPipeline = blended("fallVertex", "fallFragment")
            if let cv = library.makeFunction(name: "cliffVertex"), let cf = library.makeFunction(name: "cliffFragment") {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = cv; d.fragmentFunction = cf
                d.colorAttachments[0].pixelFormat = .bgra8Unorm; d.depthAttachmentPixelFormat = .depth32Float
                cliffPipeline = try? device.makeRenderPipelineState(descriptor: d)
            }
            mistPipeline = blended("mistVertex", "mistFragment")
            if let pk = library.makeFunction(name: "placeTrees"), let tv = library.makeFunction(name: "treeVertex"), let tfn = library.makeFunction(name: "treeFragment") {
                treePlace = try? device.makeComputePipelineState(function: pk)
                let dt = MTLRenderPipelineDescriptor()
                dt.vertexFunction = tv; dt.fragmentFunction = tfn
                dt.colorAttachments[0].pixelFormat = .bgra8Unorm; dt.depthAttachmentPixelFormat = .depth32Float
                treePipeline = try? device.makeRenderPipelineState(descriptor: dt)
                if let sv = library.makeFunction(name: "treeShadowVertex"), let sfn = library.makeFunction(name: "treeShadowFragment") {
                    // Depth only, from the sun.
                    let dsh = MTLRenderPipelineDescriptor()
                    dsh.vertexFunction = sv; dsh.fragmentFunction = sfn
                    dsh.depthAttachmentPixelFormat = .depth32Float
                    shadowPipeline = try? device.makeRenderPipelineState(descriptor: dsh)
                    let sd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: Self.shadowSize, height: Self.shadowSize, mipmapped: false)
                    sd.usage = [.renderTarget, .shaderRead]; sd.storageMode = .private
                    shadowMap = device.makeTexture(descriptor: sd)
                    let nd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 1, height: 1, mipmapped: false)
                    nd.usage = [.renderTarget, .shaderRead]; nd.storageMode = .private
                    noShadow = device.makeTexture(descriptor: nd)
                }
                treeBuffer = device.makeBuffer(length: Self.treeSide * Self.treeSide * 32, options: .storageModePrivate)
                let args: [UInt32] = [UInt32(Self.treeVerts), 0, 0, 0]
                treeArgs = args.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: 16, options: .storageModeShared) }
            }
            let n = MapCamera.gridSize
            var idx: [UInt32] = []
            idx.reserveCapacity((n - 1) * (n - 1) * 6)
            for j in 0..<(n - 1) { for i in 0..<(n - 1) {
                let a = UInt32(j * n + i), b = a + 1, c = a + UInt32(n), d = c + 1
                idx += [a, c, b, b, c, d]
            } }
            gridIndexCount = idx.count
            gridIndices = idx.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
        }
        let wd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Self.fieldSize.width / 2, height: Self.fieldSize.height / 2, mipmapped: false)
        wd.usage = [.shaderRead, .shaderWrite]; wd.storageMode = .shared
        wetness = device.makeTexture(descriptor: wd)
        if let w = wetness { let zeros = [UInt8](repeating: 0, count: w.width * w.height); w.replace(region: MTLRegionMake2D(0, 0, w.width, w.height), mipmapLevel: 0, withBytes: zeros, bytesPerRow: w.width) }
        super.init()
    }

    /// New facts. Rebuilds the terrain only when the set of rivers and lakes changes.
    func update(_ next: TerrainModel) {
        let key = next.shapeKey
        model = next
        if key != shapeKey {
            shapeKey = key
            layout = BasinLayout(sources: next.sources, lakeThreshold: next.lakeThreshold)
            geometry = RiverGeometry(layout: layout)
            waterfall = Waterfall.place(layout: layout, geometry: geometry)
            if MapMode.threeD { buildRiverWater() }
            flowUniforms = Self.flowUniforms(geometry)
            buildField()
            anim.forget(except: ["sea"])
        }
        let target = BasinLayout.seaLevel(free: next.free, total: next.total)
        seaTarget = target
        purgeDrop = target - BasinLayout.seaLevel(free: next.free + max(0, next.purgeable), total: next.total)
        retarget(now: CACurrentMediaTime())
    }

    /// Hands the driver every feature's target (T-024). Fronts and lakes ease
    /// in and out; the sea is a damped spring. The guard holds changes while
    /// the owner reads, unless they caused them.
    private func retarget(now: CFTimeInterval) {
        var changes: [(id: String, target: Float, bytes: Int64, curve: DataAnimation.Curve)] = []
        for sp in layout.springs { changes.append((sp.source.id, isDry(sp.members ?? [sp.source.id]) ? 1 : 0, sp.source.bytes, .easeInOut)) }
        for l in layout.lakes where l.source.kind != .protected { changes.append(("lake:" + l.source.id, isDry([l.source.id]) ? 1 : 0, l.source.bytes, .easeInOut)) }
        // T-028: a new river starts empty (seen first at 0) and fills, ease-out.
        for sp in layout.springs where !model.newSources.isDisjoint(with: sp.members ?? [sp.source.id]) {
            if anim.tracks["fill:" + sp.source.id] == nil { anim.set([("fill:" + sp.source.id, 0, sp.source.bytes, .easeOut)], now: now) }
            changes.append(("fill:" + sp.source.id, 1, sp.source.bytes, .easeOut))
        }
        // Until the real free space is known the sea sits at a placeholder; the
        // first real level is not an event, so it does not animate.
        if model.free > 0 && !seaKnown { seaKnown = true; anim.set([("sea", seaTarget, 0, .spring)], now: now, instant: true) }
        let seaFrom = anim.value("sea", now: now) ?? seaTarget
        let freed = Int64(Double(abs(seaTarget - seaFrom)) / 0.0675 * Double(max(1, model.total)))
        changes.append(("sea", seaTarget, freed, .spring))
        anim.set(changes, now: now, hold: model.holdChanges, instant: reduceMotion)
        if !model.holdChanges { anim.release(now: now) }
    }

    /// Bytes the field takes at its size (T-017: within the 64 MB budget).
    static let fieldSize = (width: 2160, height: 1620)
    /// The field (16 bytes a texel), plus the quarter-size baked light (4) and wetness (1).
    static var fieldBytes: Int { fieldSize.width * fieldSize.height * (4 + 8 + 4) + (fieldSize.width / 2) * (fieldSize.height / 2) * (4 + 1) }

    /// Bakes the field on the GPU without waiting for it. The previous field
    /// keeps drawing until the new one completes; if layouts change faster than
    /// bakes finish, only the latest result is used (BakeGate).
    ///
    /// COUPLED, texture contract: the three formats and their binding order
    /// match buildField and shade in Terrain.metal (see the comment there).
    private func buildField() {
        // Stage plus a margin (see FIELD_ORIGIN in Terrain.metal), at half resolution.
        let (w, h) = Self.fieldSize
        func texture(_ format: MTLPixelFormat) -> MTLTexture? {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            td.usage = [.shaderRead, .shaderWrite]; td.storageMode = .private
            return device.makeTexture(descriptor: td)
        }
        guard let th = texture(.r32Float), let ta = texture(.rgba16Float), let tb = texture(.rg16Float) else { return }
        let ld = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w / 2, height: h / 2, mipmapped: false)
        ld.usage = [.shaderRead, .shaderWrite]; ld.storageMode = .private
        guard let tl = device.makeTexture(descriptor: ld) else { return }
        let (seg, meta, totals) = geometry.segments()
        let lakes = layout.lakes.enumerated().map { SIMD4<Float>($1.center.x, $1.center.y, $1.radius, Float($0) + 1) }
        var params = (UInt32(seg.count), UInt32(lakes.count), Float(BasinLayout.sea.cx), Float(BasinLayout.sea.cy), Float(BasinLayout.sea.r), UInt32(MapMode.threeD ? 1 : 0))
        func buffer<T>(_ a: [T], fallback: T) -> MTLBuffer? { let arr = a.isEmpty ? [fallback] : a; return arr.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) } }
        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(fieldPipeline)
        enc.setTexture(th, index: 0); enc.setTexture(ta, index: 1); enc.setTexture(tb, index: 2)
        withUnsafeBytes(of: &params) { enc.setBytes($0.baseAddress!, length: 24, index: 0) }
        enc.setBuffer(buffer(seg, fallback: .zero), offset: 0, index: 1)
        enc.setBuffer(buffer(meta, fallback: .zero), offset: 0, index: 2)
        enc.setBuffer(buffer(totals, fallback: 1), offset: 0, index: 3)
        enc.setBuffer(buffer(lakes, fallback: .zero), offset: 0, index: 4)
        // COUPLED: buffer 5 is the waterfall's step (Waterfall.fieldParams; buildField reads it).
        enc.setBuffer(buffer(waterfall?.fieldParams ?? Waterfall.none, fallback: .zero), offset: 0, index: 5)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        enc.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1), threadsPerThreadgroup: tg)
        // The baked light (T-022) reads the finished height, in the same buffer.
        enc.setComputePipelineState(litPipeline)
        enc.setTexture(tl, index: 0); enc.setTexture(th, index: 1)
        enc.dispatchThreadgroups(MTLSize(width: (w / 2 + 15) / 16, height: (h / 2 + 15) / 16, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        // The 3D map's labels stand on the ground: copy the heights out once.
        var heightCopy: MTLBuffer?
        if MapMode.threeD, let hb = device.makeBuffer(length: w * h * 4, options: .storageModeShared), let blit = cmd.makeBlitCommandEncoder() {
            blit.copy(from: th, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: hb, destinationOffset: 0, destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
            blit.endEncoding()
            heightCopy = hb
        }
        let heightBox = UncheckedBox(heightCopy)
        let generation = bakes.begin()
        let bakedKey = shapeKey
        let done = Field(height: th, a: ta, b: tb, light: tl)
        let box = UncheckedBox(done)
        cmd.addCompletedHandler { [weak self] _ in
            Task { @MainActor in
                guard let self, self.bakes.accepts(generation) else { return }
                self.field = box.value
                self.fieldGeneration += 1
                self.pacer?.contentChanged()
                self.onFieldReady?(bakedKey)
                if let hb = heightBox.value { let g = Self.downsample(hb, width: w, height: h); self.heights = g; self.onHeights?(g) }
            }
        }
        cmd.commit()
    }

    /// The rivers' water strips (RibbonIn in Terrain.metal: 10 floats a
    /// vertex, two triangles a segment). A little wider than the channel, so
    /// the banks, not the strip's edge, make the shoreline.
    private func buildRiverWater() {
        var v: [Float] = []
        for (ri, r) in geometry.rivers.enumerated() where r.points.count >= 2 && ri < 40 {
            let pts = r.points, hw = r.halfWidth * 1.45
            var cum: [Float] = [0]
            for i in 1..<pts.count { cum.append(cum[i - 1] + simd_length(pts[i] - pts[i - 1])) }
            let total = max(cum.last!, 1)
            func tangent(_ i: Int) -> SIMD2<Float> {
                let d = pts[min(pts.count - 1, i + 1)] - pts[max(0, i - 1)]
                return simd_length(d) > 1e-4 ? simd_normalize(d) : SIMD2(1, 0)
            }
            // The strip runs on past the river's end by three half widths, into
            // the river it joins, and fades there (riverFragment).
            let tEnd = tangent(pts.count - 1)
            let ext = pts[pts.count - 1] + tEnd * hw * 1.5
            let all = pts + [ext]
            let cumAll = cum + [total + simd_length(ext - pts[pts.count - 1])]
            // The plunge pool is wider than the river: the water spreads there.
            let fall = waterfall.flatMap { $0.river == ri ? $0 : nil }
            // The water spreads across the plunge pool and narrows gradually
            // into the river below it (the basin is cut in buildField).
            func width(_ p: SIMD2<Float>) -> Float {
                guard let fall else { return hw }
                // Above the lip, and over the drop itself, the river keeps its
                // width (a wide strip there would hang across the cliff).
                guard simd_dot(p - fall.lip, fall.dir) > fall.throwLength * 0.3 else { return hw }
                let below = simd_dot(p - fall.poolCentre, fall.dir), r = fall.poolRadius
                if below <= 0 { return max(hw, r * 1.6) }   // wider than the basin: its shore makes the edge
                let k = min(1, below / (r * 3.5)), ease = k * k * (3 - 2 * k)
                return max(hw, r * 1.6 + (hw - r * 1.6) * ease)
            }
            func vert(_ i: Int, _ side: Float) -> [Float] {
                let t = i < pts.count ? tangent(i) : tEnd, n = SIMD2(-t.y, t.x), w = width(all[i]), p = all[i] + n * side * w
                return [p.x, p.y, Float(ri), cumAll[i] / total, side, cumAll[i], t.x, t.y, w, total]
            }
            for i in 0..<(all.count - 1) {
                let a0 = vert(i, -1), a1 = vert(i, 1), b0 = vert(i + 1, -1), b1 = vert(i + 1, 1)
                v += a0 + b0 + a1 + a1 + b0 + b1
            }
        }
        riverVertexCount = v.count / 10
        riverBuffer = v.isEmpty ? nil : v.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
    }

    /// Every 4th texel (8 stage units): enough to stand a label on the ground.
    static func downsample(_ b: MTLBuffer, width w: Int, height h: Int) -> HeightGrid {
        let src = b.contents().bindMemory(to: Float.self, capacity: w * h)
        let k = 4, gw = w / k, gh = h / k
        var v = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh { for x in 0..<gw { v[y * gw + x] = src[(y * k) * w + x * k] } }
        // Field texel (i, j) is at stage FIELD_ORIGIN + (i, j)·2 + 1 (Terrain.metal).
        return HeightGrid(origin: SIMD2(-1440 + 1, -1080 + 1), step: Float(2 * k), width: gw, height: gh, values: v)
    }

    /// A feature's value now: the driver's, or its target if it never moved.
    private func value(_ id: String, target: Float, now: CFTimeInterval) -> Float {
        reduceMotion ? target : (anim.value(id, now: now) ?? target)
    }
    private func seaNow(_ now: CFTimeInterval) -> Float { value("sea", target: seaTarget, now: now) }

    /// Each river's drying front, width scale and kind, and each lake's level
    /// and kind, now. Shared by the shader (Uniforms) and the wetness pass
    /// (WetParams), which must agree on where water is.
    private func waterState(now: CFTimeInterval) -> (rf: [Float], rs: [Float], rk: [Float], ll: [Float], lk: [Float], rn: [Float]) {
        var rf = [Float](repeating: 0, count: 40), rs = [Float](repeating: 1, count: 40), rk = [Float](repeating: 0, count: 40)
        var ll = [Float](repeating: 1, count: 6), lk = [Float](repeating: 0, count: 6), rn = [Float](repeating: 1, count: 40)
        var remain: [String: Double] = [:], full: [String: Double] = [:]
        var front: [String: Float] = [:]
        for s in layout.springs {
            let f = value(s.source.id, target: isDry(s.members ?? [s.source.id]) ? 1 : 0, now: now)
            front[s.source.id] = f
            remain[s.group, default: 0] += Double(s.source.bytes) / 1e9 * Double(1 - f)
            full[s.group, default: 0] += Double(s.source.bytes) / 1e9
        }
        for (i, r) in geometry.rivers.enumerated() {
            rk[i] = r.kind.rawValue
            if let id = r.sourceId { rf[i] = front[id] ?? 0; rn[i] = anim.value("fill:" + id, now: now) ?? 1 }
            else if let g = r.group { let a = remain[g] ?? 0, b = full[g] ?? 0; rs[i] = a > 0.01 && b > 0 ? RiverGeometry.hwGroup(a) / RiverGeometry.hwGroup(b) : 0 }
            else if let up = r.upstream { let a = up.reduce(0) { $0 + (remain[$1] ?? 0) }, b = up.reduce(0) { $0 + (full[$1] ?? 0) }; rs[i] = a > 0.01 ? RiverGeometry.hwTrunk(a) / RiverGeometry.hwTrunk(b) : 0 }
            else if let lake = r.lakeId, let l = layout.lakes.first(where: { $0.source.id == lake }) { rf[i] = l.source.kind == .protected ? 0 : value("lake:" + lake, target: isDry([lake]) ? 1 : 0, now: now) }
        }
        // A protected lake that carries the waterfall lets its outlet flow (the
        // owner's choice): its water goes over the cliff. It never dries,
        // since a protected item is never cleaned.
        if let w = waterfall, w.river < 40, rk[w.river] > 1.5 { rk[w.river] = 0 }
        for (i, l) in layout.lakes.enumerated() where i < 6 {
            lk[i] = l.source.kind == .protected ? 2 : (l.source.kind == .review ? 1 : 0)
            ll[i] = l.source.kind == .protected ? 1 : 1 - value("lake:" + l.source.id, target: isDry([l.source.id]) ? 1 : 0, now: now)
        }
        return (rf, rs, rk, ll, lk, rn)
    }

    /// Advances the wetness (T-020) while the data moves and for a while after.
    /// Nothing is dispatched when the map is still or under Reduce Motion.
    private func updateWetness(now: CFTimeInterval) {
        if anim.isAnimating(now: now) { wetUntil = now + Self.dryingTime }
        defer { lastWetUpdate = now }
        guard !reduceMotion, now < wetUntil, let field, let wetness, let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return }
        var p = [Float](repeating: 0, count: 4 + 40 * 3 + 12)
        p[0] = seaNow(now); p[1] = Float(min(0.25, max(0, now - lastWetUpdate))); p[2] = Self.dryingTau
        let (rf, rs, rk, ll, lk, _) = waterState(now: now)
        p.replaceSubrange(4..<44, with: rf); p.replaceSubrange(44..<84, with: rs); p.replaceSubrange(84..<124, with: rk)
        p.replaceSubrange(124..<130, with: ll); p.replaceSubrange(130..<136, with: lk)
        enc.setComputePipelineState(wetPipeline)
        enc.setTexture(wetness, index: 0); enc.setTexture(field.height, index: 1); enc.setTexture(field.a, index: 2); enc.setTexture(field.b, index: 3)
        p.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        enc.dispatchThreadgroups(MTLSize(width: (wetness.width + 15) / 16, height: (wetness.height + 15) / 16, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding(); cmd.commit()
    }

    private func isDry(_ ids: [String]) -> Bool {
        let states = Dictionary(uniqueKeysWithValues: model.sources.map { ($0.id, $0.state) })
        return !ids.isEmpty && ids.allSatisfy { states[$0] == .removed }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        updateWetness(now: CACurrentMediaTime())
        guard let field, let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }
        var treeFade = MapMode.threeD ? Float(min(1, max(0, (zoom - 1.8) / 1.4))) : 0
        #if DEBUG || KOSA_TEST_HOOKS
        if Self.noTrees { treeFade = 0 }      // -KosaNoTrees: for measuring what the trees cost
        #endif
        let treeCam = MapCamera(size: view.bounds.size, insets: insets, zoom: zoom, pan: pan, heading: heading, pitch: pitch,
                                groundHeight: MapCamera.groundHeight(pan: pan, heights: heights))
        let key = SIMD4<Float>((treeCam.target.x * 4).rounded(), (treeCam.target.z * 4).rounded(), (treeFade * 50).rounded(), Float(fieldGeneration))
        if treeFade > 0, key != treeKey, let tp = treePlace, let tb = treeBuffer, let targs = treeArgs, let blit = cmd.makeBlitCommandEncoder() {
            treeKey = key
            blit.fill(buffer: targs, range: 4..<8, value: 0)
            blit.endEncoding()
            guard let ce = cmd.makeComputeCommandEncoder() else { return }
            // Scatter the trees around the camera's target (placeTrees).
            let cam = treeCam
            let look = seasonLook().packed
            // COUPLED: TreeParams in Terrain.metal (the waterfall's clearing last).
            var tparams: [Float] = [cam.target.x, cam.target.z, Self.treeCell, Float(bitPattern: UInt32(Self.treeSide)), seaNow(CACurrentMediaTime()), look[9], treeFade,
                                    waterfall?.treeClearRadius ?? 0]
            if let w = waterfall { tparams += [w.lip.x, w.lip.y, w.poolCentre.x, w.poolCentre.y] } else { tparams += [0, 0, 0, 0] }
            ce.setComputePipelineState(tp)
            ce.setBuffer(tb, offset: 0, index: 0); ce.setBuffer(targs, offset: 0, index: 2)
            tparams.withUnsafeBytes { ce.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            ce.setTexture(field.height, index: 0); ce.setTexture(field.a, index: 1)
            let n = Self.treeSide
            ce.dispatchThreadgroups(MTLSize(width: (n + 15) / 16, height: (n + 15) / 16, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            ce.endEncoding()
            // The trees seen from the sun, into the shadow map (not at reduced
            // detail: Low Power or a warm Mac draws trees without cast shadows).
            if (pacer?.detailLevel ?? 0) == 0, let sp = shadowPipeline, let sm = shadowMap, let depthState {
                let sunVP = MapCamera.sunViewProjection(centre: cam.target, half: Self.shadowHalf)
                let rp = MTLRenderPassDescriptor()
                rp.depthAttachment.texture = sm; rp.depthAttachment.loadAction = .clear; rp.depthAttachment.clearDepth = 1; rp.depthAttachment.storeAction = .store
                if let se = cmd.makeRenderCommandEncoder(descriptor: rp) {
                    var cs = cam.gpu(fog: 0, sun: sunVP, shadow: 1)
                    se.setRenderPipelineState(sp); se.setDepthStencilState(depthState)
                    se.setCullMode(.none)
                    cs.withUnsafeMutableBytes { se.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
                    se.setVertexBuffer(tb, offset: 0, index: 2)
                    se.drawPrimitives(type: .triangle, indirectBuffer: targs, indirectBufferOffset: 0)
                    se.endEncoding()
                }
            }
        }
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        let now = CACurrentMediaTime()
        let (rf, rs, rk, ll, lk, rn) = waterState(now: now)
        let size = view.drawableSize
        let backing = view.bounds.width > 0 ? size.width / view.bounds.width : 1
        #if DEBUG || KOSA_TEST_HOOKS
        if Self.traceRefit, now - stageMovedAt < 0.15 { print(String(format: "REFIT map %.4f %.2f", now, insets.trailing)) }
        #endif
        viewSize = view.bounds.size
        let tf = StageTransform(size: view.bounds.size, insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan)
        let scale = Float(tf.scale * backing)
        let origin = SIMD2<Float>(Float(tf.origin.x), Float(tf.origin.y))
        // Laid out exactly like the Uniforms struct in Terrain.metal: contiguous floats.
        var u: [Float] = [Float(size.width), Float(size.height), origin.x, origin.y, 1 / scale, reduceMotion ? 0 : Float(now - start),
                          seaNow(now), 0.30, reduceMotion ? 0 : 0.0022, Float(pacer?.detailLevel ?? 0),
                          // COUPLED: the order of Uniforms in Terrain.metal (purge, then clouds, follow detail).
                          seaNow(now) - purgeDrop,
                          CloudShadows.strength(detail: pacer?.detailLevel ?? 0, reduceMotion: reduceMotion)]
        u += rf + rs + rk + ll + lk
        u += reduceMotion ? [Float](repeating: 1, count: 40) : rn
        // COUPLED: Uniforms order in Terrain.metal (rq, rc follow rn).
        u += flowUniforms.speed + flowUniforms.confluence
        u += ageUniforms()
        u += seasonLook().packed
        // COUPLED: Uniforms.fall in Terrain.metal (after season): lip x y, dir x y,
        // width, throw, drop, along, river, visibility, river half width, pool radius.
        if let w = waterfall {
            u += [w.lip.x, w.lip.y, w.dir.x, w.dir.y, w.width, w.throwLength, w.drop, w.along, Float(w.river), Self.waterfallVisibility(zoom: zoom),
                  w.riverHalfWidth, w.poolRadius]
        } else {
            u += [Float](repeating: 0, count: 12)
        }
        // COUPLED: Uniforms.mode in Terrain.metal (after fall).
        u += [MapMode.threeD ? 1 : 0, MapMode.threeD ? MapCamera.groundDetail(zoom: zoom) : 0, treeFade, 0]
        if let p3 = pipeline3D, let sky = skyPipeline, let idx = gridIndices {
            // ADR-0003: the sky, then the ground through the camera.
            let cam = MapCamera(size: view.bounds.size, insets: insets, zoom: zoom, pan: pan, heading: heading, pitch: pitch,
                                groundHeight: MapCamera.groundHeight(pan: pan, heights: heights))
            let shadows = (pacer?.detailLevel ?? 0) == 0 ? treeFade : 0
            var c = cam.gpu(fog: 0.00011, sun: MapCamera.sunViewProjection(centre: cam.target, half: Self.shadowHalf), shadow: shadows,
                            texel: 1 / Float(Self.shadowSize))
            if let sm = treeFade > 0 ? shadowMap : noShadow { enc.setFragmentTexture(sm, index: 5) }
            enc.setRenderPipelineState(sky)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.setRenderPipelineState(p3)
            if let depthState { enc.setDepthStencilState(depthState) }
            u.withUnsafeBytes { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 0); enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
            c.withUnsafeMutableBytes { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 1); enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
            enc.setVertexTexture(field.height, index: 0); enc.setVertexTexture(field.a, index: 1); enc.setVertexTexture(field.b, index: 2)
            if let wetness { enc.setFragmentTexture(wetness, index: 3) }
            enc.setFragmentTexture(field.light, index: 4)
            enc.setFragmentTexture(field.height, index: 0); enc.setFragmentTexture(field.a, index: 1); enc.setFragmentTexture(field.b, index: 2)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: gridIndexCount, indexType: .uint32, indexBuffer: idx, indexBufferOffset: 0)
            // The cliff, solid, with the ground (before trees and water).
            if waterfall != nil, let cp = cliffPipeline {
                enc.setRenderPipelineState(cp)
                if let depthState { enc.setDepthStencilState(depthState) }
                enc.setCullMode(.none)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Self.cliffVerts)
            }
            if treeFade > 0, let tpl = treePipeline, let tb = treeBuffer, let targs = treeArgs {
                enc.setRenderPipelineState(tpl)
                if let depthState { enc.setDepthStencilState(depthState) }
                enc.setVertexBuffer(tb, offset: 0, index: 2)
                enc.drawPrimitives(type: .triangle, indirectBuffer: targs, indirectBufferOffset: 0)
            }
            if let rp = riverPipeline, let rb = riverBuffer, riverVertexCount > 0 {
                enc.setRenderPipelineState(rp)
                if let waterDepthState { enc.setDepthStencilState(waterDepthState) }
                enc.setVertexBuffer(rb, offset: 0, index: 2)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: riverVertexCount)
            }
            // The waterfall's sheet, then its mist, over everything else (blended, no depth writes).
            if waterfall != nil, let fp = fallPipeline, let mp = mistPipeline {
                if let waterDepthReadOnly { enc.setDepthStencilState(waterDepthReadOnly) }
                enc.setRenderPipelineState(fp)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Self.fallVerts)
                enc.setRenderPipelineState(mp)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: Self.mistCount + Self.hazeVeils)
            }
            enc.endEncoding()
            #if DEBUG || KOSA_TEST_HOOKS
            if Self.traceFrameTime { let ft = frameTimes; cmd.addCompletedHandler { b in ft.add(b.gpuEndTime - b.gpuStartTime) } }
            #endif
            cmd.present(drawable); cmd.commit()
            return
        }
        enc.setRenderPipelineState(renderPipeline)
        u.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        if let wetness { enc.setFragmentTexture(wetness, index: 3) }
        enc.setFragmentTexture(field.light, index: 4)
        enc.setFragmentTexture(field.height, index: 0); enc.setFragmentTexture(field.a, index: 1); enc.setFragmentTexture(field.b, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable); cmd.commit()
    }
}

/// The map, re-fitting with SwiftUI's animation.
///
/// COUPLED, layout in time (C3): AnimatedTerrain and MapLabels are both
/// Animatable over the same inputs (insets and fill amount). A re-fit made in an
/// animated transaction (`Motion.large`) is interpolated by SwiftUI and both
/// bodies are re-evaluated on every frame with the same values, so the rivers
/// and their labels cannot drift apart. Neither side may animate the re-fit any
/// other way (an earlier version ran its own spring in the renderer and led the
/// labels by a frame or more). Under the instant and reduced policies there is
/// no animation and both snap together. (A representable's own animatableData
/// is not interpolated, hence this wrapper.)
struct AnimatedTerrain: View, Animatable {
    let model: TerrainModel
    var insets: EdgeInsets
    var fillAmount: CGFloat
    /// Zoom and pan (StageTransform), animated with the labels (C3) when a
    /// double-click zooms; pinch and scroll set them directly.
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero
    var heading: Float = 0
    var pitch: Float = MapCamera.defaultPitch
    /// C8: a new field is in place for this shape key (see TerrainRenderer.onFieldReady).
    var onFieldReady: ((String) -> Void)? = nil
    var onHeights: ((HeightGrid) -> Void)? = nil
    var gestures = MapGestures()

    /// COUPLED (C3): the same inputs, in the same shape, as MapLabels'.
    nonisolated var animatableData: MapAnimatable {
        get { MapAnimation.pack(insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan, heading: heading, pitch: pitch) }
        set { (insets, fillAmount, zoom, pan, heading, pitch) = MapAnimation.unpack(newValue) }
    }

    var body: some View {
        TerrainView(model: model, insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan, heading: heading, pitch: pitch,
                    onFieldReady: onFieldReady, onHeights: onHeights, gestures: gestures)
    }
}

/// The map's animatable inputs (C3), one shape for AnimatedTerrain and MapLabels.
typealias MapAnimatable = AnimatablePair<AnimatablePair<EdgeInsets.AnimatableData, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGPoint.AnimatableData>, AnimatablePair<Float, Float>>>
enum MapAnimation {
    static func pack(insets: EdgeInsets, fillAmount: CGFloat, zoom: CGFloat, pan: CGPoint, heading: Float, pitch: Float) -> MapAnimatable {
        let stage = AnimatablePair<EdgeInsets.AnimatableData, CGFloat>(insets.animatableData, fillAmount)
        let place = AnimatablePair<CGFloat, CGPoint.AnimatableData>(zoom, pan.animatableData)
        let turn = AnimatablePair<Float, Float>(heading, pitch)
        return MapAnimatable(stage, AnimatablePair(place, turn))
    }
    static func unpack(_ v: MapAnimatable) -> (EdgeInsets, CGFloat, CGFloat, CGPoint, Float, Float) {
        var i = EdgeInsets(); i.animatableData = v.first.first
        var p = CGPoint.zero; p.animatableData = v.second.first.second
        return (i, v.first.second, v.second.first.first, p, v.second.second.first, v.second.second.second)
    }
}

/// What the map does with the pointer: zoom about a view point by a factor,
/// pan by a view-point delta, and toggle close-up on a double-click. The model
/// owns zoom and pan; the map view only reports gestures.
struct MapGestures {
    var zoom: (CGFloat, CGPoint) -> Void = { _, _ in }
    var pan: (CGSize) -> Void = { _ in }
    var toggle: (CGPoint) -> Void = { _ in }
    /// 3D only: turn (trackpad rotate) and tilt (⌥-scroll), in radians.
    var turn: (Float) -> Void = { _ in }
    var tilt: (Float) -> Void = { _ in }
}

/// The map's view: an MTKView that turns trackpad and mouse gestures into
/// MapGestures. Points are reported top-left based, like SwiftUI's.
final class MapMTKView: MTKView {
    var gestures = MapGestures()

    private func viewPoint(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }
    override func magnify(with e: NSEvent) { gestures.zoom(1 + e.magnification, viewPoint(e)) }
    override func rotate(with e: NSEvent) { gestures.turn(-Float(e.rotation) * .pi / 180) }
    override func scrollWheel(with e: NSEvent) {
        // A trackpad's two-finger scroll has gesture phases and pans; a mouse
        // wheel has none (even a "smooth" one that reports precise deltas) and
        // zooms toward the pointer, as do ⌘ and either. ⌥ tilts.
        let trackpad = e.phase != [] || e.momentumPhase != []
        if e.modifierFlags.contains(.option) {
            gestures.tilt(Float(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.004 : 0.05))
        } else if trackpad && !e.modifierFlags.contains(.command) {
            gestures.pan(CGSize(width: e.scrollingDeltaX, height: e.scrollingDeltaY))
        } else {
            let step = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.012 : e.scrollingDeltaY * 0.12
            gestures.zoom(exp(step), viewPoint(e))
        }
    }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        if e.clickCount == 2 { gestures.toggle(viewPoint(e)) } else { super.mouseDown(with: e) }
    }
    // Mouse: right-drag turns (sideways) and tilts (up and down).
    override func rightMouseDown(with e: NSEvent) { window?.makeFirstResponder(self) }
    override func rightMouseDragged(with e: NSEvent) {
        gestures.turn(Float(e.deltaX) * 0.006)
        gestures.tilt(Float(e.deltaY) * 0.004)
    }
    // Keyboard, once the map has been clicked: arrows move, ⌥ with left and
    // right turns, ⌥ with up and down tilts. (Zoom is ⌘+ / ⌘− / ⌘0 in the menu.)
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        let step: CGFloat = 40, turn = e.modifierFlags.contains(.option)
        switch e.keyCode {
        case 123: turn ? gestures.turn(-0.12) : gestures.pan(CGSize(width: step, height: 0))      // left
        case 124: turn ? gestures.turn(0.12) : gestures.pan(CGSize(width: -step, height: 0))      // right
        case 125: turn ? gestures.tilt(-0.06) : gestures.pan(CGSize(width: 0, height: -step))     // down
        case 126: turn ? gestures.tilt(0.06) : gestures.pan(CGSize(width: 0, height: step))       // up
        default: super.keyDown(with: e)
        }
    }
    override func mouseDragged(with e: NSEvent) { gestures.pan(CGSize(width: e.deltaX, height: e.deltaY)) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// SwiftUI wrapper. Decorative for VoiceOver: every fact is in the sidebar list.
/// Use AnimatedTerrain, which animates re-fits (C3).
struct TerrainView: NSViewRepresentable {
    let model: TerrainModel
    var insets = EdgeInsets()
    var fillAmount: CGFloat = 0
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero
    var heading: Float = 0
    var pitch: Float = MapCamera.defaultPitch
    var onFieldReady: ((String) -> Void)? = nil
    var onHeights: ((HeightGrid) -> Void)? = nil
    var gestures = MapGestures()
    /// Reduce Motion through the motion seam (system setting or test policy).
    @Environment(\.motion) private var motion
    private var reduceMotion: Bool { motion.reduce }

    func makeCoordinator() -> Coordinator { Coordinator() }
    @MainActor final class Coordinator { var renderer: TerrainRenderer?; var pacer: RenderPacer? }

    func makeNSView(context: Context) -> MTKView {
        let view = MapMTKView()
        // It takes keyboard focus (arrows move the 3D view), so it needs a
        // name even though the map is decorative for VoiceOver (every fact is
        // in the list).
        view.setAccessibilityLabel("Watershed map")
        view.setAccessibilityHelp("Use the list for every river and lake. Arrow keys move the map; Option-arrows turn and tilt it.")
        view.device = MTLCreateSystemDefaultDevice()
        view.colorPixelFormat = .bgra8Unorm
        if MapMode.threeD { view.depthStencilPixelFormat = .depth32Float; view.clearDepth = 1 }
        view.framebufferOnly = true
        view.setAccessibilityElement(false)
        #if DEBUG || KOSA_TEST_HOOKS
        // UI tests read the frame policy here (RenderPacer.debugValue).
        view.setAccessibilityElement(true); view.setAccessibilityRole(.image); view.setAccessibilityIdentifier("map-pacing")
        #endif
        if let device = view.device, let r = TerrainRenderer(device: device) {
            context.coordinator.renderer = r
            view.delegate = r
            r.onFieldReady = onFieldReady
            r.onHeights = onHeights
            r.update(model)
        }
        // COUPLING: the pacer is the only writer of the view's frame rate, pause
        // and redraw properties (RenderPacing.swift). Nothing here sets them.
        let pacer = RenderPacer(view: view, activity: context.coordinator.renderer)
        context.coordinator.pacer = pacer
        context.coordinator.renderer?.pacer = pacer
        apply(view, context)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.renderer?.onFieldReady = onFieldReady
        context.coordinator.renderer?.onHeights = onHeights
        context.coordinator.renderer?.update(model)
        apply(view, context)
    }

    static func dismantleNSView(_ view: MTKView, coordinator: Coordinator) { coordinator.pacer?.invalidate() }

    /// COUPLED (C6): Reduce Motion here is the motion seam's value (`\.motion`,
    /// which folds in the `-KosaMotion reduced` test policy) OR the live system
    /// setting. Do not read the system value alone. Other side: Motion.swift, motionRoot.
    private func apply(_ view: MTKView, _ context: Context) {
        context.coordinator.renderer?.environmentReduceMotion = reduceMotion
        // Interpolated by SwiftUI during a re-fit or zoom (C3): draw exactly what we are given.
        context.coordinator.renderer?.setStage(insets: insets, fillAmount: fillAmount, zoom: zoom, pan: pan, heading: heading, pitch: pitch)
        (view as? MapMTKView)?.gestures = gestures
        context.coordinator.pacer?.forceReduceMotion = reduceMotion || MotionPolicy.forcedReduced
        context.coordinator.pacer?.contentChanged()
    }
}

/// Orders overlapping bakes (T-017): each bake takes a generation number, and
/// only the newest one started may replace the field when it completes. An
/// older bake that finishes late is dropped.
struct BakeGate {
    private(set) var latest = 0
    mutating func begin() -> Int { latest += 1; return latest }
    func accepts(_ generation: Int) -> Bool { generation == latest }
}

/// Carries a non-Sendable value into a completion handler that hops back to
/// the main actor. Only used for values handed over once and never mutated.
final class UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

/// Cloud shadows (T-023) only when the map is drawn at full detail and moving:
/// never at reduced detail (Low Power, heat, a still frame) or under Reduce
/// Motion, where moving shade would be motion for its own sake.
enum CloudShadows {
    static func strength(detail: Int, reduceMotion: Bool) -> Float { detail == 0 && !reduceMotion ? 1 : 0 }
}
