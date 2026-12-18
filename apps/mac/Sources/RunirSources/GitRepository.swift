import CryptoKit
import Darwin
import Foundation

func projectDigest(_ value: String) -> String {
    SHA256.hash(data: Data(value.precomposedStringWithCanonicalMapping.utf8)).map { String(format: "%02x", $0) }.joined()
}

func physicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

func parentOf(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
func leafOf(_ path: String) -> String { (path as NSString).lastPathComponent }

struct GitRepository: Codable, Equatable {
    let root: String
    let common: String
    let checkout: String
    var id: String
    let created: Double
    let directoryID: String
    let shallow: Bool
    let head: String?
    var boundaries: [String]?
    var shallowSource: String?
    struct Registration: Codable, Equatable {
        let parent: String
        let id: String
    }
    var registrations: [String: Registration]
    var lastBranchCheck: Double?
    let origin: String?
    let namedForOrigin: Bool
    let stamp: String
    var initialCommit: String?
    var branchStamp: String?
    var branches = Set<String>()
    var defaults = Set<String>()

    var isTemporary: Bool {
        ["/private/tmp", "/private/var/tmp", physicalPath(FileManager.default.temporaryDirectory.path)]
            .contains { root.hasPrefix($0 + "/") }
    }

    var project: Project {
        let name = leafOf(root)
        return Project(id: id, name: name.hasPrefix(".") && common == root ? leafOf(parentOf(root)) : name, rootFolder: root)
    }

    // A previously observed checkout is cheap to validate. The directory
    // identity changes when a different repository takes over the same path.
    private static func stamp(_ checkout: String, _ common: String) -> String {
        [checkout + "/.git", common, common + "/config", common + "/worktrees", common + "/shallow", common + "/logs/HEAD"].map(version).joined(separator: "|")
    }

    static func version(_ path: String) -> String {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "-" }
        return "\(info.st_dev):\(info.st_ino):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    var unchanged: Bool { stamp == Self.stamp(checkout, common) }

    enum Overlap: Comparable { case none, branch, checkout }

    func overlap(with copy: GitRepository, git: GitProbe) -> Overlap {
        guard let tip = copy.head else { return .none }
        let commits = copy.boundaries ?? [tip]
        if let head, head == tip || commits.contains(head) ||
            commits.contains(where: { git.run(checkout, "merge-base", "--is-ancestor", $0, head) != nil }) {
            return .checkout
        }
        for commit in commits {
            if git.run(checkout, "for-each-ref", "--count=1", "--contains=" + commit,
                       "--format=%(objectname)", "refs/heads", "refs/remotes")?.isEmpty == false { return .branch }
        }
        return .none
    }

    static func inspect(_ checkout: String, git: GitProbe) -> Self? {
        guard let common = git.run(checkout, "rev-parse", "--path-format=absolute", "--git-common-dir"),
              common.hasPrefix("/"),
              let output = git.run(checkout, "worktree", "list", "--porcelain", "-z"),
              let config = git.run(checkout, "config", "--local", "--no-includes", "--null", "--list") else { return nil }
        let fields = output.split(separator: "\0")
        let paths = fields.compactMap { $0.hasPrefix("worktree ") ? String($0.dropFirst(9)) : nil }
        guard let main = paths.first else { return nil }
        let bare = fields.dropFirst().first == "bare"
        // Git reports the administrative directory for separate gitdirs
        // (including submodules). The actual working tree is the checkout.
        let root = !bare && main == common && !paths.dropFirst().contains(checkout) ? checkout : main
        var info = stat()
        guard stat(common, &info) == 0 else { return nil }
        let birth = info.st_birthtimespec
        // The first record belongs to the main checkout. A linked
        // worktree can have an entirely separate history.
        let head = fields.dropFirst().first.flatMap { field -> String? in
            guard field.hasPrefix("HEAD ") else { return nil }
            let hash = String(field.dropFirst(5))
            return hash.allSatisfy { $0 == "0" } ? nil : hash
        }
        let shallow = FileManager.default.fileExists(atPath: common + "/shallow")
        var roots: String?
        var boundaries: [String]?
        if let head {
            guard let commits = git.run(checkout, "rev-list", "--max-parents=0", head), !commits.isEmpty else { return nil }
            let ends = commits.split(separator: "\n").map(String.init)
            if shallow { boundaries = ends }
            else { roots = ends.sorted().joined(separator: "\n") }
        }
        let origin = config.split(separator: "\0").first { $0.hasPrefix("remote.origin.url\n") }
            .map { String($0.dropFirst("remote.origin.url\n".count)) }
            .flatMap { canonicalOrigin($0, root: root) }
        // Grouping copies is reversible. Never give two copies the same seed.
        let identity = [root, "\(birth.tv_sec):\(birth.tv_nsec)", roots ?? "", origin ?? ""].joined(separator: "\0")
        let directory = projectDigest("\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)")
        // Forget can suppress a registration by the identity of Git's
        // administrative directory, without retaining a hash of the location.
        var registrations: [String: Registration] = [:]
        let listed = Set(paths.dropFirst())
        let admin = common + "/worktrees"
        let entries = listed.isEmpty ? [] : (try? FileManager.default.contentsOfDirectory(atPath: admin)) ?? []
        for entry in entries.sorted() {
            let folder = admin + "/" + entry
            var metadata = stat()
            guard lstat(folder, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
                  let pointer = readMetadata(folder + "/gitdir")?.trimmingCharacters(in: .newlines) else { continue }
            // Keep Git's physical spelling. Standardizing a file URL can
            // replace the volume's real prefix with a symlink.
            let base = URL(fileURLWithPath: folder, isDirectory: true)
            let path = parentOf(URL(fileURLWithPath: pointer, relativeTo: base).absoluteURL.path)
            guard listed.contains(path) else { continue }
            let sensitive = try? URL(fileURLWithPath: parentOf(path)).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            let key = sensitive?.volumeSupportsCaseSensitiveNames == false ? path.lowercased() : path
            let created = metadata.st_birthtimespec
            let token = "\(metadata.st_ino):\(created.tv_sec):\(created.tv_nsec)"
            registrations[projectDigest(key)] = Registration(parent: projectDigest(parentOf(key)), id: token)
        }
        return Self(root: root, common: common, checkout: bare ? checkout : root,
                    id: "git-" + projectDigest(identity), created: Double(birth.tv_sec) + Double(birth.tv_nsec) / 1e9,
                    directoryID: directory, shallow: shallow, head: head, boundaries: boundaries, registrations: registrations,
                    origin: origin.map(projectDigest), namedForOrigin: origin.map { leafOf($0) == leafOf(root) } ?? false,
                    stamp: stamp(bare ? checkout : root, common), initialCommit: roots)
    }

    static func definitelyNotRepository(_ path: String) -> Bool {
        let marker = path + "/.git"
        var info = stat()
        guard lstat(marker, &info) == 0 else { return false }
        if info.st_mode & S_IFMT == S_IFDIR {
            return (try? FileManager.default.contentsOfDirectory(atPath: marker).isEmpty) == true
        }
        guard let raw = readMetadata(marker), raw.hasPrefix("gitdir: ") else { return false }
        let destination = String(raw.dropFirst(8)).trimmingCharacters(in: .newlines)
        let target = destination.hasPrefix("/") ? destination : path + "/" + destination
        return stat(target, &info) != 0 && errno == ENOENT
    }

    static func canonicalOrigin(_ value: String, root: String) -> String? {
        guard !value.isEmpty else { return nil }
        var result: String
        if value.hasPrefix("file://"), let url = URL(string: value) {
            result = physicalPath(url.path)
        } else if let url = URLComponents(string: value), let host = url.host, !host.isEmpty {
            result = host.lowercased() + url.path
        } else if !value.hasPrefix("/"), let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/") {
            let host = value[..<colon].split(separator: "@").last
            guard let host else { return nil }
            result = host.lowercased() + "/" + value[value.index(after: colon)...]
        } else {
            let path = value.hasPrefix("file://") ? URL(string: value)?.path ?? value : value
            result = physicalPath(((path.hasPrefix("/") ? path : root + "/" + path) as NSString).standardizingPath)
        }
        if result.hasSuffix("/") { result.removeLast() }
        if result.hasSuffix(".git") { result.removeLast(4) }
        return result
    }

    // Recheck the precise loose refs being queried as well as packed refs.
    // A new branch in an existing subdirectory need not touch refs/heads.
    mutating func branchNames(_ wanted: Set<String>, git: GitProbe) -> Set<String>? {
        let remoteDir = common + "/refs/remotes"
        let remotes: [String]
        do { remotes = try FileManager.default.contentsOfDirectory(atPath: remoteDir) }
        catch CocoaError.fileReadNoSuchFile { remotes = [] }
        catch { return nil }
        var files = [common + "/reftable/tables.list", common + "/packed-refs", remoteDir, common + "/logs/HEAD", common + "/HEAD"]
        guard remotes.count <= 256, wanted.count <= 1024 else { return nil }
        for name in wanted.sorted() {
            files += [common + "/refs/heads/" + name, common + "/logs/refs/heads/" + name]
            for remote in remotes.sorted() {
                files += [remoteDir + "/" + remote + "/" + name, remoteDir + "/" + remote + "/HEAD"]
            }
        }
        let fingerprint = projectDigest(files.map { $0 + Self.version($0) }.joined(separator: "\0"))
        if fingerprint == branchStamp { return branches }
        var args = ["for-each-ref", "--format=%(refname)%00%(symref)", "refs/remotes/*/HEAD"]
        for name in wanted.sorted() { args += ["refs/heads/" + name, "refs/remotes/*/" + name] }
        guard let refs = git.run(checkout, arguments: args),
              let head = Self.readMetadata(common + "/HEAD") else { return nil }
        var names = Set<String>()
        defaults = []
        if head.hasPrefix("ref: refs/heads/") { defaults.insert(String(head.dropFirst(16)).trimmingCharacters(in: .newlines)) }
        for row in refs.split(separator: "\n") {
            let parts = row.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            if parts[0].hasPrefix("refs/heads/") {
                names.insert(String(parts[0].dropFirst(11)))
            } else if parts[0].hasPrefix("refs/remotes/") {
                let name = parts[1].isEmpty ? parts[0] : parts[1]
                let branch = name.split(separator: "/").dropFirst(3).joined(separator: "/")
                if !parts[1].isEmpty { defaults.insert(branch) }
                names.insert(branch)
            }
        }
        if FileManager.default.fileExists(atPath: common + "/logs/HEAD") {
            guard let log = Self.readMetadata(common + "/logs/HEAD", tail: true) else { return nil }
            for line in log.split(separator: "\n") {
                guard let tab = line.firstIndex(of: "\t") else { continue }
                let message = line[line.index(after: tab)...]
                let prefix = "checkout: moving from "
                guard message.hasPrefix(prefix) else { continue }
                names.formUnion(message.dropFirst(prefix.count).components(separatedBy: " to "))
            }
        }
        for name in wanted where FileManager.default.fileExists(atPath: common + "/logs/refs/heads/" + name) {
            names.insert(name)
        }
        branches = names.intersection(wanted).subtracting(defaults)
        branchStamp = fingerprint
        return branches
    }

    static func readMetadata(_ path: String, tail: Bool = false) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1 << 20 || tail else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let start = max(0, info.st_size - (1 << 20))
        guard lseek(fd, start, SEEK_SET) == start else { return nil }
        if info.st_size == 0 { return "" }
        guard let bytes = try? file.read(upToCount: 1 << 20), bytes.count == info.st_size - start else { return nil }
        if start > 0 { return String(data: bytes.drop(while: { $0 != 10 }), encoding: .utf8) }
        return String(data: bytes, encoding: .utf8)
    }
}
