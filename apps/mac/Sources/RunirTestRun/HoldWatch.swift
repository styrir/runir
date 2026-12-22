#if HOLD_CHECK
import Darwin
import Foundation

/// A time the main thread was held, and so could neither draw nor take input.
public struct Hold: Sendable {
    public enum Kind: Sendable {
        /// One turn of the run loop.
        case turn
        /// The time a block waited for the main queue, over turns that were each short enough.
        case queue
        /// Work that can wait for a disk or a lock was asked for on the main thread, however short it was.
        case file

        var words: String {
            switch self {
            case .turn: "main thread held"
            case .queue: "main queue not served"
            case .file: "file or lock used on the main thread"
            }
        }
    }
    public var kind: Kind
    /// What the test run was doing.
    public var during: String
    /// Processor time plus time blocked, less what a disturbed core added to it. This is what is judged.
    public var heldMs: Double
    public var processorMs: Double
    /// What its instructions take on an undisturbed core. Less than that says nothing: work that waits for memory runs few.
    public var byInstructionsMs: Double
    public var blockedMs: Double
    /// The part of the processor time that was spent on slow cores.
    public var slowMs = 0.0
    /// By the clock. On a busy Mac it also holds the time the thread was ready and was not given a processor.
    public var clockMs: Double
    /// False when it had not ended yet when this was written: it may never end.
    public var ended: Bool
    /// For a wait for the queue, the turns that went before it, in milliseconds.
    public var turns: [Double] = []
    /// The main thread about half way through, innermost first.
    public var stack: [String]

    /// Written down also when it is then excused, so that nothing is excused unseen.
    var isOverTheLimit: Bool { max(heldMs, processorMs + blockedMs) > HoldWatch.limitMs }

    /// Tab-separated: how long, what kind, during what, the accounts and the stack.
    public var line: String {
        ["\(Int(heldMs.rounded(.up))) ms" + (ended ? "" : " and not over"), kind.words, during,
         "processor \(processorMs) (\(slowMs) on slow cores), by instructions \(byInstructionsMs), blocked \(blockedMs), clock \(clockMs)" + (turns.isEmpty ? "" : ", turns \(turns.map { String(Int($0.rounded())) }.joined(separator: " + "))"), stack.joined(separator: " < ")]
            .map { $0.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ") }.joined(separator: "\t")
    }
}

/// Times every turn of the main run loop and every wait for the main queue, and reports those that held the main
/// thread too long, with its stack. It knows nothing about screens. Only a test run has one: `start(for:)`.
///
/// A hold is judged by processor time plus time blocked (on a lock, a file, another process), not by the clock:
/// the time a busy Mac keeps the processor from a thread that is ready is not the app's doing. The kernel says
/// whether a thread waits only at the moment it is asked, so a thread of this class asks every few milliseconds,
/// and counts the time between two such moments as blocked as far as the thread waited at both and did no work.
/// A busy Mac also makes threads share caches and memory, and the same work then takes up to five times the processor
/// time. So where the thread was ready for long and had no core, and only there, time counts only as far as the number of
/// instructions accounts for it. Where the clock agrees with the processor time, it is that time, on whatever core.
public final class HoldWatch: @unchecked Sendable {
    public static let limitMs = 100.0
    /// What macOS itself does when an app starts is over by then, and what is held later is not said to be the launch's.
    private static let launchSeconds = 2.0
    private static let launch = "launch"
    /// What the hold is said to have happened during that a tour ends with, on purpose. A file without it was written by
    /// a watchdog that was not at work.
    public static let planted = "planted"

    struct Span {
        /// Goes up with each one, so the watching thread can tell it has changed.
        var id: UInt64 = 0
        var isOpen = false
        var clock: UInt64 = 0
        var work = Work()
        var blocked: UInt64 = 0
        var reportedOpen = false

        /// Nothing, if it began after the watching thread had read the clock.
        func passed(at now: UInt64) -> UInt64 { now > clock ? now - clock : 0 }
    }

