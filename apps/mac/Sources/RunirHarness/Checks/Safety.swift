import CryptoKit
import Darwin
import Foundation

extension Check {
    /// Nothing about the source's files changes, except when they were last read.
    static let untouched = Check("untouched") { subject, scenario, lab in
        var outcome = Outcome()
        try lab.lay(subject, scenario.files(lab.markers))
        let before = try Snapshot(of: lab.workspace.source)
        let store = try lab.store("untouched")
        func look(_ after: String) throws {
            for difference in try Snapshot(of: lab.workspace.source).differences(from: before) {
                outcome.fail(after, expected: "the source as it was", found: difference)
            }
        }
        try store.ingest(from: subject.adapter(lab.workspace.source))
        try look("after an ingest")
        try store.resetCursors(of: subject.source)
        try store.ingest(from: subject.adapter(lab.workspace.source))
        try store.forget(.source(subject.source))
        try look("after another, and Forget")
        return outcome
    }
}

/// A folder and everything below it. It sees what stays changed, not a file
/// that was opened for writing and left alone.
private struct Snapshot {
    private var items: [String: [String: String]] = [:]

    init(of folder: URL) throws {
        for path in try [""] + FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let full = path.isEmpty ? folder.path : folder.path + "/" + path
            var info = stat()
            guard lstat(full, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            var item = [
                "size": "\(info.st_size)", "mode": "\(info.st_mode)", "inode": "\(info.st_ino)", "links": "\(info.st_nlink)",
                "modification time": "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)", "flags": "\(info.st_flags)",
                "attributes": Self.attributes(of: full)
            ]
            if info.st_mode & S_IFMT == S_IFREG { item["bytes"] = "\(SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: full))))" }
            items[path.isEmpty ? "the folder itself" : path] = item
        }
    }

    private static func attributes(of path: String) -> String {
        let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return "" }
        var names = [CChar](repeating: 0, count: length)
        guard listxattr(path, &names, length, XATTR_NOFOLLOW) == length else { return "unreadable" }
        return names.split(separator: 0).map { name in
            let name = String(decoding: name.map(UInt8.init(bitPattern:)), as: UTF8.self)
            var value = [UInt8](repeating: 0, count: max(getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW), 0))
            let count = getxattr(path, name, &value, value.count, 0, XATTR_NOFOLLOW)
            return "\(name)=\(value.prefix(max(count, 0)))"
        }.sorted().joined(separator: ";")
    }

    func differences(from before: Snapshot) -> [String] {
        Set(items.keys).union(before.items.keys).sorted().compactMap { path in
            guard let now = items[path] else { return "\(path) is gone" }
            guard let then = before.items[path] else { return "\(path) is new" }
            let changed = now.keys.filter { now[$0] != then[$0] }.sorted()
            return changed.isEmpty ? nil : "\(path) has another \(changed.joined(separator: ", "))"
        }
    }
}
