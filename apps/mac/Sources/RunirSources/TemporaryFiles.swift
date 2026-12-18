import Foundation
import CSQLite

/// Lets VACUUM use a temporary file on a connection that refuses symbolic links.
///
/// A connection opened with `SQLITE_OPEN_NOFOLLOW` passes that on to the temporary database VACUUM builds. SQLite
/// keeps a small one in memory and gives a larger one a file, in a folder it finds through `/var/folders`. `/var` is
/// a symbolic link on macOS, so the file is refused and the rewrite fails with `SQLITE_CANTOPEN`.
///
/// This stands in front of SQLite's own file layer and changes one thing: a temporary file that may not be reached
/// through a link gets a name in the same folder by its real path. The rule itself stays on, for that file as well as
/// for the store's. Not done with `SQLITE_TMPDIR` or `sqlite3_temp_directory`, which are the whole process's and not
/// safe to set while other threads run.
enum TemporaryFiles {
    /// The file layer's name, for `sqlite3_open_v2`.
    static let layer: String = {
        let layer = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        layer.initialize(to: own.pointee)
        layer.pointee.zName = UnsafePointer(strdup(name))
        layer.pointee.pNext = nil
        // SQLite wants a file's name to stay put until the file is closed, so it is kept behind the file itself.
        layer.pointee.szOsFile = own.pointee.szOsFile + Int32(nameLimit)
        layer.pointee.xOpen = { _, path, file, flags, outFlags in
            var path = path
            if path == nil, flags & SQLITE_OPEN_NOFOLLOW != 0, let file, let folder = realpath(NSTemporaryDirectory(), nil) {
                defer { free(folder) }
                let place = UnsafeMutableRawPointer(file).advanced(by: Int(own.pointee.szOsFile)).assumingMemoryBound(to: CChar.self)
                let name = String(cString: folder) + "/etilqs_" + UUID().uuidString
                // SQLite creates it with O_EXCL and, as for its own, unlinks it as soon as it is open.
                if strlcpy(place, name, nameLimit) < nameLimit { path = UnsafePointer(place) }
            }
            return own.pointee.xOpen(own, path, file, flags, outFlags)
        }
        sqlite3_vfs_register(layer, 0)
        return name
    }()

    private static let name = "runir"
    private static let nameLimit = Int(PATH_MAX)
    /// What SQLite uses by default. It has to get its own structure back, which it keeps things in.
    nonisolated(unsafe) private static let own = sqlite3_vfs_find(nil)!
}