    /// What the kernel counted for a thread since it began.
    struct Work: Equatable {
        /// Nanoseconds on any core.
        var time: UInt64 = 0
        /// Nil where the kernel does not say.
        var instructions: UInt64?
        /// The part of the time on the slow cores. Only told.
        var slowTime: UInt64 = 0

        /// Instructions in a nanosecond: what this app's main thread did on a fast core of an M-series Mac with time to
        /// spare (7.1, measured over a tour). On a slow or crowded core it does 1 to 3.
        static let undisturbed = 7.0

        /// The nanoseconds since `earlier`, as far as the instructions account for them.
        func time(since earlier: Work) -> UInt64 {
            guard time > earlier.time else { return 0 }
            let took = time - earlier.time
            guard let instructions, let before = earlier.instructions, instructions >= before else { return took }
            return min(took, UInt64(Double(instructions - before) / Self.undisturbed))
        }

        /// How long the thread was held since `earlier`, by the clock `passed` ago, if it was blocked for `blocked`.
        func held(since earlier: Work, passed: UInt64, blocked: UInt64) -> UInt64 {
            guard time > earlier.time else { return blocked }
            let took = time - earlier.time
            // Ready and without a core for more than a tenth of it: others were at work on all of them.
            if passed > took + blocked, passed - took - blocked > passed / 10 { return time(since: earlier) + blocked }
            return took + blocked
        }
    }

    private struct Sample { var clock: UInt64; var count: Int }

    private let lock = NSLock()
    private let thread: thread_t
    private let threadID: UInt64
    private let stackRange: Range<UInt>
    private let askQueue: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let report: @Sendable (Hold) -> Void
    private let stillHeldAfter: UInt64
    private let limit = UInt64(HoldWatch.limitMs * 1e6)

    private var turn = Span()
    private var ask = Span()
    /// A long wait for the queue, kept until the turn it ended in is over: one hold is one line.
    private var longAsk: (hold: Hold, sample: Int?)?
    private var finished: [(hold: Hold, sample: Int?)] = []
    private var during = HoldWatch.launch
    private let started = HoldWatch.now
    private var turnsWhileAsking: [Double] = []
    private var lastReported: UInt64 = 0
    private var longest = (held: 0.0, byInstructions: 0.0)
    private var stopped = false
    private var observers: [CFRunLoopObserver] = []

    // Stacks are written while the watched thread is suspended. It may hold any lock then, so nothing may be
    // allocated: the room is made beforehand.
    private static let depth = 200, room = 64
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: depth * room)
    private let samples = UnsafeMutablePointer<Sample>.allocate(capacity: room)
    private var nextSample = 0

    /// Where a launch writes its holds: only a test run does.
    public static func recordsHolds(for launch: TestRunLaunch) -> URL? {
        if case .testRun(let folder) = launch { folder.holds } else { nil }
    }

    /// Watches the main thread, if this is a test run. Called on it, as early as possible.
    @MainActor public static func start(for launch: TestRunLaunch) -> HoldWatch? {
        guard let file = recordsHolds(for: launch) else { return nil }
        return HoldWatch(askQueue: { block in DispatchQueue.main.async(execute: block) }) { TestRunFolder.add($0.line, to: file) }
    }

    /// Watches the thread it is made on, which has to have a run loop. `askQueue` runs a block on the queue that
    /// this thread serves.
    init(askQueue: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void, stillHeldAfter: Double = 5,
         report: @escaping @Sendable (Hold) -> Void) {
        self.askQueue = askQueue
        self.report = report
        self.stillHeldAfter = UInt64(stillHeldAfter * 1e9)
        thread = mach_thread_self()
        var id: UInt64 = 0
        pthread_threadid_np(nil, &id)
        threadID = id
        let top = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stackRange = (top - UInt(pthread_get_stacksize_np(pthread_self())))..<top
        frames.initialize(repeating: 0, count: Self.depth * Self.room)
        samples.initialize(repeating: Sample(clock: 0, count: 0), count: Self.room)
        watchTurns()
        beginTurn()
        let watcher = Thread { [weak self] in
            while let self, !self.isStopped { self.look(); usleep(4_000) }
        }
        watcher.name = "hold watch"
        watcher.qualityOfService = .userInteractive
        watcher.start()
    }

