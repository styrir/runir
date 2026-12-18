import TestSupport
import TestSupportLoad
import XCTest

/// Puts every test of this bundle under `TestLimit`, also when only some of them are run.
private final class LimitObserver: NSObject, XCTestObservation, @unchecked Sendable {
    static let shared = LimitObserver()
    private let lock = NSLock()
    private var running: [String: UUID] = [:]

    func testCaseWillStart(_ testCase: XCTestCase) {
        let name = testCase.name, id = TestLimit.shared.started(name)
        lock.withLock { running[name] = id }
    }
    func testCaseDidFinish(_ testCase: XCTestCase) {
        if let id = lock.withLock({ running.removeValue(forKey: testCase.name) }) { TestLimit.shared.finished(id) }
    }
}

@_cdecl("testBundleDidLoad") func testBundleDidLoad() {
    testSupportKeepLoader()
    XCTestObservationCenter.shared.addTestObserver(LimitObserver.shared)
}
