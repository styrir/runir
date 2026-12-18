import Foundation
import XCTest
@testable import MinniCore

private struct FakeClock: CaptureClock {
    var uptime: TimeInterval
    var idleSeconds: TimeInterval
}
private final class FakeLock: CaptureLockProbe, @unchecked Sendable {
    private let mutex = NSLock()
    private var value = false
    var isLockedOrScreenSaving: Bool { mutex.lock(); defer { mutex.unlock() }; return value }
    func set(_ newValue: Bool) { mutex.lock(); value = newValue; mutex.unlock() }
}
private final class FakeAX: AXElementSource {
    struct Node { let role: String; let subrole: String; let text: String; let children: [Int] }
    let nodes: [Node]
    var reads: [Int] = []
    var largestRequest = 0
    var onRead: ((Int) -> Void)?
    init(_ nodes: [Node]) { self.nodes = nodes }
    func role(_ element: Int) -> String { nodes[element].role }
    func subrole(_ element: Int) -> String { nodes[element].subrole }
    func value(_ element: Int, key: String) -> String? {
        reads.append(element); onRead?(element)
        return key == "AXValue" ? nodes[element].text : nil
    }
    func children(_ element: Int, limit: Int) -> [Int] {
        largestRequest = max(largestRequest, limit)
        return Array(nodes[element].children.prefix(limit))
    }
    func childCount(_ element: Int) -> Int? { nodes[element].children.count }
}

final class CaptureProductionTests: XCTestCase {
    func testTickSelectsIdleIntervalWithInjectedClock() {
        var tick = CaptureTick()
        let schedule = CaptureSchedule()
        XCTAssertTrue(tick.shouldPoll(clock: FakeClock(uptime: 0, idleSeconds: 0), schedule: schedule))
        XCTAssertFalse(tick.shouldPoll(clock: FakeClock(uptime: 3, idleSeconds: 0), schedule: schedule))
        XCTAssertTrue(tick.shouldPoll(clock: FakeClock(uptime: 4, idleSeconds: 0), schedule: schedule))
        XCTAssertFalse(tick.shouldPoll(clock: FakeClock(uptime: 20, idleSeconds: 120), schedule: schedule))
        XCTAssertTrue(tick.shouldPoll(clock: FakeClock(uptime: 34, idleSeconds: 120), schedule: schedule))
    }
    func testStageOneObsidianAndExcludedAppNeverReadContent() {
        let lock = FakeLock(), decision = CaptureDecision(gate: CaptureGate(config: MinniConfig()), lock: lock)
        let obsidian = AppIdentity(bundleID: "md.obsidian", name: "Obsidian")
        let passwords = AppIdentity(bundleID: "com.apple.Passwords", name: "Passwords")
        var reads = 0
        for app in [obsidian, passwords] {
            XCTAssertNotNil(decision.beforeMetadata(app: app))
            let (_, result) = decision.gatedRead(app: app, window: WindowMetadata(title: "Outside"), secureFocus: false) { _ in
                reads += 1; return "must not read"
            }
            XCTAssertNil(result)
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(decision.beforeMetadata(app: obsidian), .personalAreasApp)
        XCTAssertEqual(MenuCaptureState.excluded(.personalAreasApp, app: obsidian, window: WindowMetadata(title: "Outside")).line, "Not capturing · Obsidian (Personal Areas)")
    }
    func testSharedWalkBudgetSecureSkipAndMidWalkLock() {
        let nodes = [
            FakeAX.Node(role: "AXWindow", subrole: "", text: "", children: [1, 2]),
            FakeAX.Node(role: "AXSecureTextField", subrole: "", text: "secret", children: []),
            FakeAX.Node(role: "AXStaticText", subrole: "", text: "visible", children: [])
        ]
        let source = FakeAX(nodes), lock = FakeLock()
        let budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: 40), uptime: { 0 }, shouldStop: { lock.isLockedOrScreenSaving })
        XCTAssertEqual(AXCaptureTraversal.walk(root: 0, source: source, budget: budget), "visible")
        XCTAssertFalse(source.reads.contains(1))
        XCTAssertLessThanOrEqual(source.largestRequest, 4)
        XCTAssertNil(AXCaptureTraversal.walk(root: 0, source: source, budget: budget), "second walk uses the same exhausted node budget")
        let interrupted = FakeAX(nodes)
        interrupted.onRead = { index in if index == 2 { lock.set(true) } }
        let fresh = AXCaptureBudget(uptime: { 0 }, shouldStop: { lock.isLockedOrScreenSaving })
        XCTAssertNil(AXCaptureTraversal.walk(root: 0, source: interrupted, budget: fresh))
        XCTAssertFalse(interrupted.reads.contains(1))
        XCTAssertNil(AXCaptureTraversal.focusedText(element: 1, source: interrupted, budget: fresh))
    }
    func testSecureFocusedFieldSkipsProductionRead() {
        let lock = FakeLock(), decision = CaptureDecision(gate: CaptureGate(config: MinniConfig()), lock: lock)
        var reads = 0
        let (_, result) = decision.gatedRead(app: AppIdentity(bundleID: "dev.editor", name: "Editor"), window: WindowMetadata(title: "Note"), secureFocus: true) { _ in
            reads += 1; return "secret"
        }
        XCTAssertNil(result)
        XCTAssertEqual(reads, 0)
    }
    func testDecisionDiscardsOCRWhenSessionLocksDuringRecognition() {
        let lock = FakeLock(), decision = CaptureDecision(gate: CaptureGate(config: MinniConfig()), lock: lock)
        XCTAssertTrue(decision.beforeOCR())
        struct Recognizer: OCRRecognizer {
            let lock: FakeLock
            func recognize(_ image: Data) throws -> String? { lock.set(true); return "private text" }
        }
        let result = try? InMemoryOCRPipeline.run(capture: { Data([1]) }, recognizer: Recognizer(lock: lock))
        XCTAssertNil(decision.afterOCR(result ?? nil, app: AppIdentity(bundleID: "dev.editor", name: "Editor"), window: WindowMetadata(title: "Note"), secureFocus: false))
        XCTAssertFalse(decision.beforeOCR())
        let stop = CaptureStopSignal(), before = stop.generation
        stop.update { $0.locked = true }
        stop.update { $0.locked = false }
        XCTAssertNotEqual(stop.generation, before, "an in-flight OCR result stays invalid after a brief lock")
    }
    func testMenuHostSurvivesMissingAXURLOnlyForSamePIDAndWindow() {
        var hosts = BrowserHostCache()
        hosts.record(pid: 5, window: 11, urls: ["https://example.org/page"])
        XCTAssertEqual(hosts.host(pid: 5, window: 11, urls: []), "example.org")
        XCTAssertNil(hosts.host(pid: 5, window: 12, urls: []))
        XCTAssertNil(hosts.host(pid: 6, window: 11, urls: []))
    }
}
