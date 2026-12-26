import AppKit
import CSQLite
import Foundation
import MinniCore

func option(_ key: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of:key), args.indices.contains(index + 1) else { return nil }
    return args[index + 1]
}
func usage() -> Never {
    fputs("""
    minni import <export-dir> | serve [--port N] | stats [--perf] | purge
    minni consumer add --client NAME --provider NAME --tiers summaries[,raw] --terms-note TEXT --review-by ISO [--local]
    minni consumer list | consumer revoke <id>
    minni forget last <minutes> | range <start-ISO> <end-ISO> | app <name-or-bundle> | domain <domain> | clear [--all-sources]
    minni snapshot list | now | restore <name> | discard-restore-copy <name>

    """,stderr)
    exit(2)
}
do {
    let args = Array(CommandLine.arguments.dropFirst())
    // For the build: which SQLite this runs on. Reads and writes nothing.
    if args == ["--build-smoke"] { bundled_sqlite_print(); exit(0) }
    guard let command = args.first else { usage() }
    let grant = try CLIAdminAuthorization.requireIfNeeded(args, authorizer: DeviceOwnerAuthorizer()) { request in
        let app = NSApplication.shared
        guard app.setActivationPolicy(.accessory) else { return false }
        let alert = NSAlert()
        alert.messageText = "Allow \(request.client) to read Rúnir desktop activity?"
        let access = request.tiers.contains("raw") ? "summaries and raw captures" : "summaries only"
        let location = request.local ? "on this Mac" : "in the cloud"
        alert.informativeText = """
        Provider: \(request.provider) (\(location))
        Access: \(access)
        Review by: \(request.review)

        Continue to authenticate this request.
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Continue").keyEquivalent = ""
        app.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
    let directory = DataDirectory.url()
    let config = try DataDirectory.loadConfig(at: directory)
    if command == "snapshot", args.count == 3, args[1] == "restore" {
        try SnapshotRestore.restore(args[2], directory: directory)
        print("restored \(args[2])")
        exit(0)
    }
    if command == "snapshot", args.count == 3, args[1] == "discard-restore-copy" {
        try RestoreCopy.discard(args[2], directory: directory)
        print("discarded \(args[2])")
        exit(0)
    }
    let store = try EventStore(directory: directory)
    switch command {
    case "import":
        guard args.count == 2 else { usage() }
        print(try PiecesImporter.run(directory: URL(fileURLWithPath:args[1],isDirectory:true),store:store,config:config))
    case "serve":
        let port = UInt16(option("--port",in:args) ?? "39410")
        guard let port else { usage() }
        let registry = try ConsumerRegistry(directory:directory)
        let server = MCPHTTPServer(handler:MCPHandler(store:store,registry:registry))
        try server.start(port:port)
        print("Rúnir capture MCP listening on 127.0.0.1:\(port)")
        RunLoop.current.run()
    case "consumer":
        guard args.count >= 2 else { usage() }
        let registry = try ConsumerRegistry(directory:directory)
        switch args[1] {
        case "add":
            guard let grant else { usage() }
            let (consumer,token) = try registry.add(client: grant.client, provider: grant.provider, tiers: grant.tiers,
                                                    local: grant.local, termsNote: grant.note, reviewBy: grant.review)
            print("id: \(consumer.id)\ntoken: \(token)")
        case "list":
            for consumer in try registry.list() { print("\(consumer.id) \(consumer.client) \(consumer.provider) local=\(consumer.local) tiers=\(consumer.tiers.joined(separator:",")) approvedAt=\(consumer.approvedAt) reviewBy=\(consumer.reviewBy) policy=\(consumer.policyBasis) terms=\(consumer.termsNote)") }
        case "revoke":
            guard args.count == 3 else { usage() }
            try registry.revoke(args[2]); print("revoked")
        default: usage()
        }
    case "forget":
        guard args.count >= 2 else { usage() }
        switch args[1] {
        case "last": guard args.count == 3, let minutes = Int(args[2]) else { usage() }; try store.forgetLast(minutes:minutes)
        case "range": guard args.count == 4 else { usage() }; try store.forgetRange(start:Clock.parse(args[2]),end:Clock.parse(args[3]))
        case "app": guard args.count == 3 else { usage() }; try store.forgetApp(args[2])
        case "domain": guard args.count == 3 else { usage() }; try store.forgetDomain(args[2])
        case "clear": guard args.count == 2 || (args.count == 3 && args[2] == "--all-sources") else { usage() }; try store.clearAll(allSources:args.contains("--all-sources"))
        default: usage()
        }
        print("forgot")
    case "purge": try store.purge(); print("purged")
    case "snapshot":
        guard args.count == 2 else { usage() }
        switch args[1] {
        case "list":
            for item in try store.snapshots() {
                print("\(item.name) bytes=\(item.bytes) created=\(Clock.iso(Clock.milliseconds(item.created))) verified=\(item.verified)")
            }
            for copy in try RestoreCopy.list(directory: directory) {
                print("\(copy.name) bytes=\(copy.bytes) type=restore-copy")
            }
        case "now":
            let item = try store.snapshotNow(keep: config.snapshotKeep)
            print("\(item.name) bytes=\(item.bytes) verified=\(item.verified)")
        default: usage()
        }
    case "stats":
        if args.contains("--perf") { print(PerfLog.summary(directory: directory)); break }
        for warning in config.statsWarnings { print("warning: \(warning)") }
        for table in ["events","summaries","conversations","messages","access_log"] { print("\(table): \(try store.count(table))") }
    default: usage()
    }
} catch {
    fputs("minni: \(error)\n",stderr)
    exit(1)
}
