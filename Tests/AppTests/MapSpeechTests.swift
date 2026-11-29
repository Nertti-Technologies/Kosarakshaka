import Foundation
import Testing
@testable import Kosarakshaka

@Suite("Map speech") struct MapSpeechTests {
    func source(_ kind: MapSource.Kind, _ state: MapSource.State = .idle, bytes: Int64 = 12_000_000_000, single: Bool = false) -> MapSource {
        MapSource(id: "x", name: "DerivedData", bytes: bytes, kind: kind, single: single, category: "build_artifact", path: "~/x", tool: "Xcode", rejected: false, state: state)
    }
    @Test func tierAndStateAreSpokenNotOnlyColoured() {
        #expect(MapSpeech.label(source(.safe, .selected, bytes: 2_000_000_000), lakeThreshold: 5_000_000_000) == "River, DerivedData, 2.0 GB, safe, clear water, selected")
        #expect(MapSpeech.label(source(.review), lakeThreshold: 5_000_000_000).hasPrefix("Lake, DerivedData"))
        #expect(MapSpeech.label(source(.review), lakeThreshold: 5_000_000_000).contains("review first, silty water"))
        #expect(MapSpeech.label(source(.protected, single: true), lakeThreshold: 5_000_000_000).hasPrefix("Reservoir"))
        #expect(MapSpeech.label(source(.safe, .removed, bytes: 1), lakeThreshold: 5_000_000_000).hasSuffix("drained"))
        #expect(MapSpeech.label(source(.safe, .failed, bytes: 1), lakeThreshold: 5_000_000_000).hasSuffix("cleanup failed"))
    }
}

