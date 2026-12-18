import Darwin
import Foundation
import os
import Testing
import TestSupport
@testable import RunirReaderLink

@Suite(.limited) struct ReaderHealthTests {
    @Test func theWireLayoutAndUnknownVersions() {
        let status = ReaderStatus(instance: 0xabc, origin: .window, phase: .current, flags: [.diskFull, .programReplaced], beat: 0xffff)
        #expect(status.word == 0x1abc_4841_ffff_0000)
        #expect(ReaderStatus(word: status.word | 1) == nil)
        #expect(ReaderStatus(word: status.word | 3 << 46) == nil)
        #expect(ReaderStatus(word: status.word | 15 << 42) == nil)
        #expect(ReaderStatus(word: status.word | 2 << 60) == nil)
        let login = ReaderLogin(instance: 0xdef, beat: 0x1234, programMark: 0xfedcba98)
        #expect(login.word == 0x1def_1234_fedc_ba98)
        #expect(ReaderLogin(word: 0) == nil)
    }

    @Test func onlyFreshCompleteWorkIsCurrent() {
        let start = ContinuousClock.now
        func state(_ seconds: Int, phase: ReaderPhase = .current, held: Bool = true,
                   answered: Bool = true, mark: Bool = false, left: Int? = 0, unreadable: Int = 0,
                   flags: ReaderFlags = [], starts: Int = 0) -> ReaderHealth {
            let status = ReaderStatus(instance: 42, origin: .test, phase: phase, flags: flags, beat: 1)
            let sample = ReaderObservation(held: held, status: status, since: start, answered: answered ? start : nil,
                                           login: nil, loginAnswered: nil)
            return .judge(sample, now: start + .seconds(seconds), markPresent: mark, filesLeft: left,
                          unreadable: unreadable, startsInFiveMinutes: starts)
        }
        #expect(state(4) == .upToDate)
        #expect(state(5) == .checking)
        #expect(state(0, answered: false) == .checking)
        #expect(state(0, held: false) == .checking)
        #expect(state(30, held: false, starts: 2) == .notUpdating(.noAnswer))
        #expect(state(0, held: false, starts: 3) == .notUpdating(.stopped))
        #expect(state(0, mark: true) == .checking)
        #expect(state(0, left: nil) == .checking)
        #expect(state(0, left: 1) == .checking)
        #expect(state(4, unreadable: 1) == .upToDateExcept(unreadable: 1), "it works, and says what it could not read")
        #expect(state(5, unreadable: 1) == .checking)
        #expect(state(29, phase: .reading, left: 7) == .reading(filesLeft: 7))
        #expect(state(30, phase: .reading) == .notUpdating(.noAnswer))
        #expect(state(30, answered: false) == .notUpdating(.noAnswer))
        #expect(state(119, phase: .longStep) == .checking)
        #expect(state(120, phase: .longStep) == .notUpdating(.noAnswer))
        for phase in [ReaderPhase.starting, .standingAside, .standingBy, .stopping] {
            #expect(state(0, phase: phase) == .checking)
        }
        for flag in [ReaderFlags.diskFull, .cannotWrite, .newerStore, .olderWindow, .sourceStalled,
                     .programReplaced, .init(rawValue: 1 << 9)] {
            #expect(state(0, flags: flag) == .notUpdating(.flags(flag)))
        }
        // That is the owner's choice and no fault. Reading goes on.
        #expect(state(0, flags: .checksNotAllowed) == .upToDate)
        #expect(state(0, flags: [.checksNotAllowed, .diskFull]) == .notUpdating(.flags(.diskFull)))
    }
}

@Suite(.limited, .serialized) struct ReaderHealthProcessTests {
    private enum Command: Int32 { case current = 1, answer, drop, diskFull }

    // A separate path for test commands so a missed notification can't masquerade as a hung test.
    private struct PipeEnd {
        let input, output: FileHandle
        init(_ folder: URL, child: Bool = false) throws {
            func pipe(_ name: String) throws -> FileHandle {
                let path = folder.appendingPathComponent(name).path
                if !child, mkfifo(path, 0o600) != 0 { throw CocoaError(.fileWriteUnknown) }
                let fd = open(path, O_RDWR | O_CLOEXEC)
                guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            input = try pipe(child ? "command" : "reply")
            output = try pipe(child ? "reply" : "command")
        }

        func send(_ value: Int32) throws {
            try withUnsafeBytes(of: value) { try output.write(contentsOf: Data($0)) }
        }

        func receive() throws -> Int32 {
            var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&fd, 1, 60_000) == 1, let data = try input.read(upToCount: 4), data.count == 4 else {
                throw CocoaError(.fileReadUnknown)
            }
            return data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        }

        func command(_ value: Command) throws {
            try send(value.rawValue)
            try #require(receive() == value.rawValue)
        }
    }

    private static func reader() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_HEALTH_TEST"]!)
        let pipe = try PipeEnd(directory, child: true)
        let link = try ReaderLink(directory: directory)
        let login = try link.answerLoginPings(programMark: 0x1234abcd)
        try pipe.send(getpid())
        let role = try link.waitForRole(startedBy: .login)
        let wake = DispatchSemaphore(value: 0)
        let pings = try link.onPing(queue: .global()) { wake.signal() }
        defer { withExtendedLifetime((pings, login)) {} }

