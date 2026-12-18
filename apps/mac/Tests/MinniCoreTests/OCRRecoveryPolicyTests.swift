import Foundation
import XCTest
@testable import MinniCore

final class OCRRecoveryPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func fail(_ policy: inout OCRRecoveryPolicy, times: Int, at now: Date) -> [Bool] {
        (0..<times).map { _ in policy.record(recognitionFailed: true, now: now) }
    }

    func testRelaunchesOnlyOnFifthConsecutiveFailure() {
        var policy = OCRRecoveryPolicy()
        XCTAssertEqual(fail(&policy, times: 5, at: start), [false, false, false, false, true])
        XCTAssertEqual(policy.lastRelaunch, start)
    }

    func testSuccessResetsTheStreak() {
        var policy = OCRRecoveryPolicy()
        _ = fail(&policy, times: 4, at: start)
        XCTAssertFalse(policy.record(recognitionFailed: false, now: start))
        XCTAssertEqual(fail(&policy, times: 4, at: start), [false, false, false, false])
        XCTAssertNil(policy.lastRelaunch)
    }

    func testPersistedRelaunchHoldsBackUntilTheCooldownEnds() {
        var policy = OCRRecoveryPolicy(lastRelaunch: start)
        let tooSoon = start.addingTimeInterval(OCRRecoveryPolicy.cooldown - 1)
        XCTAssertFalse(fail(&policy, times: 8, at: tooSoon).contains(true))
        XCTAssertEqual(policy.lastRelaunch, start)
        let later = start.addingTimeInterval(OCRRecoveryPolicy.cooldown)
        XCTAssertTrue(policy.record(recognitionFailed: true, now: later))
        XCTAssertEqual(policy.lastRelaunch, later)
    }
}
