import Foundation
import XCTest
@testable import MinniCore

/// Expected bounds are written out as local wall-clock times with their offsets,
/// independent of the resolver's arithmetic.
final class NamedDayTests: XCTestCase {
    private let moscow = TimeZone(identifier: "Europe/Moscow")!
    private func ms(_ iso: String) throws -> Int64 { try Clock.parse(iso) }

    func testYesterdayIsThePriorLocalCalendarDayInTheSystemZone() throws {
        let chicago = TimeZone(identifier: "America/Chicago")!
        let range = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2026-12-19T18:00:00.000Z"), systemTimeZone: chicago)
        XCTAssertEqual(range.start, try ms("2026-12-18T00:00:00.000-06:00"))
        XCTAssertEqual(range.end, try ms("2026-12-18T23:59:59.999-06:00"))
        XCTAssertEqual(range.timeZone.identifier, "America/Chicago")
    }

    func testJustAfterLocalMidnightYesterdayIsStillTheCalendarDayBefore() throws {
        let chicago = TimeZone(identifier: "America/Chicago")!
        // At 00:00:00.000 local on Dec 19, yesterday is Dec 18. One millisecond earlier the local date is
        // still Dec 18, so yesterday is Dec 17.
        let atMidnight = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2026-12-19T00:00:00.000-06:00"), systemTimeZone: chicago)
        XCTAssertEqual(atMidnight.start, try ms("2026-12-18T00:00:00.000-06:00"))
        let justBefore = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2026-12-18T23:59:59.999-06:00"), systemTimeZone: chicago)
        XCTAssertEqual(justBefore.start, try ms("2026-12-17T00:00:00.000-06:00"))
        XCTAssertEqual(justBefore.end, try ms("2026-12-17T23:59:59.999-06:00"))
    }

    func testShortAndLongDaylightSavingDaysKeepTheirLocalLength() throws {
        let newYork = TimeZone(identifier: "America/New_York")!
        let short = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2026-03-09T12:00:00.000-04:00"), systemTimeZone: newYork)
        XCTAssertEqual(short.start, try ms("2026-03-08T00:00:00.000-05:00"))
        XCTAssertEqual(short.end, try ms("2026-03-08T23:59:59.999-04:00"))
        XCTAssertEqual(short.end - short.start + 1, 23 * 3_600_000)
        let long = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2026-11-02T12:00:00.000-05:00"), systemTimeZone: newYork)
        XCTAssertEqual(long.start, try ms("2026-11-01T00:00:00.000-04:00"))
        XCTAssertEqual(long.end, try ms("2026-11-01T23:59:59.999-05:00"))
        XCTAssertEqual(long.end - long.start + 1, 25 * 3_600_000)
    }

    func testAnExplicitTimezoneOverridesTheSystemZone() throws {
        let range = try NamedDay.resolve(day: "yesterday", timeZoneID: "America/Chicago", now: ms("2026-12-19T18:00:00.000Z"), systemTimeZone: moscow)
        XCTAssertEqual(range.start, try ms("2026-12-18T00:00:00.000-06:00"))
        XCTAssertEqual(range.end, try ms("2026-12-18T23:59:59.999-06:00"))
    }

    func testUnknownDaysAndInvalidZonesAreRejected() throws {
        let now = try ms("2026-12-19T18:00:00.000Z")
        XCTAssertThrowsError(try NamedDay.resolve(day: "tomorrow", timeZoneID: nil, now: now, systemTimeZone: moscow))
        XCTAssertThrowsError(try NamedDay.resolve(day: "yesterday", timeZoneID: "Mars/Olympus", now: now, systemTimeZone: moscow)) { error in
            XCTAssertFalse(String(describing: error).contains("America/Chicago"), "the refusal must not name the zone the trials state")
        }
        XCTAssertThrowsError(try NamedDay.resolve(day: "yesterday", timeZoneID: "", now: now, systemTimeZone: moscow))
        XCTAssertThrowsError(try NamedDay.resolve(day: "yesterday", timeZoneID: "+03:00", now: now, systemTimeZone: moscow))
    }

    func testADayAfterAMidnightJumpStillStartsAtThePriorDaysOwnMidnight() throws {
        // In America/Santiago, 2024-09-08 begins at 01:00 local (clocks jump from midnight).
        // Yesterday, Sep 7, runs 00:00 -04:00 through the jump.
        let santiago = TimeZone(identifier: "America/Santiago")!
        let range = try NamedDay.resolve(day: "yesterday", timeZoneID: nil, now: ms("2024-09-08T14:00:00.000Z"), systemTimeZone: santiago)
        XCTAssertEqual(range.start, try ms("2024-09-07T04:00:00.000Z"))
        XCTAssertEqual(range.end, try ms("2024-09-08T03:59:59.999Z"))
    }
}
