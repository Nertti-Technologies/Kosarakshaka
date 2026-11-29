import Foundation
import simd

/// The land's look for the time of year. Only the land changes (grass, forest,
/// snowline, dryness, frost): water, the sea and the exposed flats carry data
/// and look the same in every season.
///
/// The season comes from the date and the Mac's region (no location, no
/// network). Neighbouring seasons blend day by day, so the map never jumps.
enum Climate: Equatable {
    case temperateNorth, temperateSouth
    /// South Asia: winter, summer, monsoon and post-monsoon.
    case monsoon

    /// Regions whose year follows the monsoon (by ISO region code).
    static let monsoonRegions: Set<String> = ["IN", "BD", "NP", "LK", "BT", "PK", "MM"]
    /// Southern-hemisphere temperate regions.
    static let southRegions: Set<String> = ["AU", "NZ", "AR", "CL", "UY", "ZA", "LS", "SZ", "FK"]

    static func of(region: String?, timeZone: String) -> Climate {
        if let r = region?.uppercased() {
            if monsoonRegions.contains(r) { return .monsoon }
            if southRegions.contains(r) { return .temperateSouth }
        }
        // Without a region, the time zone is a fair guide.
        if ["Asia/Kolkata", "Asia/Calcutta", "Asia/Dhaka", "Asia/Kathmandu", "Asia/Colombo", "Asia/Thimphu", "Asia/Karachi"].contains(timeZone) { return .monsoon }
        if timeZone.hasPrefix("Australia/") || timeZone.hasPrefix("Antarctica/") || ["Pacific/Auckland", "America/Santiago", "America/Argentina/Buenos_Aires", "America/Montevideo", "Africa/Johannesburg"].contains(timeZone) { return .temperateSouth }
        return .temperateNorth
    }
}

enum Season: String, CaseIterable {
    case winter, spring, summer, autumn, monsoon, postMonsoon

    var name: String {
        switch self {
        case .winter: "Winter"; case .spring: "Spring"; case .summer: "Summer"; case .autumn: "Autumn"
        case .monsoon: "Monsoon"; case .postMonsoon: "Post-monsoon"
        }
    }
}

/// The shader's seasonal inputs.
struct SeasonLook: Equatable {
    var grass1: SIMD3<Float>, grass2: SIMD3<Float>, forest: SIMD3<Float>
    /// Height where snow begins (the land runs 0.3 at the coast to about 1).
    var snowLine: Float
    /// Patchy autumn colour in the forests, 0…1.
    var autumn: Float
    /// Parched lowlands, 0…1.
    var dry: Float
    /// Frost and a dusting of snow on open ground, 0…1.
    var frost: Float
    /// Rain-soaked: darker soil, deeper greens, 0…1.
    var wet: Float

    /// Laid out exactly like `season[16]` in Terrain.metal's Uniforms.
    var packed: [Float] {
        [grass1.x, grass1.y, grass1.z, grass2.x, grass2.y, grass2.z, forest.x, forest.y, forest.z, snowLine, autumn, dry, frost, wet, 0, 0]
    }

    static func mix(_ a: SeasonLook, _ b: SeasonLook, _ t: Float) -> SeasonLook {
        SeasonLook(grass1: simd_mix(a.grass1, b.grass1, SIMD3(repeating: t)), grass2: simd_mix(a.grass2, b.grass2, SIMD3(repeating: t)),
                   forest: simd_mix(a.forest, b.forest, SIMD3(repeating: t)), snowLine: a.snowLine + (b.snowLine - a.snowLine) * t,
                   autumn: a.autumn + (b.autumn - a.autumn) * t, dry: a.dry + (b.dry - a.dry) * t,
                   frost: a.frost + (b.frost - a.frost) * t, wet: a.wet + (b.wet - a.wet) * t)
    }

