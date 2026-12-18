import Darwin
import Foundation

/// Local plumbing only. The caller supplies the checkout, never a command
/// line from an activity record. Keep Git's ownership check enabled.
struct GitProbe {
    let deadline: DispatchTime
    static let environment = [
        "HOME": "/var/empty", "PATH": "/usr/bin:/bin", "LC_ALL": "C",
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_ALLOW_PROTOCOL": "", "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0",
        "GIT_PAGER": "cat", "GIT_SSH_COMMAND": "/usr/bin/false", "GIT_ASKPASS": "/usr/bin/false"
    ]
    static let options = [
        "--no-optional-locks", "--no-pager", "--no-replace-objects",
        "-c", "safe.directory=", "-c", "safe.bareRepository=explicit",
        "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
        "-c", "core.pager=cat", "-c", "core.sshCommand=/usr/bin/false",
        "-c", "credential.helper=", "-c", "diff.external=/usr/bin/false",
        "-c", "log.showSignature=false", "-c", "gpg.program=/usr/bin/false",
        "-c", "gpg.ssh.program=/usr/bin/false", "-c", "gpg.x509.program=/usr/bin/false"
    ]

    // None of these commands produces a diff, runs textconv or walks a log.
    func run(_ path: String, _ arguments: String...) -> String? {
        run(path, arguments: arguments)
    }

    func run(_ path: String, arguments: [String]) -> String? {
        let until = min(deadline, ProbeDeadline.after(2))
        guard DispatchTime.now() < until else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = Self.environment
        process.arguments = Self.options + ["-C", path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? output.fileHandleForReading.close()
        }

        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count <= 1 << 20 {
            let now = DispatchTime.now()
            guard now < until else { return nil }
            let ms = Int32((until.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
            guard poll(&descriptor, 1, ms) > 0 else { return nil }
            let count = read(descriptor.fd, &buffer, buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 {
                guard finished.wait(timeout: until) == .success, process.terminationStatus == 0 else { return nil }
                if data.last == 10 { data.removeLast() }
                return String(data: data, encoding: .utf8)
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}