        // Refuse every attempted write, including the first one before there is a database.
        func write() throws { throw POSIXError(.ENOSPC) }
        func save(_ phase: ReaderPhase) throws {
            do { try write() } catch POSIXError.ENOSPC { try role.publish(phase, flags: .diskFull) }
        }
        try save(.starting)
        try pipe.send(1)
        // The work loop can stay blocked here indefinitely while the login queue answers.
        while let command = Command(rawValue: try pipe.receive()) {
            switch command {
            case .current: try role.publish(.current)
            case .answer, .drop:
                guard wake.wait(timeout: .now() + 15) == .success else { throw CocoaError(.fileReadUnknown) }
                if command == .answer { try role.publish(.current) }
            case .diskFull: try save(.current)
            }
            try pipe.send(command.rawValue)
        }
    }

    private static func child(_ folder: URL) async {
        setenv("RUNIR_HEALTH_TEST", folder.path, 1)
        defer { unsetenv("RUNIR_HEALTH_TEST") }
        let result = await #expect(processExitsWith: .signal(SIGKILL), observing: [\.standardErrorContent]) {
            try await Task.detached { try ReaderHealthProcessTests.reader() }.value
        }
        try? PipeEnd(folder, child: true).send(0)
        if let errors = result?.standardErrorContent, !errors.isEmpty {
            Issue.record("\(String(decoding: errors, as: UTF8.self))")
        }
    }

    private func until(_ monitor: ReaderMonitor, _ ready: (ReaderObservation) -> Bool) async throws -> ReaderObservation {
        let deadline = ContinuousClock.now + .seconds(15)
        repeat {
            let sample = try await monitor.sample(ping: false)
            if ready(sample) { return sample }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        throw CocoaError(.fileReadUnknown)
    }

    private func judge(_ sample: ReaderObservation, after seconds: Int = 0,
                       starts: Int = 0, newest: Date? = nil) -> ReaderHealth {
        .judge(sample, now: (sample.answered ?? sample.since) + .seconds(seconds), markPresent: false,
               filesLeft: 0, unreadable: 0, startsInFiveMinutes: starts, newestRecord: newest)
    }

    @Test func stoppedKilledStuckOutOfSpaceAndLostPosts() async throws {
        let folder = try makeFolder()
        let peer = try PipeEnd(folder)
        let first = ReaderMonitor(directory: folder), second = ReaderMonitor(directory: folder)
        var holder: ReaderRole? = try ReaderLink(directory: folder).waitForRole(startedBy: .window)
        try holder?.publish(.current)
        async let reader: Void = Self.child(folder)
        let pid = try peer.receive()
        try #require(pid > 1)
        var killed = false
        defer { if !killed { kill(pid, SIGKILL) } }

        _ = try await first.sample()
        let standby = try await until(first) { $0.loginAnswered != nil }
        #expect(standby.status?.origin == .window)
        #expect(standby.login?.programMark == 0x1234abcd)
        #expect(judge(standby) == .checking)
        withExtendedLifetime(holder) {}
        holder = nil
        try #require(peer.receive() == 1)
        let opening = try await first.sample(ping: false)
        #expect(opening.status?.phase == .starting)
        #expect(judge(opening) == .notUpdating(.flags(.diskFull)))
        try peer.command(.current)
        // Both take their baseline before the worker can answer either ping.
        async let a = first.sample()
        async let b = second.sample()
        let initial = try await [a, b]
        for sample in initial { #expect(judge(sample) == .checking) }
        try peer.command(.answer)
        for monitor in [first, second] {
            let reply = try await until(monitor) { $0.answered != nil }
            #expect(judge(reply) == .upToDate)
            #expect(reply.status?.origin == .login)
        }

        // Ignore all status posts. Lose alternate pings. Polling still sees work.
        for _ in 0..<3 {
            let lost = try await first.sample()
            try peer.command(.drop)
            let before = try await first.sample()
            #expect(before.answered == lost.answered)
            try peer.command(.answer)
            let reply = try await until(first) { $0.answered != before.answered }
            #expect(judge(reply, after: 4) == .upToDate)
        }

        let stuck = try await first.sample()
        let login = try await until(first) { $0.loginAnswered != stuck.loginAnswered }
        #expect(login.login?.programMark == 0x1234abcd)
        #expect(login.answered == stuck.answered)
        await MainActor.run {
            let start = ContinuousClock.now
            let state = judge(login, after: 5)
            let elapsed = start.duration(to: .now)
            #expect(state == .checking)
            #expect(elapsed < .milliseconds(100))
        }
        #expect(judge(login, after: 30) == .notUpdating(.noAnswer))
        try peer.command(.diskFull)
        #expect(try await judge(first.sample()) == .notUpdating(.flags(.diskFull)))

        try peer.command(.current)
        let fresh = try await first.sample()
        try #require(judge(fresh) == .upToDate)
        try #require(kill(pid, SIGSTOP) == 0)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        repeat {
            try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
        } while info.pbi_status != SSTOP
        let stopped = try await first.sample()
        #expect(stopped.held)
        #expect(stopped.answered == fresh.answered)
        #expect(judge(stopped, after: 5) == .checking)
        #expect(judge(stopped, after: 30) == .notUpdating(.noAnswer))

        try #require(kill(pid, SIGKILL) == 0)
        killed = true
        await reader
        let gone = try await first.sample()
        let newest = Date(timeIntervalSince1970: 123)
        #expect(!gone.held)
        #expect(judge(gone) == .checking)
        #expect(judge(gone, starts: 3, newest: newest) == .notUpdating(.stopped, newestRecord: newest))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["activity.reader", "command", "reply"])
    }

    @Test func aNewHolderCannotInheritAnAnswerAndAMovedBeatCannotBeReused() async throws {
        let folder = try makeFolder()
        let link = try ReaderLink(directory: folder)
        let changed = OSAllocatedUnfairLock(initialState: false)
        let monitor = ReaderMonitor(directory: folder) { changed.withLock { $0 = true } }
        var role: ReaderRole? = try link.waitForRole(startedBy: .window)
        let start = try await monitor.sample()
        let beforePublication = ContinuousClock.now
        try role?.publish(.current)
        let reply = try await until(monitor) { _ in changed.withLock { $0 } }
        try #require(judge(reply) == .upToDate)
        #expect(start.answered == nil)
        #expect(try #require(reply.answered) <= beforePublication)
        let repeated = try await monitor.sample()
        #expect(repeated.answered == reply.answered)

        withExtendedLifetime(role) {}
        role = nil
        let next = try link.waitForRole(startedBy: .window)
        defer { withExtendedLifetime(next) {} }
        try next.publish(.reading)
        try next.publish(.current)
        let replaced = try await monitor.sample()
        #expect(replaced.status?.instance != reply.status?.instance)
        #expect(replaced.answered == nil)
        #expect(judge(replaced) == .checking)
        try next.publish(.current)
        let answer = try await monitor.sample(ping: false)
        #expect(judge(answer) == .upToDate)
    }

    @Test func aLinkCannotKeepUsingAReplacedOrMissingRoleFile() async throws {
        let folder = try makeFolder()
        let path = folder.appendingPathComponent("activity.reader").path
        let link = try ReaderLink(directory: folder)
        let monitor = ReaderMonitor(directory: folder)
        let other = folder.appendingPathComponent("other").path
        try #require(Darwin.link(path, other) == 0)
        #expect(throws: CocoaError.self) { try link.held() }
        await #expect(throws: CocoaError.self) { try await monitor.sample() }
        try #require(unlink(path) == 0)
        await #expect(throws: CocoaError.self) { try await monitor.sample() }
        try #require(symlink(other, path) == 0)
        await #expect(throws: CocoaError.self) { try await monitor.sample() }
    }

    /// Otherwise a reader that hangs is never said to, as long as a look fails now and then.
    @Test func aLookThatFailedDoesNotStartTheWaitAnew() async throws {
        let folder = try makeFolder(), path = folder.appendingPathComponent("activity.reader").path
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .window)
        defer { withExtendedLifetime(role) {} }
        let monitor = ReaderMonitor(directory: folder), start = ContinuousClock.now
        _ = try await monitor.sample(ping: true, now: start)
        try #require(chmod(path, 0o644) == 0)
        await #expect(throws: CocoaError.self) { try await monitor.sample(ping: true, now: start + .seconds(8)) }
        try #require(chmod(path, 0o600) == 0)
        let later = try await monitor.sample(ping: true, now: start + .seconds(9))
        #expect(later.since <= start && later.answered == nil)
    }

    /// A window that was out of sight, or a Mac that slept, asked nothing meanwhile. That is no silence of the reader.
    @Test func nobodyIsBlamedForATimeInWhichNobodyLooked() async throws {
        let folder = try makeFolder(), role = try ReaderLink(directory: folder).waitForRole(startedBy: .window)
        let monitor = ReaderMonitor(directory: folder), start = ContinuousClock.now
        _ = try await monitor.sample(ping: true, now: start)
        try role.publish(.current)
        try #require(await monitor.sample(ping: true, now: start + .seconds(2)).answered == start)
        // A look without a ping asks for nothing.
        _ = try await monitor.sample(ping: false, now: start + .seconds(55))
        let after = try await monitor.sample(ping: true, now: start + .seconds(60))
        #expect(after.since == start + .seconds(60) && after.answered == nil)
        // It was asked again, and that counts from then.
        try role.publish(.current)
        #expect(try await monitor.sample(ping: false, now: start + .seconds(61)).answered == start + .seconds(60))
    }

    private func makeFolder() throws -> URL {
        let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fd = open(folder.appendingPathComponent("activity.reader").path, O_CREAT | O_EXCL | O_RDONLY, 0o600)
        try #require(fd >= 0)
        close(fd)
        return folder
    }
}