    deinit {
        frames.deallocate()
        samples.deallocate()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// What the holds from now on are said to have happened during. Answers the longest, in milliseconds, since it
    /// was last asked, also when that was within the limit, and the longest by instructions alone.
    @discardableResult public func note(_ what: String) -> (held: Double, byInstructions: Double) {
        lock.withLock {
            defer { (during, longest) = (what, (0, 0)) }
            return longest
        }
    }

    /// Holds the thread for a quarter of a second. Called on it, in a turn of its own.
    public func plant() {
        note(Self.planted)
        usleep(250_000)
    }

    /// Call with the lock held.
    private func name(since clock: UInt64) -> String {
        during == Self.launch && clock > started + UInt64(Self.launchSeconds * 1e9) ? "after the launch" : during
    }

    /// Told, on the main thread, that work which belongs off it was asked for there.
    public func used(_ what: String) {
        let stack = Thread.callStackReturnAddresses.compactMap { Self.name(of: $0.uintValue) }
        lock.withLock {
            finished.append((Hold(kind: .file, during: name(since: Self.now), heldMs: 0, processorMs: 0, byInstructionsMs: 0, blockedMs: 0, clockMs: 0, ended: true, stack: [what] + stack), nil))
        }
    }

    public func stop() {
        lock.withLock { stopped = true }
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
    }

    // MARK: On the watched thread

    private func watchTurns() {
        let starts = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeTimers.rawValue
        // First at the start of a turn and last at its end, so that other observers' work, such as drawing, counts.
        for (activities, order) in [(starts, CFIndex.min), (CFRunLoopActivity.beforeWaiting.rawValue, CFIndex.max)] {
            guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, order, { [weak self] _, activity in
                self?.endTurn()
                if activity != .beforeWaiting { self?.beginTurn() }
            }) else { continue }
            CFRunLoopAddObserver(CFRunLoopGetCurrent(), observer, .commonModes)
            observers.append(observer)
        }
    }

    private func beginTurn() {
        let work = work, clock = Self.now
        lock.withLock { turn = Span(id: turn.id + 1, isOpen: true, clock: clock, work: work) }
    }

    private func endTurn() {
        let work = work, clock = Self.now
        lock.withLock {
            guard turn.isOpen else { return }
            turn.isOpen = false
            let hold = describe(turn, .turn, work: work, clock: clock, ended: true)
            keepLongest(hold)
            if ask.isOpen, hold.heldMs >= 1 { turnsWhileAsking.append(hold.heldMs) }
            if hold.isOverTheLimit {
                finished.append((hold, middleSample(since: turn.clock)))
                lastReported = clock
            } else if let longAsk, longAsk.hold.kind == .queue {
                finished.append(longAsk)
            }
            longAsk = nil
        }
    }

    private func asked(_ id: UInt64) {
        let work = work, clock = Self.now
        lock.withLock {
            guard ask.id == id, ask.isOpen else { return }
            ask.isOpen = false
            var hold = describe(ask, .queue, work: work, clock: clock, ended: true)
            hold.turns = turnsWhileAsking
            keepLongest(hold)
            // A turn already reported since it was asked is what it waited for.
            if hold.isOverTheLimit, lastReported < ask.clock { longAsk = (hold, middleSample(since: ask.clock)) }
        }
    }

    // MARK: On the watching thread

    private var last = (work: Work(), isWaiting: false, clock: UInt64(0), turn: UInt64(0), ask: UInt64(0))
    private var lastSample: UInt64 = 0
    private var isWarm = false

    /// How much of the time between two looks the thread was blocked.
    static func blocked(passed: UInt64, worked: UInt64, waitedBefore: Bool, waitsNow: Bool) -> UInt64 {
        guard passed > worked else { return 0 }
        return (passed - worked) / 2 * ((waitedBefore ? 1 : 0) + (waitsNow ? 1 : 0))
    }

