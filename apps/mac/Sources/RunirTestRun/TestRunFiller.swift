import Foundation
import MinniCore
import CSQLite

/// Fills a new test-run folder with invented data of realistic size: about 60,000 capture events in an
/// invented capture agent folder, and a few thousand session records in Claude Code's file format, over
/// about ninety days with some days empty. Every name, address and word is made up. The activity store is
/// left for the companion to fill, from these, the way it does for real data.
public enum TestRunFiller {
    public struct Plan: Sendable {
        public var events = 60_000
        public var sessionRecords = 3_600
        public var days = 90
        public var projects = 6
        /// Apps with a saved choice beside the ones that are captured. The first of them are installed on every Mac,
        /// so that their icons are found.
        public var otherApps = 0
        public var reads = 620
        /// Agent replies of about 2 MB each, the last thing said today.
        public var longMessages = 0
        /// The same seed gives the same folder, apart from the times, which count back from `now`.
        public var seed: UInt64 = 20_261_215
        public var now = Date()
        public init() {}

        /// The sizes of the audit of 2026-12-16: an activity store of about half a gigabyte, 300 projects, 465 apps and
        /// 30,620 reads. The check that nothing holds the interface runs on this.
        public static var large: Plan {
            var plan = Plan()
            (plan.events, plan.sessionRecords, plan.projects, plan.otherApps, plan.reads, plan.longMessages) = (250_000, 150_000, 300, 455, 30_620, 3)
            return plan
        }
    }

    public struct Summary: Sendable, Equatable {
        public var events = 0
        public var sessionRecords = 0
        public var sessions = 0
        public var daysWithActivity = 0
        public var daysWithoutActivity = 0
        public var apps = 0
        public var sites = 0
        public var readers = 0
        public var reads = 0
        /// The sources besides Claude Code, whose counts are `sessionRecords` and `sessions` above, each with what it holds.
        public var otherSources: [SourceCount] = []
    }

    /// The invented sessions of one source: records as its adapter makes them from the files.
    public struct SourceCount: Sendable, Equatable {
        public var name: String
        /// What its adapter calls the source.
        public var source: String
        public var records = 0
        public var sessions = 0
        public init(name: String, source: String) { (self.name, self.source) = (name, source) }
    }

    static let projectNames = ["alpha-api", "beta-web", "gamma-tools", "delta-docs", "epsilon-mobile", "zeta-infra"]
    public static let blockedSites = ["bank.example.test", "wallet.example.test"]
    public static let sites = ["docs.example.test", "shop.example.test", "news.example.test", "wiki.example.test", "mail.example.test", "maps.example.test"]

    struct App { let name: String; let bundle: String; let share: Int; let titles: [String]; let browser: Bool }
    static let apps: [App] = [
        App(name: "Browser Demo", bundle: "dev.example.browser", share: 30, titles: ["Reading", "Search", "Article", "Cart"], browser: true),
        App(name: "Code", bundle: "dev.example.alpha", share: 17, titles: ["main.swift", "parser.swift", "notes.md", "tests"], browser: false),
        App(name: "Code", bundle: "dev.example.beta", share: 6, titles: ["server.ts", "schema.sql", "readme"], browser: false),
        App(name: "Sketchpad", bundle: "dev.example.sketchpad", share: 11, titles: ["Logo draft", "Floor plan", "Poster"], browser: false),
        App(name: "Notes Demo", bundle: "dev.example.notes", share: 10, titles: ["Shopping list", "Meeting", "Ideas"], browser: false),
        App(name: "Terminal Demo", bundle: "dev.example.term", share: 10, titles: ["build", "tests", "logs"], browser: false),
        App(name: "Calendar", bundle: "dev.example.calendar", share: 6, titles: ["Week", "Month"], browser: false),
        App(name: "Chess Club", bundle: "dev.example.chess", share: 3, titles: ["Game"], browser: false),
        App(name: "Calculator", bundle: "dev.example.calculator", share: 2, titles: ["Sum"], browser: false),
        // No choice is recorded for this one: it appears under "waiting for a choice".
        App(name: "Mail Draft", bundle: "dev.example.mail", share: 5, titles: ["Draft", "Reply"], browser: false)
    ]

