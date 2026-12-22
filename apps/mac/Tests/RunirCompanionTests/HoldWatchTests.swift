import Accelerate
import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirTestRun

/// The watchdog that times the main thread in a test run. It is tried here on a thread of its own with a run loop,
/// which stands in for the app's main thread: the real one belongs to the test runner.
@Suite(.limited)
struct HoldWatchTests {
    @Test func aTurnThatWorksTooLongIsRecordedWithItsLengthAndStack() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        thread.perform { burn(seconds: 0.15) }
        let hold = try #require(thread.holds(atLeast: 1).first)
        #expect(hold.processorMs >= 140 && hold.heldMs >= 140)
        #expect(hold.blockedMs < 60, "working is not waiting")
        #expect(hold.stack.contains { $0.contains("burn") }, "the stack names what held it: \(hold.stack)")
    }

    /// Work that waits for memory runs few instructions in its time. On a core of its own it is a hold for as long as it
    /// lasts all the same. Other tests take cores away from this one, so it is tried until one try had a core to itself.
    @Test func workThatWaitsForMemoryIsRecordedInFull() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        let table = Wandering()
        var said: [String] = []
        for _ in 0..<100 {
            let done = DispatchSemaphore(value: 0)
            thread.perform { table.wander(milliseconds: 300); done.signal() }
            done.wait()
            Thread.sleep(forTimeInterval: 0.03)
            let holds = thread.holds(atLeast: 0)
            said = holds.map(\.line)
            if holds.contains(where: { $0.heldMs >= 290 }) { return }
        }
        Issue.record("300 ms of work were recorded as \(said.suffix(5))")
    }

    /// macOS takes a while over an app that starts, and only that is forgiven.
    @Test func onlyTheFirstTwoSecondsAreTheLaunch() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        thread.perform { burn(seconds: 0.15) }
        #expect(try #require(thread.holds(atLeast: 1).first).during == "launch")
        Thread.sleep(forTimeInterval: 2.1)
        thread.perform { burn(seconds: 0.15) }
        #expect(try #require(thread.holds(atLeast: 2).last).during == "after the launch")
    }

    @Test func aTurnThatWaitsTooLongIsRecordedThoughItUsesNoProcessor() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        let gate = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { gate.signal() }
        thread.perform { gate.wait() }
        let hold = try #require(thread.holds(atLeast: 1).first)
        #expect(hold.blockedMs > 100 && hold.processorMs < 60)
    }

    /// Another build can keep the processor from a thread for seconds. That is not the app's doing, so half a second
    /// in which the thread was ready and got nothing done counts for nothing, and half a second of waiting counts.
    @Test func timeWithoutAProcessorIsNotTimeBlocked() {
        let half: UInt64 = 500_000_000, work: UInt64 = 20_000_000
        #expect(HoldWatch.blocked(passed: half, worked: 0, waitedBefore: false, waitsNow: false) == 0)
        #expect(HoldWatch.blocked(passed: half, worked: 0, waitedBefore: true, waitsNow: true) == half)
        #expect(HoldWatch.blocked(passed: half, worked: work, waitedBefore: true, waitsNow: true) == half - work)
        #expect(HoldWatch.blocked(passed: half, worked: 0, waitedBefore: false, waitsNow: true) == half / 2)
        #expect(HoldWatch.blocked(passed: work, worked: half, waitedBefore: true, waitsNow: true) == 0)
    }

    /// Nor is it the app's doing that a slow or crowded core takes longer over the same work.
    @Test func disturbedWorkCountsAsUndisturbed() {
        let start = HoldWatch.Work(time: 100_000_000, instructions: 700_000_000)
        // As much work twice: a tenth of a second when undisturbed, and then four tenths.
        let calm = HoldWatch.Work(time: 200_000_000, instructions: 1_400_000_000)
        let crowded = HoldWatch.Work(time: 600_000_000, instructions: 2_100_000_000)
        #expect(calm.time(since: start) == 100_000_000)
        #expect(crowded.time(since: calm) == 100_000_000)
        #expect(start.time(since: calm) == 0)
        // Where the kernel counts no instructions, it is the time it took.
        #expect(HoldWatch.Work(time: 300, instructions: nil).time(since: HoldWatch.Work(time: 100, instructions: nil)) == 200)
    }

    /// The number of instructions excuses a disturbed core and nothing else.
    @Test func timeCountsInFullUnlessTheCoreWasDisturbed() {
        let ms: UInt64 = 1_000_000, start = HoldWatch.Work(time: 50 * ms, instructions: 0)
        // 300 ms that 700 million instructions account for a third of.
        let after = HoldWatch.Work(time: 350 * ms, instructions: 700_000_000)
        #expect(after.held(since: start, passed: 301 * ms, blocked: 0) == 300 * ms, "the clock agrees")
        #expect(after.held(since: start, passed: 351 * ms, blocked: 50 * ms) == 350 * ms)
        #expect(after.held(since: start, passed: 400 * ms, blocked: 0) == 100 * ms, "it was ready for 100 ms and had no core")
        let slowly = HoldWatch.Work(time: 350 * ms, instructions: 700_000_000, slowTime: 200 * ms)
        #expect(slowly.held(since: start, passed: 301 * ms, blocked: 0) == 300 * ms, "a slow core is no excuse either")
        // A turn can begin between two things the watching thread does.
        #expect(HoldWatch.Span(clock: 10).passed(at: 5) == 0 && HoldWatch.Span(clock: 10).passed(at: 15) == 5)
        // Where the kernel counts no instructions, there is no excuse.
        #expect(HoldWatch.Work(time: 300).held(since: HoldWatch.Work(time: 100), passed: 400, blocked: 10) == 210)
    }

    /// What a tour ends with, to show that the watchdog was at work.
    @Test func thePlantedHoldIsRecorded() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        thread.plant()
        let hold = try #require(thread.holds(atLeast: 1).first)
        #expect(hold.during == HoldWatch.planted && hold.kind == .turn && hold.heldMs >= 200)
    }

    @Test func manyShortTurnsAreNotAHold() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        for _ in 0..<20 {
            let done = DispatchSemaphore(value: 0)
            thread.perform { burn(seconds: 0.01); done.signal() }
            done.wait()
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(thread.holds(atLeast: 1, within: 0.3).isEmpty)
    }

    /// The queue is not served while the thread runs a loop inside one of its blocks, although every turn is short.
    /// This is how the app hung when it ended itself.
    @Test func aQueueThatIsNotServedIsAHoldThoughTheTurnsAreShort() throws {
        let thread = try WatchedThread()
        defer { thread.stop() }
        thread.serveQueue(false)
        let hold = try #require(thread.holds(atLeast: 1).first)
        #expect(hold.kind == .queue && !hold.ended, "it is recorded while it lasts, since it may never end")
        thread.serveQueue(true)
    }

    @Test func itIsOnInATestRunOnly() throws {
        #expect(HoldWatch.recordsHolds(for: .normal) == nil)
        #expect(HoldWatch.recordsHolds(for: .refused("no")) == nil)
        let folder = TestRunFolder(root: URL(fileURLWithPath: "/nowhere/run"))
        #expect(HoldWatch.recordsHolds(for: .testRun(folder)) == folder.holds)
    }

    @Test func aHoldIsOneLineInTheFile() throws {
        let file = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("holds-\(UUID().uuidString)"))
        TestRunFolder.add(Hold(kind: .turn, during: "Timeline", heldMs: 210, processorMs: 200, byInstructionsMs: 190, blockedMs: 10, clockMs: 400, ended: true, stack: ["a", "b"]).line, to: file)
        TestRunFolder.add(Hold(kind: .queue, during: "Quit", heldMs: 5_000, processorMs: 0, byInstructionsMs: 0, blockedMs: 5_000, clockMs: 5_000, ended: false, stack: []).line, to: file)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("210 ms\tmain thread held\tTimeline\t") && lines[0].hasSuffix("\ta < b"))
        #expect(lines[1].hasPrefix("5000 ms and not over\tmain queue not served\tQuit\t"))
    }
}