    static func of(_ s: Season, climate: Climate = .temperateNorth) -> SeasonLook {
        switch (s, climate) {
        // South Asia: a cool, dry winter (snow only on the high peaks) and a
        // fiercer, more parched summer than a temperate one.
        case (.winter, .monsoon): SeasonLook(grass1: [0.52, 0.56, 0.36], grass2: [0.39, 0.46, 0.27], forest: [0.21, 0.31, 0.19], snowLine: 0.63, autumn: 0.05, dry: 0.15, frost: 0, wet: 0)
        case (.summer, .monsoon): SeasonLook(grass1: [0.68, 0.59, 0.40], grass2: [0.52, 0.49, 0.31], forest: [0.27, 0.32, 0.19], snowLine: 0.76, autumn: 0, dry: 0.85, frost: 0, wet: 0)
        case (.winter, _): SeasonLook(grass1: [0.58, 0.58, 0.50], grass2: [0.45, 0.47, 0.38], forest: [0.19, 0.26, 0.20], snowLine: 0.57, autumn: 0, dry: 0.1, frost: 0.35, wet: 0)
        case (.spring, _): SeasonLook(grass1: [0.50, 0.62, 0.32], grass2: [0.36, 0.52, 0.24], forest: [0.21, 0.35, 0.18], snowLine: 0.64, autumn: 0, dry: 0, frost: 0, wet: 0.15)
        case (.summer, _): SeasonLook(grass1: [0.60, 0.58, 0.36], grass2: [0.40, 0.48, 0.26], forest: [0.22, 0.32, 0.18], snowLine: 0.76, autumn: 0, dry: 0.45, frost: 0, wet: 0)
        case (.autumn, _): SeasonLook(grass1: [0.58, 0.54, 0.36], grass2: [0.47, 0.45, 0.27], forest: [0.28, 0.30, 0.17], snowLine: 0.68, autumn: 0.75, dry: 0.2, frost: 0, wet: 0)
        case (.monsoon, _): SeasonLook(grass1: [0.38, 0.55, 0.26], grass2: [0.26, 0.44, 0.20], forest: [0.14, 0.30, 0.15], snowLine: 0.70, autumn: 0, dry: 0, frost: 0, wet: 0.7)
        case (.postMonsoon, _): SeasonLook(grass1: [0.47, 0.58, 0.33], grass2: [0.33, 0.48, 0.24], forest: [0.18, 0.33, 0.18], snowLine: 0.68, autumn: 0.12, dry: 0.08, frost: 0, wet: 0.2)
        }
    }
}

enum SeasonCalendar {
    /// Each season's middle, as day of the year (northern dates).
    static func anchors(_ c: Climate) -> [(day: Double, season: Season)] {
        switch c {
        case .monsoon: [(10, .winter), (115, .summer), (213, .monsoon), (298, .postMonsoon)]
        case .temperateNorth: [(15, .winter), (105, .spring), (196, .summer), (293, .autumn)]
        case .temperateSouth: [(15, .summer), (105, .autumn), (196, .winter), (293, .spring)]
        }
    }

    /// The season and the blended look on a day. Each season holds near its
    /// middle and blends into the next over the weeks between.
    static func look(on date: Date, climate: Climate, calendar: Calendar) -> (season: Season, look: SeasonLook) {
        let day = Double(calendar.ordinality(of: .day, in: .year, for: date) ?? 1)
        let a = anchors(climate)
        for i in a.indices {
            let from = a[i], to = a[(i + 1) % a.count]
            let end = to.day + (i + 1 == a.count ? 365 : 0)
            let d = day < from.day && i + 1 == a.count ? day + 365 : day
            guard d >= from.day && d < end else { continue }
            let x = (d - from.day) / (end - from.day)
            // Hold each season for the middle of its span; blend over the rest.
            let t = Float(min(1, max(0, (x - 0.35) / 0.5)))
            let s = t * t * (3 - 2 * t)
            return (s < 0.5 ? from.season : to.season, SeasonLook.mix(SeasonLook.of(from.season, climate: climate), SeasonLook.of(to.season, climate: climate), s))
        }
        let first = a[0].season
        return (first, SeasonLook.of(first, climate: climate))
    }

    /// This Mac's climate. Debug builds take `-KosaClimate north|south|monsoon` to preview another.
    static var localClimate: Climate {
        #if DEBUG || KOSA_TEST_HOOKS
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-KosaClimate"), i + 1 < args.count {
            switch args[i + 1] { case "north": return .temperateNorth; case "south": return .temperateSouth; case "monsoon": return .monsoon; default: break }
        }
        #endif
        return Climate.of(region: Locale.current.region?.identifier, timeZone: TimeZone.current.identifier)
    }

    /// Today, for this Mac. Debug builds take `-KosaSeason <name>` to preview a season.
    static func current(now: Date = Date()) -> (season: Season, look: SeasonLook) {
        #if DEBUG || KOSA_TEST_HOOKS
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-KosaSeason"), i + 1 < args.count, let s = Season(rawValue: args[i + 1]) {
            return (s, SeasonLook.of(s, climate: localClimate))
        }
        #endif
        return look(on: now, climate: localClimate, calendar: Calendar(identifier: .gregorian))
    }
}
