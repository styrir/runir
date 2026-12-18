import Darwin
import Foundation

/// Finds session files below a root folder. No link below the root is followed,
/// and names starting with a dot are passed over.
struct SessionFolder {
    let root: String
    /// See `SourceInput.home`.
    let home: String?
    init(_ root: URL, below home: String?) { (self.root, self.home) = (root.path, home) }

    /// `descend` and `isSession` get the path below the root, one name per
    /// element. A root that does not exist has no files. A folder that cannot be
    /// listed becomes an input itself: reading it fails, so it is reported, and
    /// its neighbours are read as usual.
    func inputs(descend: ([String]) -> Bool = { _ in true }, isSession: ([String]) -> Bool) -> [SourceInput] {
        var files: [String] = [], unlistable: [String] = []
        func visit(_ folder: [String]) {
            let path = ([root] + folder).joined(separator: "/")
            guard let entries = entries(of: path) else {
                // Gone, or not a folder, is nothing to report.
                if errno != ENOENT && errno != ENOTDIR { unlistable.append(path) }
                return
            }
            for (name, type) in entries {
                let item = folder + [name]
                if type == DT_REG, isSession(item) { files.append(path + "/" + name) }
                if type == DT_DIR, descend(item) { visit(item) }
            }
        }
        visit([])
        return (files.map { (try? .file(path: $0, root: root, home: home)) ?? .unopened(path: $0, root: root, home: home) }
            + unlistable.map { .unopened(path: $0, root: root, home: home) }).sorted { $0.id < $1.id }
    }

    /// Nil, with the reason in `errno`, if the folder cannot be read to the end.
    private func entries(of path: String) -> [(name: String, type: Int32)]? {
        let descriptor = ReadOnlyFile.descriptor(path: path, root: root, home: home, flags: O_DIRECTORY)
        guard descriptor >= 0 else { return nil }
        guard let stream = fdopendir(descriptor) else {
            let reason = errno
            close(descriptor)
            errno = reason
            return nil
        }
        var found: [(String, Int32)] = []
        var reason: Int32 = 0
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                reason = errno
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name.hasPrefix(".") { continue }
            var type = Int32(entry.pointee.d_type)
            if type == DT_UNKNOWN {
                // This file system does not say. Ask for the entry itself, not what a link leads to.
                var info = stat()
                if fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    type = info.st_mode & S_IFMT == S_IFREG ? DT_REG : info.st_mode & S_IFMT == S_IFDIR ? DT_DIR : type
                }
            }
            found.append((name, type))
        }
        closedir(stream)
        errno = reason
        return reason == 0 ? found : nil
    }
}
