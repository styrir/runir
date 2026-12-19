import CSQLite
import Darwin
import FileLayerSupport
import Foundation
import MinniCore

// Plays the agent or the command line in a process of its own, so that a test can kill it or run it beside another.
//   store-helper forget <folder> <app> [change <n> | step <name> <n>]   dies before the n-th change to a file, or
//                                                                       after the n-th turn of a step
//   store-helper forget-range <folder> <start-ms> <end-ms> [change <n> | step <name> <n>]
//   store-helper expire <folder> [change <n>]
//   store-helper clean <folder> [change <n> | step <name> <n>]          the one clean, until it is finished
//   store-helper capture <folder> <prefix> <milliseconds between>       until its input ends; then says how it went
//   store-helper fill <folder> <megabytes> <words in a row>             a store as earlier builds left it, for measuring
//   store-helper open <folder>                                          prints how long opening takes
//   store-helper measure <folder> five | seventh | nothing | clean      prints what it took
let arguments = CommandLine.arguments
guard arguments.count > 3 || arguments.count == 3 && arguments[1] != "capture" else { exit(2) }
let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)

func finish(_ store: EventStore) throws {
    while try store.hasPendingForget() { usleep(10_000) }
}

switch arguments[1] {
case "forget", "forget-range", "expire", "clean":
    if arguments[1] == "forget-range" {
        guard arguments.count >= 5, Int64(arguments[3]) != nil, Int64(arguments[4]) != nil else { exit(2) }
    }
    let at = arguments.firstIndex(of: "change"), step = arguments.firstIndex(of: "step")
    KillingVFS.install(.init(change: at.flatMap { Int(arguments[$0 + 1]) } ?? 0, mainFileOnly: false))
    let store = try EventStore(directory: folder)
    if let step {
        nonisolated(unsafe) var left = Int(arguments[step + 2])!
        let name = arguments[step + 1]
        if name == "delete" { store.deleteInShortTurns() }
        store.watching { if $0 == name { left -= 1; if left == 0 { kill(getpid(), SIGKILL); while true { pause() } } } }
    }
    var removed = 0
    switch arguments[1] {
    case "forget": removed = try store.forgetApp(arguments[3])
    case "forget-range": removed = try store.forgetRange(start: Int64(arguments[3])!, end: Int64(arguments[4])!)
    case "expire": try store.retentionPurge(now: Int64(arguments[3])!)
    default: try store.cleanOnce(); try finish(store)
    }
    print(KillingVFS.changes, KillingVFS.temporaryFiles, removed)
    fflush(stdout)
    // Like a process that is stopped.
    _exit(0)
case "capture":
    let store = try EventStore(directory: folder), prefix = arguments[3], pause = UInt32(arguments[4])! * 1_000
    nonisolated(unsafe) var isOver = false
    Thread.detachNewThread { while getchar() != EOF {}; isOver = true }
    var stored = 0, longest = 0.0, failed = 0
    let app = AppIdentity(bundleID: "dev.\(prefix)", name: "Capturing"), config = try DataDirectory.loadConfig(at: folder)
    while !isOver {
        let text = "captured \(prefix) \(stored) " + (0..<(20 + stored * 37 % 300)).map { "word\($0 * 7919 % 5_000)" }.joined(separator: " ")
        guard let content = try CaptureGate(config: config).capture(app: app, window: WindowMetadata(title: "Window \(stored % 9)"), read: { _ in text }) else { exit(3) }
        let input = EventInput(id: "\(prefix)\(stored)", ts: Clock.milliseconds(), app: app.name, bundleID: app.bundleID, windowTitle: "Window \(stored % 9)", kind: "clipboard", text: text)
        let start = Date()
        do { if try store.insertCapturedEvent(input, content: content) { stored += 1 } else { failed += 1 } } catch { failed += 1; fputs("\(error)\n", stderr) }
        longest = max(longest, Date().timeIntervalSince(start))
        usleep(pause)
    }
    print(stored, failed, longest)
    fflush(stdout)
    _exit(0)
case "open":
    let start = Date(), store = try EventStore(directory: folder), took = Date().timeIntervalSince(start)
    print(String(format: "opened in %.3f s, unfinished %@", took, try store.hasPendingForget() ? "yes" : "no"))
    fflush(stdout)
    _exit(0)
case "fill":
    _ = try EventStore(directory: folder)
    var db: OpaquePointer?
    let file = folder.appendingPathComponent("minni.sqlite").path, megabytes = Int(arguments[3])!, words = Int(arguments[4])!
    guard sqlite3_open(file, &db) == SQLITE_OK else { exit(3) }
    func run(_ sql: String) { if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { fputs(String(cString: sqlite3_errmsg(db)), stderr); exit(3) } }
    run("PRAGMA secure_delete=FAST; PRAGMA synchronous=OFF; PRAGMA cache_size=-400000; PRAGMA temp_store=MEMORY")
    var insert: OpaquePointer?, row = 0, random = SystemRandomNumberGenerator()
    sqlite3_prepare_v2(db, "INSERT INTO events VALUES(?1,?2,?3,?4,?5,?6,'ocr',?7,?8,'minni','[]',?2)", -1, &insert, nil)
    let vocabulary = (0..<60_000).map { "w\(String($0 * 7_919 % 1_000_003, radix: 36))" }
    while (try FileManager.default.attributesOfItem(atPath: file)[.size] as! Int) < megabytes << 20 {
        run("BEGIN")
        for _ in 0..<2_000 {
            row += 1
            let app = row % 4_000 == 77 && row < 20_000 ? "five" : "app\(row % 7)"
            var text = "", left = words
            while left > 0 { text += vocabulary[Int(random.next() % 60_000)] + " "; left -= 1 }
            // Words that no other row has, to be searched for in the files after a Forget.
            if app == "five" || app == "app2" { for part in 0..<3 { text += "\(String(row * 3 + part, radix: 36))xqv\(app == "five" ? "five" : "seven") " } }
            for (slot, value) in [(1, "e\(row)"), (3, "App \(app)"), (4, "dev.\(app)"), (5, "Window \(row % 900) \(app)"), (6, "https://\(app).example/p\(row)"), (7, text), (8, "h\(row)")] {
                sqlite3_bind_text(insert, Int32(slot), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            sqlite3_bind_int64(insert, 2, Int64(row))
            guard sqlite3_step(insert) == SQLITE_DONE else { exit(3) }
            sqlite3_reset(insert)
        }
        run("COMMIT")
        // Some go the ordinary way, which leaves free pages with old text.
        if row % 40_000 == 0 { run("DELETE FROM events WHERE rowid IN (SELECT rowid FROM events WHERE rowid>\(row - 40_000) AND bundle_id='dev.app3' LIMIT 200)") }
        run("PRAGMA wal_checkpoint(TRUNCATE)")
    }
    sqlite3_finalize(insert)
    sqlite3_close(db)
    print(row)
case "measure":
    let store = try EventStore(directory: folder), file = folder.appendingPathComponent("minni.sqlite").path
    func size(_ path: String) -> Int64 { var info = stat(); return stat(path, &info) == 0 ? info.st_size : 0 }
    func free() -> Int64 { var volume = statfs(); statfs(folder.path, &volume); return Int64(volume.f_bavail) * Int64(volume.f_bsize) }
    func processor() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }
    let before = size(file), room = free()
    nonisolated(unsafe) var peak: Int64 = 0, log: Int64 = 0, least = room, isOver = false, hidden = 0.0
    nonisolated(unsafe) var last = Date(), spent: [String: Double] = [:]
    Thread.detachNewThread {
        while !isOver { peak = max(peak, size(file) + size(file + "-wal") - before); log = max(log, size(file + "-wal")); least = min(least, free()); usleep(20_000) }
    }
    store.watching { step in spent[step, default: 0] += Date().timeIntervalSince(last); last = Date() }
    let start = Date()
    last = start
    var removed = 0
    try store.tellingWhenRemoved({ _ in hidden = Date().timeIntervalSince(start) - (spent["record"] ?? 0) }) {
        switch arguments[3] {
        case "five": removed = try store.forgetApp("dev.five")
        case "seventh": removed = try store.forgetApp("dev.app2")
        case "nothing": removed = try store.forgetApp("dev.nobody")
        default: try store.cleanOnce(); try finish(store)
        }
    }
    let total = Date().timeIntervalSince(start)
    isOver = true
    var usage = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &usage) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
    let steps = ["record", "delete", "merge", "clear", "replace", "done"].map { "\($0) " + String(format: "%.2f", spent[$0] ?? 0) }.joined(separator: ", ")
    print(String(format: "%@: removed %d, total %.2f s, hidden %.2f s (%@), grew %.0f MB, log %.0f MB, disk %.0f MB, written %.0f MB, memory %.0f MB, processor %.1f s", arguments[3], removed, total, hidden, steps,
                 Double(peak) / 1e6, Double(log) / 1e6, Double(room - least) / 1e6, Double(usage.ri_diskio_byteswritten) / 1e6, Double(usage.ri_lifetime_max_phys_footprint) / 1e6, processor()))
    fflush(stdout)
    _exit(0)
default: exit(2)
}