    public enum Failure: Error, LocalizedError {
        case database(String)
        public var errorDescription: String? { if case .database(let text) = self { text } else { nil } }
    }

    @discardableResult
    public static func fill(_ folder: TestRunFolder, plan: Plan = Plan()) throws -> Summary {
        var random = SplitMix(seed: plan.seed)
        var summary = Summary()
        let days = activeDays(plan, &random)
        summary.daysWithActivity = days.count
        summary.daysWithoutActivity = plan.days - days.count
        try fillCapture(folder.capture, plan: plan, days: days, random: &random, summary: &summary)
        try fillSessions(folder.claudeSessions, plan: plan, days: days, random: &random, summary: &summary, root: folder.root)
        // Each other source has a tenth of the turns, in sessions of its own; its random numbers are its own too.
        for source in inventedSessionSources {
            summary.otherSources.append(try source.fill(folder, turns: max(6, plan.sessionRecords / 10), days: days, seed: plan.seed, now: plan.now))
        }
        try InventedT3Store.write(folder)
        var counts = [
            "events": summary.events, "sessionRecords": summary.sessionRecords, "sessions": summary.sessions,
            "daysWithActivity": summary.daysWithActivity, "daysWithoutActivity": summary.daysWithoutActivity
        ]
        for other in summary.otherSources {
            counts["\(other.source)Records"] = other.records
            counts["\(other.source)Sessions"] = other.sessions
        }
        try folder.finish(counts)
        return summary
    }

    // MARK: Days

    /// Day numbers back from today (0 is today) that have activity. Some are left out, in runs, as a
    /// real calendar has: a weekend or two, a week away, single days. Today always has activity.
    static func activeDays(_ plan: Plan, _ random: inout SplitMix) -> [Int] {
        var quiet: Set<Int> = []
        for week in 0..<(plan.days / 7) where week > 0 {
            let weekend = week * 7 + 3
            if random.below(3) != 0 { quiet.insert(weekend); quiet.insert(weekend + 1) }
        }
        if plan.days > 60 { for day in 40...45 { quiet.insert(day) } }
        for _ in 0..<(plan.days / 12) { quiet.insert(1 + random.below(plan.days - 1)) }
        quiet.remove(0)
        return (0..<plan.days).filter { !quiet.contains($0) }
    }

    // MARK: Capture agent folder

    private static func fillCapture(_ directory: URL, plan: Plan, days: [Int], random: inout SplitMix, summary: inout Summary) throws {
        try DataDirectory.prepare(directory)
        let now = Clock.milliseconds(plan.now)
        let minute: Int64 = 60_000, hour = 60 * minute, day = 24 * hour
        let decided = now - 3 * day

        // Settings: per-app choices started; two blocked sites.
        var config = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: blockedSites,
                                 areasRoot: nil, ownerEmails: ["owner@example.test"], obsidianVaultRoots: [], appDecisions: [:])
        for app in apps where app.bundle != "dev.example.mail" {
            config.setDecision(bundleID: app.bundle, name: app.name, app.bundle == "dev.example.chess" ? .deny : .allow,
                               source: app.bundle == "dev.example.beta" || app.browser ? .settings : .prompt, now: decided)
        }
        for index in 0..<plan.otherApps {
            let app = index < installedApps.count ? installedApps[index] : (name: "Invented App \(index)", bundle: "dev.example.other\(index)")
            config.setDecision(bundleID: app.bundle, name: app.name, index % 4 == 0 ? .deny : .allow, source: .settings, now: decided)
        }
        let configURL = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(config).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

        // Readers, so that Connections has something to show.
        let registry = try ConsumerRegistry(directory: directory)
        func review(_ days: Double) -> String { Clock.iso(Clock.milliseconds(plan.now.addingTimeInterval(days * 86_400))) }
        let approved = Clock.iso(now - 40 * day)
        var readers: [String] = []
        for (client, provider, tiers, note, due) in [
            ("codex", "openai", ["summaries"], "Summaries only, for a coding assistant", 3.0),
            ("claude-code", "anthropic", ["summaries", "raw"], "Raw events while pairing on a repository", 31.0),
            ("cursor", "cursor", ["summaries"], "Editor trial", -6.0)
        ] {
            readers.append(try registry.add(client: client, provider: provider, tiers: tiers, local: false, termsNote: note,
                                            reviewBy: review(due), approvedAt: approved).0.id)
        }
        summary.readers = readers.count

