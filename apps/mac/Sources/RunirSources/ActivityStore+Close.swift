import Foundation

extension ActivityStore {
    /// Copies the write-ahead log into the store's file and empties it, so that the file alone holds everything and
    /// a reader that opens it afterwards, such as the development snapshot, has no log to account for. For
    /// quitting: a store that is closed normally does this by itself, but a process that ends without closing it
    /// leaves the log behind. The store stays usable; a later write starts a log again.
    ///
    /// Allow up to `patience` seconds in total for writers and readers to get out of the way.
    /// If it cannot finish, the log is intact and SQLite merges it at the next open.
    /// A store opened for reading only leaves the log to those that write, and returns false at once.
    @discardableResult
    public func mergeLog(patience: TimeInterval = 2) -> Bool {
        let deadline = ContinuousClock.now + .seconds(patience)
        repeat {
            do { if try tryMergingLog() { return true } }
            catch ActivityStoreError.readOnly { return false }
            catch {}
            let remaining = deadline - .now
            guard remaining > .zero, !Thread.isMainThread else { return false }
            Thread.sleep(forTimeInterval: min(0.05, remaining / .seconds(1)))
        } while ContinuousClock.now < deadline
        return false
    }
}
