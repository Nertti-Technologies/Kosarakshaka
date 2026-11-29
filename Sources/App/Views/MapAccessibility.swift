import SwiftUI
import KosaCore

/// Words for one map fact. Tier and state are always spoken, never left to the
/// river's colour (Differentiate Without Colour).
enum MapSpeech {
    static func label(_ s: MapSource, lakeThreshold: Int64) -> String {
        let shape = s.single || s.bytes >= lakeThreshold ? (s.kind == .protected ? "Reservoir" : "Lake") : "River"
        let water: String = switch s.kind {
        case .safe: "safe, clear water"
        case .review: "review first, silty water"
        case .protected: "protected, dammed"
        }
        let state: String? = switch s.state {
        case .idle: nil
        case .selected: "selected"
        case .running: "being cleaned"
        case .removed: "drained"
        case .failed: "cleanup failed"
        case .skipped: "skipped"
        }
        return [shape, s.name, Bytes.format(s.bytes), water, state].compactMap { $0 }.joined(separator: ", ")
    }
    static func sea(used: Int64, total: Int64) -> String { "Sea: used space, \(Bytes.format(used)) of \(Bytes.format(total))" }
    static func flats(free: Int64) -> String { "Tidal flats: free now, \(Bytes.format(free))" }
}

/// The map for VoiceOver: one element per fact, whatever is drawn or labelled
/// on screen (labels that do not fit become pins, and compact windows hide
/// most). The drawn labels are hidden from VoiceOver so nothing is read twice.
struct MapFacts: View {
    @Environment(AppModel.self) private var model
    @Namespace private var rotor

    var body: some View {
        let terrain = model.terrain
        let byId = Dictionary(uniqueKeysWithValues: model.targets.map { ($0.id, $0) })
        let sources = terrain.sources.sorted { $0.bytes > $1.bytes }
        Color.clear
            .allowsHitTesting(false)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Map")
            .accessibilityIdentifier("map")
            .accessibilityChildren {
                Self.fact(MapSpeech.sea(used: terrain.total - terrain.free, total: terrain.total)).accessibilityIdentifier("map-sea")
                Self.fact(MapSpeech.flats(free: terrain.free)).accessibilityIdentifier("map-flats")
                ForEach(sources) { s in
                    let target = byId[s.id]
                    let selectable = s.kind != .protected && target != nil && model.run.map(\.isFinished) != false && model.settled[s.id] == nil
                    Self.fact(MapSpeech.label(s, lakeThreshold: terrain.lakeThreshold), button: selectable)
                        .accessibilityIdentifier("map-\(s.name)")
                        .accessibilityAddTraits(s.state == .selected ? .isSelected : [])
                        .accessibilityAction { if let target, selectable { model.toggle(target) } }   // the default (press) action
                        .accessibilityAction(named: "Toggle selection") { if let target, selectable { model.toggle(target) } }
                        .accessibilityAction(named: "Show in list") { model.showList = true; model.compactListExpanded = true }
                        .accessibilityRotorEntry(id: s.id, in: rotor)
                }
                ForEach(model.coverageGaps) { c in
                    Self.fact("Not scanned, \(c.rootDisplay)").accessibilityRotorEntry(id: "gap|" + c.id, in: rotor)
                }
            }
            .accessibilityRotor("Safe") { entries(sources.filter { $0.kind == .safe }) }
            .accessibilityRotor("Review") { entries(sources.filter { $0.kind == .review }) }
            .accessibilityRotor("Protected") { entries(sources.filter { $0.kind == .protected }) }
            .accessibilityRotor("Not scanned") {
                ForEach(model.coverageGaps) { c in AccessibilityRotorEntry("\(c.rootDisplay)", id: "gap|" + c.id, in: rotor) }
            }
    }

    /// A spoken fact with nothing drawn. Not a Text: it is never on screen, so
    /// it must not be judged as visible text (contrast against the map behind).
    /// Its role is an image (a part of the map's picture) unless it can be acted on.
    static func fact(_ label: String, button: Bool = false) -> some View {
        Color.clear.accessibilityElement().accessibilityLabel(label)
            .accessibilityAddTraits(button ? .isButton : .isImage)
    }

    @AccessibilityRotorContentBuilder
    private func entries(_ list: [MapSource]) -> some AccessibilityRotorContent {
        ForEach(list) { s in AccessibilityRotorEntry("\(s.name), \(Bytes.format(s.bytes))", id: s.id, in: rotor) }
    }
}
