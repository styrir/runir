import Darwin
import Foundation
import notify
import os

extension ReaderStatus {
    var word: UInt64 {
        precondition(instance < 4096 && flags.rawValue < 1024)
        let header = 1 << 60 | UInt64(instance) << 48 | origin.rawValue << 46 | phase.rawValue << 42
        return header | UInt64(flags.rawValue) << 32 | UInt64(beat) << 16
    }

    init?(word: UInt64) {
        guard word >> 60 == 1, word & 0xffff == 0,
              let origin = ReaderOrigin(rawValue: word >> 46 & 3),
              let phase = ReaderPhase(rawValue: word >> 42 & 15) else { return nil }
        self.init(instance: UInt16(word >> 48 & 0xfff), origin: origin, phase: phase,
                  flags: .init(rawValue: UInt16(word >> 32 & 1023)), beat: UInt16(truncatingIfNeeded: word >> 16))
    }
}

public struct ReaderLogin: Sendable {
    public let instance: UInt16
    public let beat: UInt16
    public let programMark: UInt32

    var word: UInt64 {
        1 << 60 | UInt64(instance) << 48 | UInt64(beat) << 32 | UInt64(programMark)
    }
}

extension ReaderLogin {
    init?(word: UInt64) {
        guard word >> 60 == 1 else { return nil }
        self.init(instance: UInt16(word >> 48 & 0xfff), beat: UInt16(truncatingIfNeeded: word >> 32),
                  programMark: UInt32(truncatingIfNeeded: word))
    }
}

/// Keep the registration alive for as long as the word or listener is needed.
public final class ReaderSubscription: Sendable {
    private let token: Int32
    private let name: String

    init(_ name: String, queue: DispatchQueue = .global(), handler: (@Sendable () -> Void)? = nil) throws {
        precondition(pthread_main_np() == 0)
        var token: Int32 = -1
        let result: UInt32
        if let handler {
            result = notify_register_dispatch(name, &token, queue) { _ in handler() }
        } else {
            result = notify_register_check(name, &token)
        }
        guard result == 0 else { throw CocoaError(.fileReadUnknown) }
        self.token = token
        self.name = name
    }

    deinit { notify_cancel(token) }

    func read() throws -> UInt64 {
        var value: UInt64 = 0
        guard notify_get_state(token, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
        return value
    }

    func publish(_ value: UInt64) throws {
        guard notify_set_state(token, value) == 0 else { throw CocoaError(.fileWriteUnknown) }
        notify_post(name) // Only a hint. The state is readable even if this is lost.
    }

    func newInstance() throws -> UInt16 {
        let previous = UInt16(try read() >> 48 & 0xfff)
        return (previous + UInt16.random(in: 1...4095)) & 0xfff
    }
}

/// The existing empty role file names all three notifications. Nobody here creates or writes a file.
public struct ReaderLink: Sendable {
    private let path: String
    let name: String

    public init(directory: URL) throws {
        precondition(pthread_main_np() == 0)
        guard let resolved = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        path = String(cString: resolved) + "/activity.reader"
        name = try Self.checkedName(path)
    }

    private static func checkedName(_ path: String) throws -> String {
        var info = stat()
        // Even opening and closing a hard link to SQLite could drop its locks.
        guard lstat(path, &info) == 0, Self.valid(info) else { throw CocoaError(.fileReadInvalidFileName) }
        return Self.name(info)
    }

    private static func valid(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid()
            && info.st_mode & 0o077 == 0 && info.st_size == 0
    }

    private static func name(_ info: stat) -> String {
        "user.uid.\(geteuid()).com.styrir.runir.reader.\(info.st_dev).\(info.st_ino)"
    }

    private func openRole() throws -> FileHandle {
        precondition(pthread_main_np() == 0)
        guard try Self.checkedName(path) == name else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, Self.valid(info), Self.name(info) == name else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return file
    }

    func held() throws -> Bool {
        let file = try openRole()
        defer { try? file.close() }
        while flock(file.fileDescriptor, LOCK_SH | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw CocoaError(.fileReadUnknown) }
            return true
        }
        return false
    }

    /// Blocks on the caller's dedicated reader thread. The role lives until the last reference goes.
    public func waitForRole(startedBy origin: ReaderOrigin) throws -> ReaderRole {
        let file = try openRole()
        while flock(file.fileDescriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw CocoaError(.fileReadUnknown) }
        }
        return try ReaderRole(file: file, origin: origin, status: ReaderSubscription(name + ".status"))
    }

    public func onPing(queue: DispatchQueue, _ wake: @escaping @Sendable () -> Void) throws -> ReaderSubscription {
        try ReaderSubscription(name + ".ping", queue: queue, handler: wake)
    }

    /// Only the login job calls this, before waiting for the role. Never advances the worker's beat.
    public func answerLoginPings(programMark: UInt32) throws -> ReaderSubscription {
        let login = try ReaderSubscription(name + ".login")
        let instance = try login.newInstance()
        try login.publish(ReaderLogin(instance: instance, beat: 0, programMark: programMark).word)
        let beat = OSAllocatedUnfairLock(initialState: UInt16(0))
        return try onPing(queue: DispatchQueue(label: "runir.reader.login")) {
            let next = beat.withLock { $0 &+= 1; return $0 }
            try? login.publish(ReaderLogin(instance: instance, beat: next, programMark: programMark).word)
        }
    }
}

public final class ReaderRole: Sendable {
    private let file: FileHandle
    private let origin: ReaderOrigin
    private let status: ReaderSubscription
    private let instance: UInt16
    private let beat = OSAllocatedUnfairLock(initialState: UInt16(0))

    fileprivate init(file: FileHandle, origin: ReaderOrigin, status: ReaderSubscription) throws {
        self.file = file
        self.origin = origin
        self.status = status
        instance = try status.newInstance()
        try publish(.starting)
    }

    /// Call from the work loop between steps or when a ping wakes it while idle.
    public func publish(_ phase: ReaderPhase, flags: ReaderFlags = []) throws {
        precondition(pthread_main_np() == 0)
        try beat.withLock {
            $0 &+= 1
            try status.publish(ReaderStatus(instance: instance, origin: origin, phase: phase, flags: flags, beat: $0).word)
        }
    }
}