        _ = try EventStore(directory: directory)
        var db: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent(CaptureFiles.store).path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw Failure.database("The invented capture store could not be opened.")
        }
        defer { sqlite3_close(db) }
        try exec(db, "BEGIN")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,'minni','[]',?)", -1, &statement, nil) == SQLITE_OK else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
        func bind(_ slot: Int32, _ text: String?) {
            if let text { sqlite3_bind_text(statement, slot, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } else { sqlite3_bind_null(statement, slot) }
        }

        // The events of each day, in time order, spread over waking hours. The share of each app is fixed.
        let weights = apps.flatMap { app in Array(repeating: app, count: app.share) }
        // Each active day gets a share of the events by a weight, 0.5 to 1.5 times an average day.
        let dayWeights = days.map { _ in 50 + random.below(100) }
        let totalWeight = max(1, dayWeights.reduce(0, +))
        var counts = dayWeights.map { plan.events * $0 / totalWeight }
        counts[counts.count - 1] += plan.events - counts.reduce(0, +)
        var serial = 0
        var seenSites: Set<String> = []
        var seenApps: Set<String> = []
        for (position, dayNumber) in days.enumerated().reversed() {
            var stamps: [Int64] = []
            let start = (now / day - Int64(dayNumber)) * day
            // 08:00 to 23:00 of the day, and never past the present: today, which may be early, takes what is behind it.
            let latest = min(start + 23 * hour, now - minute)
            let earliest = start + 8 * hour < latest ? start + 8 * hour : start
            let span = max(1, Int(latest - earliest))
            for _ in 0..<counts[position] { stamps.append(earliest + Int64(random.below(span))) }
            for stamp in stamps.sorted() {
                let app = weights[random.below(weights.count)]
                let title = app.titles[random.below(app.titles.count)]
                var address: String?
                if app.browser {
                    let site = sites[random.below(sites.count)]
                    address = "https://\(site)/\(["page", "item", "post", "doc"][random.below(4)])\(random.below(400))"
                    seenSites.insert(site)
                }
                seenApps.insert(app.bundle)
                serial += 1
                bind(1, "syn-\(serial)"); sqlite3_bind_int64(statement, 2, stamp); bind(3, app.name); bind(4, app.bundle)
                bind(5, "\(title) \(random.below(90))"); bind(6, address); bind(7, "ax")
                bind(8, text(about: app, serial: serial, &random)); bind(9, "h\(serial)"); sqlite3_bind_int64(statement, 10, stamp)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
                sqlite3_reset(statement)
            }
        }
        sqlite3_finalize(statement)

        // Reads by the readers, so the access history has pages.
        let removed = "00000000-0000-0000-0000-00000000dead"
        let who = readers + [removed]
        let tools = ["search", "timeline", "get_event", "search", "timeline"]
        for index in (0..<plan.reads).reversed() {
            // Spread over at most the 90 days the log is kept.
            let stamp = now - Int64(index) * min(47 * minute, 89 * day / Int64(plan.reads))
            try exec(db, "INSERT INTO access_log(ts_ms,consumer_id,tool,start_ms,end_ms,result_count,withheld_count) VALUES(\(stamp),'\(who[index % who.count])','\(tools[index % tools.count])',\(stamp - 2 * hour),\(stamp),\(index % 9),\(index % 3 == 0 ? 1 : 0))")
        }
        summary.reads = plan.reads
        try exec(db, "COMMIT")
        // Leave the file as a store that was shut down: no log of its own beside it.
        try? exec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
        summary.events = serial
        summary.apps = seenApps.count
        summary.sites = seenSites.count
    }

    private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
    }

    /// Invented text of about 700 characters. Never a real word of anyone's.
    static func text(about app: App, serial: Int, _ random: inout SplitMix) -> String {
        var parts = ["Invented \(app.name.lowercased()) text \(serial)."]
        for _ in 0..<(5 + random.below(4)) { parts.append(sentences[random.below(sentences.count)]) }
        return parts.joined(separator: " ")
    }

    static let sentences = [
        "The quick amber lantern sits beside a synthetic notebook.", "A made-up report lists three imaginary tasks for the week.",
        "Nothing here was written by anyone; every word is generated.", "The invented schedule moves the review to the following Tuesday.",
        "A pretend colleague asks whether the draft is ready for the committee.", "The sample page shows a table of fictional prices and dates.",
        "An imaginary build finished without warnings in forty seconds.", "The placeholder paragraph describes a harbour with two blue boats.",
        "Fictional meeting notes mention a budget, a venue and a timetable.", "A synthetic search returned eleven results about gardening tools.",
        "The made-up message thanks the team for a tidy handover.", "An invented bookmark points at a page about folding paper cranes.",
        "The sketch has a round window, a long table and a green door.", "A pretend list names apples, oats, tea and a small brass key.",
        "The generated log says the test passed on the second attempt.", "This sentence exists only to give the page some realistic length.",
        "An invented chart compares rainfall in four imaginary valleys.", "The fake invoice totals a round figure and has no real payee.",
        "A sample function sorts the list and returns the middle item.", "The dummy calendar entry repeats every second Thursday at noon."
    ]

    /// Apps that come with macOS.
    static let installedApps: [(name: String, bundle: String)] = [
        ("App Store", "AppStore"), ("Automator", "Automator"), ("Books", "iBooksX"), ("Calculator", "calculator"), ("Calendar", "iCal"),
        ("Chess", "Chess"), ("Clock", "clock"), ("Contacts", "AddressBook"), ("Dictionary", "Dictionary"), ("FaceTime", "FaceTime"),
        ("Find My", "findmy"), ("Finder", "finder"), ("Font Book", "FontBook"), ("Freeform", "freeform"), ("Home", "Home"),
        ("Image Capture", "Image_Capture"), ("Mail", "mail"), ("Maps", "Maps"), ("Messages", "MobileSMS"), ("Music", "Music"),
        ("News", "news"), ("Notes", "Notes"), ("Photo Booth", "PhotoBooth"), ("Photos", "Photos"), ("Podcasts", "podcasts"),
        ("Preview", "Preview"), ("QuickTime Player", "QuickTimePlayerX"), ("Reminders", "reminders"), ("Safari", "Safari"),
        ("Shortcuts", "shortcuts"), ("Stickies", "Stickies"), ("Stocks", "stocks"), ("System Settings", "systempreferences"),
        ("TextEdit", "TextEdit"), ("Time Machine", "backup.launcher"), ("Tips", "tips"), ("TV", "TV"), ("Voice Memos", "VoiceMemos"),
        ("Weather", "weather"), ("Activity Monitor", "ActivityMonitor"), ("Audio MIDI Setup", "audio.AudioMIDISetup"),
        ("Bluetooth File Exchange", "BluetoothFileExchange"), ("ColorSync Utility", "ColorSyncUtility"), ("Console", "Console"),
        ("Digital Color Meter", "DigitalColorMeter"), ("Disk Utility", "DiskUtility"), ("Grapher", "grapher"),
        ("Keychain Access", "keychainaccess"), ("Migration Assistant", "MigrateAssistant"), ("Screenshot", "screenshot.launcher"),
        ("Script Editor", "ScriptEditor2"), ("System Information", "SystemProfiler"), ("Terminal", "Terminal"),
        ("VoiceOver Utility", "VoiceOverUtility")
    ].map { ($0.0, "com.apple." + $0.1) }

    // MARK: Session records

    /// Adds `records` session records of today, in sessions of their own, as if agents had just written them. The app
    /// reads them at its next update, which takes a while when there are many.
    public static func grow(_ folder: TestRunFolder, records: Int, now: Date = Date()) throws {
        var plan = Plan()
        plan.sessionRecords = records; plan.now = now; plan.projects = 300
        var random = SplitMix(seed: UInt64(now.timeIntervalSince1970 * 1_000)), summary = Summary()
        try fillSessions(folder.claudeSessions, plan: plan, days: [0], random: &random, summary: &summary, root: folder.root,
                         firstSession: Int(now.timeIntervalSince1970 * 1_000))
    }

    private static func fillSessions(_ sessionsFolder: URL, plan: Plan, days: [Int], random: inout SplitMix, summary: inout Summary, root folderRoot: URL,
                                     firstSession: Int = 1_000) throws {
        let named = projectNames
        let projects = (0..<plan.projects).map { $0 < named.count ? named[$0] : "invented-\($0)" }
        let sessionCount = max(1, plan.sessionRecords / 90)
        let now = plan.now
        var records = 0
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ fields: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        }
        for index in 0..<sessionCount {
            let project = projects[index % projects.count]
            // The project folders are invented and are not made: a record names a place, it does not need it.
            let cwd = folderRoot.appendingPathComponent("Projects/\(project)").path
            let sessionID = String(format: "00000000-0000-4000-8000-%012d", firstSession + index)
            let dayNumber = days[random.below(days.count)]
            var moment = now.addingTimeInterval(-Double(dayNumber) * 86_400 + Double(-random.below(6 * 3600)) - 600)
            var lines: [String] = []
            var parent = "root"
            let target = records + (index == sessionCount - 1 ? plan.sessionRecords - records : plan.sessionRecords / sessionCount)
            var turn = 0
            while records < target {
                turn += 1
                let user = turn % 2 == 1
                let uuid = "\(sessionID)-\(turn)"
                moment = min(now.addingTimeInterval(-1), moment.addingTimeInterval(Double(5 + random.below(user ? 240 : 40))))
                // Every third session changes hands: one exchange in three comes from T3 Code.
                let entry = index % 3 == 0 && (turn - 1) / 2 % 3 == 2 ? "t3-code" : "cli"
                var fields: [String: Any] = [
                    "uuid": uuid, "sessionId": sessionID, "timestamp": formatter.string(from: moment), "cwd": cwd,
                    "gitBranch": "feature-\(index % 5)", "entrypoint": entry, "isSidechain": false, "userType": "external",
                    "version": "9.9.9", "parentUuid": parent
                ]
                let sentence = sentences[random.below(sentences.count)]
                if user {
                    fields["type"] = "user"
                    fields["message"] = ["role": "user", "content": "Invented request \(index)-\(turn): \(sentence)"]
                } else {
                    fields["type"] = "assistant"
                    fields["message"] = ["id": "msg-\(uuid)", "role": "assistant", "model": "model-a",
                                         "content": [["type": "text", "text": "Invented reply \(index)-\(turn): \(sentence)"]]]
                }
                lines.append(line(fields))
                parent = uuid
                records += 1
            }
            let folder = sessionsFolder.appendingPathComponent(project, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appendingPathComponent("\(sessionID).jsonl"))
        }
        for index in 0..<plan.longMessages {
            let sessionID = String(format: "00000000-0000-4000-9000-%012d", index)
            var text = "Invented long reply \(index): pelican"
            while text.utf8.count < 2_000_000 { text += "\n" + sentences[random.below(sentences.count)] }
            let fields: [String: Any] = [
                "uuid": sessionID + "-1", "sessionId": sessionID, "timestamp": formatter.string(from: now.addingTimeInterval(-60 * Double(index + 1))),
                "cwd": folderRoot.appendingPathComponent("Projects/\(projects[index % projects.count])").path, "entrypoint": "cli", "isSidechain": false,
                "userType": "external", "version": "9.9.9", "parentUuid": "root", "type": "assistant",
                "message": ["id": "msg-" + sessionID, "role": "assistant", "model": "model-a", "content": [["type": "text", "text": text]]]
            ]
            try Data((line(fields) + "\n").utf8).write(to: sessionsFolder.appendingPathComponent(projects[index % projects.count])
                .appendingPathComponent("\(sessionID).jsonl"))
        }
        summary.sessionRecords = records + plan.longMessages
        summary.sessions = sessionCount + plan.longMessages
    }
}

/// File names in the invented capture agent folder.
enum CaptureFiles { static let store = "minni.sqlite" }

/// A small, fixed random source, so a folder is the same each time it is made.
struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// 0..<limit
    mutating func below(_ limit: Int) -> Int { limit <= 1 ? 0 : Int(next() % UInt64(limit)) }
}