    private func look() {
        if !isWarm {
            // The first use of a type can take a lock of Swift's own. Not while the watched thread may hold it.
            sample(suspending: false)
            isWarm = true
        }
        let work = work, isWaiting = Self.isWaiting(thread), clock = Self.now
        let passed = clock &- last.clock, worked = work.time &- last.work.time
        let blocked = Self.blocked(passed: passed, worked: worked, waitedBefore: last.isWaiting, waitsNow: isWaiting)
        var wantsSample = false
        var due: [(hold: Hold, sample: Int?)] = []
        var asks: UInt64?
        lock.withLock {
            // Only time that lies wholly within a span is counted for it.
            if turn.isOpen, turn.id == last.turn { turn.blocked += blocked }
            if ask.isOpen, ask.id == last.ask { ask.blocked += blocked }
            for path in [\HoldWatch.turn, \HoldWatch.ask] {
                let span = self[keyPath: path]
                guard span.isOpen else { continue }
                let held = work.held(since: span.work, passed: span.passed(at: clock), blocked: span.blocked)
                if held > limit / 3, clock - lastSample > limit / 5 { wantsSample = true }
                if held > stillHeldAfter, !span.reportedOpen {
                    self[keyPath: path].reportedOpen = true
                    due.append((describe(span, path == \HoldWatch.turn ? .turn : .queue, work: work, clock: clock, ended: false),
                                middleSample(since: span.clock)))
                }
            }
            due += finished
            finished = []
            if !ask.isOpen, clock - ask.clock > 20_000_000 {
                turnsWhileAsking = []
                ask = Span(id: ask.id + 1, isOpen: true, clock: clock, work: work)
                asks = ask.id
            }
            last = (work, isWaiting, clock, turn.isOpen ? turn.id : 0, ask.isOpen ? ask.id : 0)
        }
        // Described before the next sample can take their place.
        for entry in due {
            var hold = entry.hold
            if let index = entry.sample { hold.stack = stack(index) }
            report(hold)
        }
        if wantsSample { sample(suspending: true); lastSample = clock }
        if let asks { askQueue { [weak self] in self?.asked(asks) } }
    }

    /// Call with the lock held.
    private func describe(_ span: Span, _ kind: Hold.Kind, work: Work, clock: UInt64, ended: Bool) -> Hold {
        let passed = span.passed(at: clock)
        func ms(_ ns: UInt64) -> Double { (Double(ns) / 1e5).rounded() / 10 }
        return Hold(kind: kind, during: name(since: span.clock), heldMs: ms(work.held(since: span.work, passed: passed, blocked: span.blocked)),
                    processorMs: ms(work.time - min(work.time, span.work.time)), byInstructionsMs: ms(work.time(since: span.work)),
                    blockedMs: ms(span.blocked), slowMs: ms(work.slowTime - min(work.slowTime, span.work.slowTime)), clockMs: ms(passed), ended: ended, stack: [])
    }

    /// Call with the lock held.
    private func keepLongest(_ hold: Hold) {
        longest = (max(longest.held, hold.heldMs), max(longest.byInstructions, hold.byInstructionsMs + hold.blockedMs))
    }

    // MARK: Stacks

    /// Call with the lock held.
    private func middleSample(since clock: UInt64) -> Int? {
        let own = (0..<Self.room).map { (nextSample + $0) % Self.room }.filter { samples[$0].clock >= clock && samples[$0].count > 0 }
        return own.isEmpty ? nil : own[own.count / 2]
    }

    private func sample(suspending: Bool) {
        let clock = Self.now, slot = nextSample, into = frames + slot * Self.depth, thread = thread, range = stackRange, depth = Self.depth
        if suspending { guard thread_suspend(thread) == KERN_SUCCESS else { return } }
        let count = Self.walk(thread, range, into, depth)
        if suspending { thread_resume(thread) }
        lock.withLock {
            samples[slot] = Sample(clock: suspending ? clock : 0, count: count)
            nextSample = (slot + 1) % Self.room
        }
    }

