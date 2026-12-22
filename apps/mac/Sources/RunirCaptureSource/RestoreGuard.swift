import Darwin
import Foundation
import MinniCore

@_silgen_name("flock") private func fileLock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Keeps a snapshot from being restored for as long as this is held. It is the
/// shared side of the lock a restore takes for itself, opened for reading only.
/// `ReadOnlyStore` takes the same one, but lets go of it after each read.
final class RestoreGuard {
    /// Nil if there is no lock file, as in a copy: then nothing can be held.
    private let descriptor: Int32?

    init(_ folder: CaptureFolder) throws {
        let descriptor = open(folder.directory.path + "/store.lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            guard errno == ENOENT else { throw CaptureReadError.uncertain("its lock file cannot be opened") }
            self.descriptor = nil
            return
        }
        // Opening never waits, not even for a named pipe; only a regular file will do.
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw CaptureReadError.uncertain("its lock file is not a file")
        }
        guard fileLock(descriptor, LOCK_SH | LOCK_NB) == 0 else {
            close(descriptor)
            throw CaptureReadError.restoring
        }
        self.descriptor = descriptor
    }

    deinit {
        guard let descriptor else { return }
        // Closing is not enough: a child process being started at this moment
        // can have a copy of the descriptor, and with it the lock.
        _ = fileLock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
