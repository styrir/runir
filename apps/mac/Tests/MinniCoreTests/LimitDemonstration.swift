import XCTest

/// Hangs on purpose, to see that `TestLimit` ends the run with this test's name:
/// `RUNIR_TEST_HANG=1 RUNIR_TEST_LIMIT_SECONDS=8 swift test --disable-sandbox --filter LimitDemonstration`
final class LimitDemonstration: XCTestCase {
    func testThatHangs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RUNIR_TEST_HANG"] == "1", "hangs on purpose")
        DispatchSemaphore(value: 0).wait()
    }
}