/// As much work as an undisturbed core does in the time given, however long it takes here.
@inline(never) private func burn(seconds: Double) {
    let start = HoldWatch.workOfThisThread()
    var value: UInt64 = 1
    while Double(HoldWatch.workOfThisThread().time(since: start)) / 1e9 < seconds {
        for step in 0..<20_000 { value = value &* 31 &+ UInt64(step) }
    }
    withExtendedLifetime(value) {}
}

/// Reads memory in an order no processor can foresee. Accelerate does it: in a test build a loop of our own would spend
/// its time on other things.
private final class Wandering: @unchecked Sendable {
    private var table = [Float](repeating: 1, count: 1 << 25)
    private var places: [vDSP_Length] = []
    private var found = [Float](repeating: 0, count: 1 << 16)

    init() {
        var seed: UInt64 = 88_172_645_463_325_252
        places = found.map { _ in
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return vDSP_Length(seed % (1 << 24) + 1)
        }
    }

    @inline(never) func wander(milliseconds: Double) {
        let start = HoldWatch.workOfThisThread().time
        var place = 0
        while Double(HoldWatch.workOfThisThread().time - start) / 1e6 < milliseconds {
            // Elsewhere each time, so that nothing is in a cache already.
            place = (place + 1_000_003) % (1 << 24)
            table.withUnsafeBufferPointer { vDSP_vgathr($0.baseAddress! + place, places, 1, &found, 1, vDSP_Length(found.count)) }
        }
    }
}

/// A thread with a run loop, watched as the app's main thread is.
private final class WatchedThread: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Hold] = []
    private var loop: CFRunLoop!
    private var watch: HoldWatch?
    private var served = true
    private var kept: [@Sendable () -> Void] = []

    init() throws {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            loop = CFRunLoopGetCurrent()
            let timer = Timer(timeInterval: 1_000, repeats: true) { _ in }
            RunLoop.current.add(timer, forMode: .common)
            watch = HoldWatch(askQueue: { [self] block in ask(block) }, stillHeldAfter: 0.3) { [self] hold in
                lock.withLock { recorded.append(hold) }
            }
            ready.signal()
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func ask(_ block: @escaping @Sendable () -> Void) {
        guard lock.withLock({ served ? true : { kept.append(block); return false }() }) else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(loop)
    }

    func serveQueue(_ on: Bool) {
        let waiting = lock.withLock { () -> [@Sendable () -> Void] in served = on; defer { if on { kept = [] } }; return on ? kept : [] }
        waiting.forEach(ask)
    }

    func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    func plant() { perform { [self] in watch?.plant() } }

    /// What was recorded, once there are `count` or the time is up. Most tests wait for the event itself.
    func holds(atLeast count: Int, within seconds: Double = 60) -> [Hold] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let now = lock.withLock { recorded }
            if now.count >= count { return now }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return lock.withLock { recorded }
    }

    func stop() {
        watch?.stop()
        CFRunLoopStop(loop)
    }
}
