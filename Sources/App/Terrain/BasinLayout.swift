import Foundation
import CoreGraphics

/// One thing drawn on the map: a river (folder of many files) or a lake
/// (a single file over the threshold, or anything protected).
struct MapSource: Equatable, Identifiable, Sendable {
    enum Kind: String, Sendable { case safe, review, protected }
    enum State: String, Sendable { case idle, selected, running, removed, failed, skipped }
    let id: String
    var name: String
    var bytes: Int64
    var kind: Kind
    var single: Bool
    var category: String
    var path: String
    var tool: String
    var rejected: Bool
    var state: State
    /// The project folder for project build output (T-016); its sources share one tributary.
    var project: String? = nil
    /// Days since anything in it changed (newest file), for the age overlay (T-041).
    var ageDays: Int? = nil
}

/// Deterministic layout in a fixed 1440×1080 "stage". The renderer paints
/// rivers here and the SwiftUI overlay places labels here.
///
/// NOTE (coupling, deliberate): the label positions and the painted rivers must
/// agree, so both read this one layout rather than computing positions twice.
/// The agreement also holds in time: see the C3 notes on MapLabels
/// (WatershedView.swift) and TerrainView (TerrainRenderer.swift).
struct BasinLayout: Equatable, Sendable {
    static let stage = CGSize(width: 1440, height: 1080)
    static let sea = (cx: 1500.0, cy: 1140.0, r: 760.0)
    static let junctions: [String: SIMD2<Float>] = ["A": [300, 330], "B": [560, 296], "C": [830, 292], "K": [1200, 330], "D": [440, 770]]
    static let springSlots: [String: [SIMD2<Float>]] = [
        "A": [[160, 140], [60, 300], [250, 70]],
        "B": [[480, 150], [668, 214], [580, 70]],
        "C": [[790, 140], [960, 120], [880, 56]],
        "K": [[1236, 120], [1110, 80]],
        "D": [[20, 620], [120, 920], [360, 1060], [200, 720]],
    ]
    static let lakeSlots: [SIMD2<Float>] = [[1040, 230], [1180, 330], [560, 862], [500, 590], [250, 470], [720, 990]]
    static let protectedFirst = [0, 1, 4, 2, 3, 5], othersFirst = [2, 3, 5, 4, 0, 1]

    struct Spring: Equatable, Sendable { var source: MapSource; var group: String; var at: SIMD2<Float>; var members: [String]?; var combinedCount: Int }
    struct Lake: Equatable, Sendable { var source: MapSource; var center: SIMD2<Float>; var radius: Float }

    var springs: [Spring] = []
    var lakes: [Lake] = []
    var rejected: [(source: MapSource, at: SIMD2<Float>)] = []

    static func == (a: BasinLayout, b: BasinLayout) -> Bool { a.springs == b.springs && a.lakes == b.lakes && a.rejected.map(\.source) == b.rejected.map(\.source) }

    init(sources: [MapSource], lakeThreshold: Int64) {
        func isLake(_ s: MapSource) -> Bool { s.kind == .protected || (s.single && s.bytes >= lakeThreshold) }
        var used = Set<Int>()
        for s in sources.filter({ isLake($0) && !$0.rejected }).sorted(by: { $0.bytes > $1.bytes }) {
            guard let slot = (s.kind == .protected ? Self.protectedFirst : Self.othersFirst).first(where: { !used.contains($0) }) else { continue }
            used.insert(slot)
            lakes.append(Lake(source: s, center: Self.lakeSlots[slot], radius: Float(max(18, min(70, (Double(s.bytes) / 1e9).squareRoot() * 10)))))
        }
        var groups: [String: [MapSource]] = ["A": [], "B": [], "C": [], "K": [], "D": []]
        var flip = 0
        var streams = sources.filter { !isLake($0) && !$0.rejected }
        // One project, one tributary (T-016): its build folders join into one stream.
        var byProject: [String: [MapSource]] = [:]
        for s in streams { if let p = s.project { byProject[p, default: []].append(s) } }
        var memberIds: [String: [String]] = [:]
        for (p, list) in byProject where list.count > 1 {
            streams.removeAll { $0.project == p }
            var merged = list.max { $0.bytes < $1.bytes }!
            merged.name = (p as NSString).lastPathComponent
            merged.bytes = list.reduce(0) { $0 + $1.bytes }
            merged.kind = list.contains { $0.kind == .review } ? .review : .safe
            merged.state = list.allSatisfy { $0.state == .removed } ? .removed : (list.contains { $0.state == .selected } ? .selected : .idle)
            memberIds[merged.id] = list.map(\.id)
            streams.append(merged)
        }
        for s in streams.sorted(by: { $0.bytes > $1.bytes }) {
            var g: String
            if s.path.contains("Developer/Xcode") || s.path.contains("Developer/CoreSimulator") || s.tool == "Xcode" || s.tool == "Simulator" { g = "A" }
            else if s.category == "package_cache" { g = flip % 2 == 0 ? "B" : "C"; flip += 1 }
            else if s.category == "build_artifact" { g = "D" }
            else { g = "K" }
            groups[g, default: []].append(s)
        }
        for g in ["A", "B", "C", "K", "D"] {
            let list = groups[g] ?? [], slots = Self.springSlots[g]!
            for (i, s) in list.enumerated() {
                if list.count <= slots.count || i < slots.count - 1 {
                    let members = memberIds[s.id]
                    springs.append(Spring(source: s, group: g, at: slots[i], members: members, combinedCount: members?.count ?? 1))
                }
                else if i == slots.count - 1 {
                    // The last slot carries everything that does not fit, as one combined stream.
                    let rest = Array(list[i...])
                    let restIds = rest.flatMap { memberIds[$0.id] ?? [$0.id] }
                    var merged = s
                    merged.name = "\(rest.count) smaller sources"
                    merged.bytes = rest.reduce(0) { $0 + $1.bytes }
                    merged.kind = rest.contains { $0.kind == .review } ? .review : .safe
                    merged.state = rest.allSatisfy { $0.state == .removed } ? .removed : (rest.contains { $0.state == .selected } ? .selected : .idle)
                    springs.append(Spring(source: merged, group: g, at: slots[i], members: restIds, combinedCount: restIds.count))
                }
            }
        }
        let spots: [SIMD2<Float>] = [[18, 470], [600, 1040]]
        rejected = sources.filter(\.rejected).prefix(2).enumerated().map { (source: $0.element, at: spots[$0.offset]) }
    }

    /// 0.30 is "disk full"; free space lowers the sea over the coastal shelf.
    ///
    /// COUPLED with the basin floor in Terrain.metal (fieldKernel), with no call
    /// between them: the floor must stay below this function's lowest value
    /// (0.2325, an empty disk), or the sea drains away and rivers have no water to
    /// reach. Change the two together. The shader also bends the shelf's
    /// coastline only inside d < 1.02 of `sea`, so lakes and springs must stay
    /// placed beyond that (today the nearest, lake slot (720, 990), is at 1.045).
    ///
    /// Free space sets the WIDTH of the flats band, not how much of the sea
    /// drains: the shelf (Terrain.metal) falls 0.15 over the sea's radius, so
    /// 0.0675 lowers the waterline at most 45% of the way in. Draining further
    /// shrank the sea to a small round pool in the corner, which read as a pond.
    static func seaLevel(free: Int64, total: Int64) -> Float {
        0.30 - Float(max(0, min(1, Double(free) / Double(max(1, total))))) * 0.0675
    }
}
