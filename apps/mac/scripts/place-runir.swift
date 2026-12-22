import CryptoKit
import Darwin
import Foundation

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Install stopped. \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 10 && args[9] == "--system-tools" ||
      args.count == 11 && args[9] == "--tools" && args[10].hasPrefix("/") else { stop("Specify tools.") }
let psPath = args[9] == "--tools" ? args[10] + "/ps" : "/bin/ps"
let codesign = args[9] == "--tools" ? args[10] + "/codesign" : "/usr/bin/codesign"
let checkout = args[2], parent = args[4], commit = args[6]
let migrating = args[7] == "--migrate"
let previousRevision = migrating ? nil : args[8]
let candidate = checkout + "/.build/candidate/Rúnir.app"
let legacy = parent + "/Minni.app", live = parent + "/Rúnir.app"
let env = ProcessInfo.processInfo.environment
let team = env["RUNIR_SIGNING_TEAM"] ?? ""
let leaf = env["RUNIR_SIGNING_FINGERPRINT"]?.uppercased() ?? ""
let installedLeaf = env["RUNIR_INSTALLED_FINGERPRINT"]?.uppercased() ?? ""
guard migrating || (args[7] == "--update" && args[8].wholeMatch(of: /[0-9a-f]{40}/) != nil), commit.wholeMatch(of: /[0-9a-f]{40}/) != nil,
      team.wholeMatch(of: /[A-Z0-9]{10}/) != nil,
      [leaf, installedLeaf].allSatisfy({ $0.wholeMatch(of: /[A-F0-9]{40}/) != nil }) else {
    stop("Missing or invalid revision or signing expectations.")
}

