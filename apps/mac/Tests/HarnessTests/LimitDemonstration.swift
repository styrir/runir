import Foundation
import Testing
import TestSupport

/// Hang on purpose, to see that `TestLimit` ends the run with the name of one of them:
/// `RUNIR_TEST_HANG=1 RUNIR_TEST_LIMIT_SECONDS=8 swift test --disable-sandbox --filter LimitDemonstration`
@Suite(.limited, .enabled(if: ProcessInfo.processInfo.environment["RUNIR_TEST_HANG"] == "1")) struct LimitDemonstration {
    @Test func blocksItsThread() { DispatchSemaphore(value: 0).wait() }
    @Test func isNeverResumed() async { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
}
