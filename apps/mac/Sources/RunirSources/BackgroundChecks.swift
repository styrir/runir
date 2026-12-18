import Darwin
import Foundation

/// Whether a reader that macOS started may look at the folders that sessions were in. That starts Git, and macOS may
/// then ask the owner for access under the capture agent's name. So it may only once the owner has allowed it, which
/// is a file beside the store. A window's own reader does not ask.
package enum BackgroundChecks {
    private static func file(in directory: URL) -> URL { directory.appendingPathComponent("background-checks-allowed") }

    package static func areAllowed(in directory: URL) -> Bool {
        OffMain.expect()
        var info = stat()
        return lstat(file(in: directory).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid()
    }

    /// For the window, when the owner chooses. The reader hears of it within seconds.
    package static func allow(_ isAllowed: Bool, in directory: URL) throws {
        OffMain.expect()
        let path = file(in: directory).path
        if isAllowed {
            let made = open(path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard made >= 0 else { throw CocoaError(.fileWriteUnknown) }
            close(made)
        } else if unlink(path) != 0, errno != ENOENT {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
