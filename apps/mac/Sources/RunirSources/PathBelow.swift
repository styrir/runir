import Darwin

/// Reaches a path below a trusted folder only if no part of it after that folder is a link. For a reader that macOS
/// started: a link can lead to a place that macOS asks the owner about, and every ordinary call on a path follows the
/// links in the middle of it, also `lstat` and an `open` with `O_NOFOLLOW`. `errno` says why not; a link is `ELOOP`.
///
/// Without a folder only a link at the very end is not followed.
package enum PathBelow {
    package static func open(_ path: String, below home: String?, flags: Int32) -> Int32 {
        guard let home else { return Darwin.open(path, flags | O_NOFOLLOW | O_CLOEXEC) }
        return at(path, home) { openat($0, $1, flags | O_NOFOLLOW_ANY | O_CLOEXEC) }
    }

    package static func status(of path: String, below home: String?) -> stat? {
        var info = stat()
        let found = home.map { at(path, $0) { fstatat($0, $1, &info, AT_SYMLINK_NOFOLLOW_ANY) } } ?? lstat(path, &info)
        return found == 0 ? info : nil
    }

    private static func at(_ path: String, _ home: String, _ call: (Int32, String) -> Int32) -> Int32 {
        guard path.hasPrefix(home + "/") else {
            errno = EINVAL
            return -1
        }
        let folder = Darwin.open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return -1 }
        let found = call(folder, String(path.dropFirst(home.count + 1)))
        let reason = errno
        close(folder)
        errno = reason
        return found
    }
}