@discardableResult
func run(_ program: String, _ arguments: [String], _ failure: String, display: Bool = false) -> String {
    let child = Process(), pipe = Pipe()
    child.executableURL = URL(fileURLWithPath: program)
    child.arguments = arguments
    child.environment = ["HOME": env["HOME"] ?? "", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = pipe
    child.standardError = display ? pipe : FileHandle.nullDevice
    do { try child.run() } catch { stop(failure) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    guard child.terminationReason == .exit, child.terminationStatus == 0,
          let text = String(data: data, encoding: .utf8) else { stop(failure) }
    return text
}

func pinned() {
    func git(_ arguments: [String]) -> String {
        run("/usr/bin/git", ["-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-C", checkout] + arguments,
            "Cannot check build checkout.")
    }
    guard git(["rev-parse", "--verify", "HEAD^{commit}"]) == commit + "\n",
          git(["rev-parse", "--show-prefix"]) == "apps/mac/\n",
          git(["status", "--porcelain", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none"]) == "!! apps/mac/.build/\n",
          !git(["ls-files", "-v", "--", ":/"]).split(separator: "\n").contains(where: { $0.first == "S" || $0.first?.isLowercase == true })
    else { stop("Wrong revision or unclean build checkout.") }
}

func quiet() {
    let failure = "Cannot establish process state."
    let listing = run(psPath, ["-axww", "-o", "pid=,ucomm=,command="], failure, display: true)
    var launchd = false, ps = false
    for line in listing.split(separator: "\n") {
        let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count == 3, let pid = Int(fields[0]) else { stop(failure) }
        let name = fields[1], command = fields[2]
        if pid == 1 && name == "launchd" { launchd = true }
        if name == "ps" { ps = true }
        if ["MinniApp", "minni", "RunirCompanion"].contains(String(name)) || name.hasPrefix("runir-reader") ||
            command.contains("/usr/bin/open -g") || (name == "open" && (command.contains("Minni.app") || command.contains("Rúnir.app"))) {
            stop("A capture, window, reader, CLI or reopen process remains.")
        }
    }
    guard launchd && ps else { stop(failure) }
}

func status(_ path: String) -> stat {
    var info = stat()
    guard lstat(path, &info) == 0 else { stop("Missing or unreadable path.") }
    return info
}

func absent(_ path: String) {
    var info = stat()
    guard lstat(path, &info) == -1 && errno == ENOENT else { stop("Expected an absent path.") }
}

struct Identity: Equatable {
    let device: dev_t, inode: ino_t
    init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
}

func directory(_ path: String, destination: Bool = false) -> Identity {
    let info = status(path)
    // A system application directory can be root-owned and writable by the admin group.
    guard path.hasPrefix("/"), realpath(path, nil).map({ buffer in
        defer { free(buffer) }
        return String(cString: buffer) == path
    }) == true, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o002 == 0,
          (info.st_uid == geteuid() && info.st_mode & 0o020 == 0 ||
           destination && info.st_uid == 0 && info.st_gid == 80) else { stop("Untrusted directory.") }
    return Identity(info)
}

let inner = "/Contents/Helpers/Rúnir.app"
let companion = "com.styrir.runir.companion"
let agent = "com.styrir.minni"
let codes = ["": agent, "/Contents/MacOS/minni": agent + ".cli", inner: companion,
             inner + "/Contents/MacOS/runir-reader": companion + ".reader",
             inner + "/Contents/MacOS/runir-reader-testrun": companion + ".reader-testrun"]

struct Entry: Equatable {
    let mode: mode_t
    let digest: SHA256.Digest?
}

func bytes(_ path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { stop("Cannot read bundle file.") }
    return data
}

func manifest(_ app: String, revision: String?) -> [String: Entry] {
    var entries = [String: Entry]()
    func visit(_ suffix: String) {
        let path = app + suffix, info = status(path)
        guard info.st_uid == geteuid(), info.st_mode & 0o7022 == 0 else { stop("Unsafe bundle ownership or mode.") }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { stop("Incomplete bundle listing.") }
            entries[suffix] = Entry(mode: info.st_mode, digest: nil)
            for name in names { visit(suffix + "/" + name) }
        } else {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { stop("Unexpected link or file.") }
            entries[suffix] = Entry(mode: info.st_mode, digest: SHA256.hash(data: bytes(path)))
        }
    }
    visit("")
    var expected: Set<String> = [""]
    var directories: Set<String> = [""]
    for bundle in revision == nil ? [""] : ["", inner] {
        let base = bundle + "/Contents"
        var names = ["", "/Info.plist", "/Resources", "/MacOS", "/_CodeSignature", "/_CodeSignature/CodeResources"]
        for name in ["", "/Resources", "/MacOS", "/_CodeSignature"] { directories.insert(base + name) }
        if revision != nil { names += ["/Resources/AppIcon.icns"] }
        if bundle.isEmpty && revision != nil {
            names += ["/Helpers", "/Resources/StatusTemplate.png", "/Helpers/Rúnir.app"]
            directories.insert(base + "/Helpers")
            directories.insert(inner)
        }
        let programs = bundle.isEmpty ? ["MinniApp", "minni"] : ["RunirCompanion", "runir-reader", "runir-reader-testrun"]
        for program in programs {
            let name = "/MacOS/" + program
            guard let entry = entries[base + name], entry.digest != nil, entry.mode & 0o100 != 0 else { stop("Missing executable.") }
            names.append(name)
        }
        for name in names { expected.insert(base + name) }
        guard let info = try? PropertyListSerialization.propertyList(from: bytes(app + base + "/Info.plist"), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == codes[bundle], info["CFBundleExecutable"] as? String == programs[0],
              info["CFBundleName"] as? String == (revision == nil ? "Minni" : "Rúnir"),
              info["CFBundleDisplayName"] as? String == (revision == nil ? "Minni" : "Rúnir"),
              !bundle.isEmpty || info["LSUIElement"] as? Bool == true,
              info["RunirSourceCommit"] as? String == revision else { stop("Wrong app or revision.") }
    }
    guard Set(entries.keys) == expected, Set(entries.filter { $0.value.digest == nil }.keys) == directories
    else { stop("Unexpected bundle contents.") }
    return entries
}

let destinationID = directory(parent, destination: true)
guard access(parent, W_OK | X_OK) == 0 else { stop("Destination is not writable.") }
let lockPath = parent + "/.runir-install.lock"
let lock = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
var lockInfo = stat()
guard lock >= 0, fstat(lock, &lockInfo) == 0, lockInfo.st_uid == geteuid(),
      lockInfo.st_mode == S_IFREG | 0o600, lockInfo.st_nlink == 1, flock(lock, LOCK_EX | LOCK_NB) == 0
else { stop("Unsafe or busy installer lock.") }
let lockID = Identity(lockInfo)

let recovery = parent + "/.runir-recovery-" + UUID().uuidString
let stage = recovery + "/stage.app", backup = recovery + "/backup.app"
func verify(_ app: String, fingerprint: String, oldStyle: Bool = false, peer: String? = nil) {
    let failure = "Signature verification failed for \((app as NSString).lastPathComponent)."
    run(codesign, ["--verify", "--deep", "--strict", app], failure)
    for (suffix, identifier) in codes {
        if oldStyle && suffix.hasPrefix(inner) { continue }
        let failure = failure + " " + identifier
        let certificates = recovery + "/certificates-" + UUID().uuidString
        guard mkdir(certificates, 0o700) == 0 else { stop(failure) }
        let prefix = certificates + "/leaf"
        let lines = run(codesign, ["--display", "--verbose=4", "--requirements", "-", "--extract-certificates=" + prefix, app + suffix],
                        failure, display: true).components(separatedBy: "\n")
        let actual = Insecure.SHA1.hash(data: bytes(prefix + "0")).map { String(format: "%02X", $0) }.joined()
        do { try FileManager.default.removeItem(atPath: certificates) } catch { stop("Cannot remove temporary certificates.") }
        let authorities = lines.filter { $0.hasPrefix("Authority=") }
        guard actual == fingerprint, !authorities.isEmpty else { stop(failure) }
        if oldStyle {
            guard suffix != "" || lines.contains("Identifier=" + agent) else { stop(failure) }
            continue
        }
        let requirements = lines.filter { $0.hasPrefix("designated => ") }
        guard lines.contains("Identifier=" + identifier), lines.contains("TeamIdentifier=" + team),
              authorities.first?.hasPrefix("Authority=Apple Development: ") == true, authorities.last == "Authority=Apple Root CA",
              lines.contains(where: { $0.hasPrefix("CodeDirectory ") && $0.contains("flags=") && $0.contains("runtime") }),
              requirements.count == 1, requirements[0].hasPrefix("designated => identifier \"\(identifier)\" and anchor apple generic")
        else { stop(failure) }
        if let peer {
            let rule = requirements[0].dropFirst("designated => ".count)
            run(codesign, ["--verify", "--strict", "-R=" + rule, peer + suffix], "Incompatible signing requirement for \(identifier).")
        }
    }
}

func copy(_ source: String, to target: String) {
    absent(target)
    run("/usr/bin/ditto", [source, target], "Cannot preserve a complete copy.")
}

absent(migrating ? live : legacy)
let candidateID = directory(candidate)
pinned()
quiet()
let installed = migrating ? legacy : live
let originalID = directory(installed)
let original = manifest(installed, revision: previousRevision), replacement = manifest(candidate, revision: commit)
if migrating {
    let saved = args[8], privateParent = (args[8] as NSString).deletingLastPathComponent
    _ = directory(privateParent)
    guard status(privateParent).st_mode & 0o077 == 0, directory(saved) != originalID,
          original == manifest(saved, revision: nil) else { stop("Expected a matching private preflight copy.") }
}
guard mkdir(recovery, 0o700) == 0 else { stop("Cannot create recovery directory.") }
let recoveryID = directory(recovery)
FileHandle.standardOutput.write(Data("Recovery directory: \(recovery)\n".utf8))
verify(installed, fingerprint: installedLeaf, oldStyle: migrating, peer: migrating ? nil : candidate)
verify(candidate, fingerprint: leaf, peer: migrating ? nil : installed)
copy(installed, to: backup)
verify(backup, fingerprint: installedLeaf, oldStyle: migrating)
copy(candidate, to: stage)
let stageID = directory(stage)
verify(stage, fingerprint: leaf)

func recheck(_ current: String, _ incoming: String) {
    guard directory(parent, destination: true) == destinationID, directory(recovery) == recoveryID,
          status(recovery).st_mode & 0o777 == 0o700, Identity(status(lockPath)) == lockID,
          directory(candidate) == candidateID, manifest(candidate, revision: commit) == replacement,
          manifest(backup, revision: previousRevision) == original,
          manifest(incoming, revision: commit) == replacement, manifest(current, revision: previousRevision) == original
    else { stop("A directory or its contents changed.") }
    quiet()
    guard directory(current) == originalID, directory(incoming) == stageID,
          Identity(status(lockPath)) == lockID else { stop("Path changed during process inspection.") }
}

pinned()
if migrating {
    recheck(legacy, stage)
    absent(live)
    guard renamex_np(legacy, live, UInt32(RENAME_EXCL)) == 0 else { stop("Exclusive rename failed.") }
}
recheck(live, stage)
absent(legacy)
guard renamex_np(stage, live, UInt32(RENAME_SWAP)) == 0 else { stop("Exchange failed. Identify both copies before recovery.") }
verify(live, fingerprint: leaf)
verify(stage, fingerprint: installedLeaf, oldStyle: migrating)
recheck(stage, live)
absent(legacy)
guard flock(lock, LOCK_UN) == 0, close(lock) == 0 else { stop("Cannot release installer lock.") }
print("Verified replacement and retained original.")
