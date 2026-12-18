import Foundation
import RunirSessionSearch

@main
struct RunirSessionSearchDaemon {
    static func main() {
        var configPath: String?
        var host = "127.0.0.1"
        var port: UInt16 = 0
        var seenHost = false
        var seenPort = false

        let args = CommandLine.arguments
        var i = 1
        func failUsage(_ message: String) -> Never {
            fputs("\(message)\nUsage: runir-session-searchd --config <config.json> [--host 127.0.0.1] [--port 0]\n", stderr)
            exit(2)
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--config":
                guard configPath == nil, i + 1 < args.count, !args[i + 1].isEmpty else {
                    failUsage("invalid --config argument")
                }
                configPath = args[i + 1]
                i += 2
            case "--host":
                guard !seenHost, i + 1 < args.count, !args[i + 1].isEmpty else {
                    failUsage("invalid --host argument")
                }
                host = args[i + 1]
                seenHost = true
                i += 2
            case "--port":
                guard !seenPort, i + 1 < args.count, let parsed = UInt16(args[i + 1]) else {
                    failUsage("invalid --port argument")
                }
                port = parsed
                seenPort = true
                i += 2
            default:
                failUsage("unsupported argument: \(arg)")
            }
        }

        guard let configPath else {
            failUsage("missing required --config argument")
        }

        do {
            let loader = try TrustedSessionConfigLoader(configURL: URL(fileURLWithPath: configPath))
            let service = loader.makeService()
            let server = try SessionSearchHTTPServer(
                service: service,
                host: host,
                onBeforeRequest: { loader.reload() },
                readerContextProvider: { loader.currentReaderContext() },
                clockProvider: nil,
                beforeDeliveryHook: nil,
                logSink: { line in fputs("[session-search] \(line)\n", stderr); fflush(stderr) }
            )
            let boundPort = try server.start(port: port)
            let formattedHost = host.contains(":") ? "[\(host)]" : host
            print("LISTENING http://\(formattedHost):\(boundPort)")
            fflush(stdout)
            withExtendedLifetime(server) {
                dispatchMain()
            }
        } catch {
            fputs("fatal: \(error)\n", stderr)
            exit(1)
        }
    }
}
