import Darwin
import Foundation
import RunirReaderLink

// What the reader of an activity folder says, for scripts/reader-status.sh and scripts/reader-walkthrough.sh.
//
//   runir-reader-status <folder>                                  one look, as `name value` lines
//   runir-reader-status <folder> --wait-phase <phase> <seconds>   until the reader that holds the role says that phase
//                                                                 (--beat-not <n> also wants a report other than number n)
//   runir-reader-status <folder> --wait-free <seconds>            until nobody holds the role
//   runir-reader-status <folder> --wait-mark <state> <seconds>    until the turn mark is absent, pending, started or void
//
// It only looks. It opens no store, writes nothing and pings nobody (a ping would make the reader report), and it
// never names what a mark is about. <folder> is the folder that holds `activity.reader`. The seconds are only where it
// gives up: it then says what it last saw. Exit: 0 looked or found, 1 gave up, 2 wrong use, 3 could not look.

private let usage = """
    usage: runir-reader-status <folder> [--wait-phase <phase> <seconds> [--beat-not <n>] | --wait-free <seconds> | --wait-mark <absent|pending|started|void> <seconds>]

    """

private func fail(_ text: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data(text.utf8))
    exit(code)
}

private let phases: [ReaderPhase: String] = [.starting: "starting", .reading: "reading", .current: "current", .standingAside: "standingAside",
                                             .longStep: "longStep", .standingBy: "standingBy", .stopping: "stopping"]
private let origins: [ReaderOrigin: String] = [.login: "login", .window: "window", .test: "test"]
private let flagNames: [(ReaderFlags, String)] = [(.diskFull, "diskFull"), (.cannotWrite, "cannotWrite"), (.newerStore, "newerStore"),
                                                  (.olderWindow, "olderWindow"), (.sourceStalled, "sourceStalled"),
                                                  (.checksNotAllowed, "checksNotAllowed"), (.programReplaced, "programReplaced")]

/// The turn mark, as far as it says anything: its kind and how far it has come, and when the file was written. Never what
/// it is about. `state` is what `--wait-mark` compares with: absent, pending, started, void or unreadable.
private func lookAtMark(in folder: URL) -> (words: String, state: String) {
    let path = folder.appendingPathComponent("owner-change").path
    var info = stat()
    guard lstat(path, &info) == 0 else { return ("absent", "absent") }
    let written = " written \(Int(info.st_mtimespec.tv_sec))"
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= 1 << 16 else { return ("unreadable" + written, "unreadable") }
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { return ("unreadable" + written, "unreadable") }
    let bytes = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).readDataToEndOfFile()
    // Format 2 is the one the windows of this build write. Another is a mark this program cannot tell, which a window treats
    // as a Forget it cannot finish.
    guard let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any], body["format"] as? Int == 2,
          let kind = body["kind"] as? String, kind == "forget" || kind == "turn", let phase = body["phase"] as? Int,
          (0...2).contains(phase) else { return ("unreadable" + written, "unreadable") }
    let state = ["pending", "started", "void"][phase]
    return ("\(kind) \(state)" + written, state)
}

private struct Look {
    var lines: [String] = []
    var held = false
    var phase: String?
    var beat: UInt16?
    var mark = "absent"
}

private func look(_ monitor: ReaderMonitor, in folder: URL) async throws -> Look {
    let seen = try await monitor.sample(ping: false)
    var look = Look(held: seen.held)
    look.lines.append("role \(seen.held ? "held" : "free")")
    if seen.held, let status = seen.status {
        look.phase = phases[status.phase]
        look.beat = status.beat
        look.lines.append("origin \(origins[status.origin] ?? "?")")
        look.lines.append("phase \(phases[status.phase] ?? "?")")
        look.lines.append("instance \(status.instance)")
        look.lines.append("beat \(status.beat)")
        let known = flagNames.reduce(0) { $0 | $1.0.rawValue }
        let names = flagNames.filter { status.flags.contains($0.0) }.map(\.1) + (status.flags.rawValue & ~known == 0 ? [] : ["unknown"])
        look.lines.append("flags \(names.isEmpty ? "none" : names.joined(separator: ","))")
    }
    if let login = seen.login {
        look.lines.append("login instance \(login.instance) beat \(login.beat) mark \(String(login.programMark, radix: 16))")
    } else {
        look.lines.append("login none")
    }
    let (words, state) = lookAtMark(in: folder)
    look.mark = state
    look.lines.append("mark \(words)")
    var info = stat()
    let allowed = lstat(folder.appendingPathComponent("background-checks-allowed").path, &info) == 0
        && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid()
    look.lines.append("permission \(allowed ? "there" : "absent")")
    return look
}

private enum Wait {
    case phase(String, beatNot: UInt16?), free, mark(String)

    func isMet(by look: Look) -> Bool {
        switch self {
        case .phase(let phase, let beatNot): look.held && look.phase == phase && (beatNot == nil || look.beat != beatNot)
        case .free: !look.held
        case .mark(let state): look.mark == state
        }
    }
}

private func parse(_ arguments: [String]) -> (wait: Wait?, seconds: Double) {
    guard !arguments.isEmpty else { return (nil, 0) }
    func number(_ text: String) -> Double { Double(text).flatMap { $0 >= 0 ? $0 : nil } ?? { fail(usage, 2) }() }
    switch arguments.first {
    case "--wait-phase" where arguments.count == 3 || arguments.count == 5:
        guard phases.values.contains(arguments[1]) else { fail(usage, 2) }
        var beatNot: UInt16?
        if arguments.count == 5 {
            guard arguments[3] == "--beat-not", let beat = UInt16(arguments[4]) else { fail(usage, 2) }
            beatNot = beat
        }
        return (.phase(arguments[1], beatNot: beatNot), number(arguments[2]))
    case "--wait-free" where arguments.count == 2: return (.free, number(arguments[1]))
    case "--wait-mark" where arguments.count == 3 && ["absent", "pending", "started", "void"].contains(arguments[1]):
        return (.mark(arguments[1]), number(arguments[2]))
    default: fail(usage, 2)
    }
}

private let arguments = Array(CommandLine.arguments.dropFirst())
guard let first = arguments.first else { fail(usage, 2) }
private let folder = URL(fileURLWithPath: first, isDirectory: true)
private let (wait, seconds) = parse(Array(arguments.dropFirst()))

Task.detached {
    let monitor = ReaderMonitor(directory: folder)
    let deadline = ContinuousClock.now + .seconds(seconds)
    var last: Look?
    while true {
        do {
            last = try await look(monitor, in: folder)
        } catch where wait == nil {
            fail("The reader's lock file in \(folder.path) cannot be looked at (\(error.localizedDescription)).\n", 3)
        } catch {
            // Not there yet, or not readable for a moment: go on until the time is up.
        }
        if let last, wait?.isMet(by: last) ?? true {
            for line in last.lines { print(line) }
            exit(0)
        }
        if ContinuousClock.now >= deadline {
            for line in last?.lines ?? [] { print(line) }
            exit(1)
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
dispatchMain()
