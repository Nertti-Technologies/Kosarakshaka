import Foundation
import Testing
@testable import Kosarakshaka

@Suite("Seasons") struct SeasonTests {
    let cal = Calendar(identifier: .gregorian)
    func day(_ m: Int, _ d: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: m, day: d, hour: 12))! }

    @Test func climateFromRegionAndTimeZone() {
        #expect(Climate.of(region: "IN", timeZone: "Asia/Kolkata") == .monsoon)
        #expect(Climate.of(region: nil, timeZone: "Asia/Kolkata") == .monsoon)
        #expect(Climate.of(region: "AU", timeZone: "Australia/Sydney") == .temperateSouth)
        #expect(Climate.of(region: "GB", timeZone: "Europe/London") == .temperateNorth)
        #expect(Climate.of(region: nil, timeZone: "Pacific/Auckland") == .temperateSouth)
    }

    @Test func indiaFollowsTheMonsoonYear() {
        #expect(SeasonCalendar.look(on: day(1, 15), climate: .monsoon, calendar: cal).season == .winter)
        #expect(SeasonCalendar.look(on: day(4, 25), climate: .monsoon, calendar: cal).season == .summer)
        #expect(SeasonCalendar.look(on: day(8, 1), climate: .monsoon, calendar: cal).season == .monsoon)
        #expect(SeasonCalendar.look(on: day(10, 25), climate: .monsoon, calendar: cal).season == .postMonsoon)
    }

    @Test func theSouthernYearIsFlipped() {
        #expect(SeasonCalendar.look(on: day(7, 15), climate: .temperateNorth, calendar: cal).season == .summer)
        #expect(SeasonCalendar.look(on: day(7, 15), climate: .temperateSouth, calendar: cal).season == .winter)
    }

    /// The land never jumps: one day's change is small everywhere in the year.
    @Test func seasonsBlendDayByDay() {
        for climate in [Climate.monsoon, .temperateNorth, .temperateSouth] {
            var prev = SeasonCalendar.look(on: day(1, 1), climate: climate, calendar: cal).look
            for n in 1...365 {
                let look = SeasonCalendar.look(on: cal.date(byAdding: .day, value: n, to: day(1, 1))!, climate: climate, calendar: cal).look
                #expect(abs(look.snowLine - prev.snowLine) < 0.02, "snow line jumped on day \(n)")
                #expect(abs(look.grass1.y - prev.grass1.y) < 0.02, "grass jumped on day \(n)")
                prev = look
            }
        }
    }

    @Test func packedLayoutMatchesTheShader() { #expect(SeasonLook.of(.summer).packed.count == 16) }
}