    /// Follows the frame pointers of a suspended thread. Allocates nothing and takes no lock.
    private static func walk(_ thread: thread_t, _ range: Range<UInt>, _ into: UnsafeMutablePointer<UInt>, _ depth: Int) -> Int {
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(thread, ARM_THREAD_STATE64, $0, &size) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let address: UInt = 0x7f_ffff_ffff
        into[0] = UInt(state.__pc) & address
        into[1] = UInt(state.__lr) & address
        var count = 2, frame = UInt(state.__fp)
        while count < depth, frame > range.lowerBound, frame < range.upperBound &- 16, frame & 7 == 0,
              let pointer = UnsafePointer<UInt>(bitPattern: frame) {
            into[count] = pointer[1] & address
            count += 1
            let next = pointer[0]
            if next <= frame { break }
            frame = next
        }
        return count
        #else
        return 0
        #endif
    }

    private func stack(_ index: Int) -> [String] {
        (0..<samples[index].count).compactMap { Self.name(of: frames[index * Self.depth + $0]) }
    }

    private static func name(of address: UInt) -> String? {
        var info = Dl_info()
        guard address > 0, dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let file = info.dli_fname else { return nil }
        let image = URL(fileURLWithPath: String(cString: file)).lastPathComponent
        guard let symbol = info.dli_sname else {
            return image + " +0x" + String(address - UInt(bitPattern: info.dli_fbase), radix: 16)
        }
        return image + " " + demangled(symbol)
    }

    private typealias Demangler = @convention(c) (UnsafePointer<CChar>, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private static let demangler = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle").map { unsafeBitCast($0, to: Demangler.self) }

    private static func demangled(_ symbol: UnsafePointer<CChar>) -> String {
        guard let found = demangler?(symbol, strlen(symbol), nil, nil, 0) else { return String(cString: symbol) }
        defer { free(found) }
        return String(cString: found)
    }

    // MARK: The kernel's account

    private static var now: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Whether the thread is waiting for something just now. Ready but not running is not waiting.
    private static func isWaiting(_ thread: thread_t) -> Bool {
        let state = basicInfo(thread)?.run_state
        return state == TH_STATE_WAITING || state == TH_STATE_UNINTERRUPTIBLE
    }

    private static func basicInfo(_ thread: thread_t) -> thread_basic_info? {
        var info = thread_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &size) }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    /// The kernel's counts for each kind of core together. `proc_threadcounts` is not in the public headers, so if it
    /// does not answer as expected, plain processor time has to do.
    private var work: Work { Self.work(thread, threadID) }

    static func workOfThisThread() -> Work {
        var id: UInt64 = 0
        pthread_threadid_np(nil, &id)
        return work(pthread_mach_thread_np(pthread_self()), id)
    }

    private static func work(_ thread: thread_t, _ threadID: UInt64) -> Work {
        typealias Counts = (instructions: UInt64, cycles: UInt64, user: UInt64, system: UInt64, energy: UInt64)
        typealias Answer = (levels: UInt16, UInt16, UInt32, fast: Counts, slow: Counts)
        var answer: Answer = (0, 0, 0, (0, 0, 0, 0, 0), (0, 0, 0, 0, 0))
        let size = Int32(MemoryLayout<Answer>.size), threadCounts: Int32 = 34
        guard proc_pidinfo(getpid(), threadCounts, threadID, &answer, size) == size, answer.levels == 2 else {
            guard let info = basicInfo(thread) else { return Work() }
            func ns(_ time: time_value_t) -> UInt64 { UInt64(time.seconds) * 1_000_000_000 + UInt64(time.microseconds) * 1_000 }
            return Work(time: ns(info.user_time) + ns(info.system_time))
        }
        let ticks = answer.fast.user + answer.fast.system + answer.slow.user + answer.slow.system
        return Work(time: ticks * UInt64(tick.numer) / UInt64(tick.denom),
                    instructions: answer.fast.instructions + answer.slow.instructions,
                    slowTime: (answer.slow.user + answer.slow.system) * UInt64(tick.numer) / UInt64(tick.denom))
    }

    private static let tick: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()
}
#endif
