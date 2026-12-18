import Foundation
import RunirSessionSearch
import RunirSources

private struct DaemonConfig: Decodable {
    let storeDirectory: String
    let refSecretHex: String
    let grants: [SessionSearchGrant]
    let forbiddenTokenHashes: [String]?
    let enabled: Bool?
    let checksAllowed: Bool?
    let readerAvailable: Bool?
}

private struct ControlOverlay: Decodable {
    let enabled: Bool?
    let checksAllowed: Bool?
    let readerAvailable: Bool?
    let revokedGrantIDs: [String]?
    let revokeBeforeDeliveryGrantIDs: [String]?
}

@main
struct RunirSessionSearchDaemon {
    static func main() {
        var configPath: String?
        var controlPath: String?
        var host = "127.0.0.1"
        var port: UInt16 = 0
        var i = 1
        let args = CommandLine.arguments
        while i < args.count {
            switch args[i] {
            case "--config":
                i += 1; if i < args.count { configPath = args[i] }
            case "--control-file":
                i += 1; if i < args.count { controlPath = args[i] }
            case "--host":
                i += 1; if i < args.count { host = args[i] }
            case "--port":
                i += 1; if i < args.count, let p = UInt16(args[i]) { port = p }
            default:
                break
            }
            i += 1
        }

        guard let configPath else {
            fputs("Usage: runir-session-searchd --config <config.json> [--host 127.0.0.1] [--port 0] [--control-file <ctrl.json>]\n", stderr)
            exit(2)
        }

        do {
            let raw = try Data(contentsOf: URL(fileURLWithPath: configPath))
            let cfg = try JSONDecoder().decode(DaemonConfig.self, from: raw)
            let policy = try SessionGrantPolicy(
                grants: cfg.grants,
                forbiddenTokenHashes: Set(cfg.forbiddenTokenHashes ?? [])
            )
            let cipher = try SessionReferenceCipher(secretHex: cfg.refSecretHex)
            let storeURL = URL(fileURLWithPath: cfg.storeDirectory, isDirectory: true)
            let service = SessionSearchService(
                storeDirectory: storeURL,
                policy: policy,
                cipher: cipher,
                enabled: cfg.enabled ?? true
            )

            let configuredChecks = cfg.checksAllowed
            let defaultReader = cfg.readerAvailable ?? true
            let controlURL = controlPath.map { URL(fileURLWithPath: $0) }

            let readControl: @Sendable () -> ControlOverlay? = {
                guard let controlURL, let data = try? Data(contentsOf: controlURL) else { return nil }
                return try? JSONDecoder().decode(ControlOverlay.self, from: data)
            }

            let readerContextProvider: @Sendable () -> SessionReaderContext = {
                let overlay = readControl()
                if let en = overlay?.enabled { service.setEnabled(en) }
                for id in overlay?.revokedGrantIDs ?? [] { policy.revoke(grantID: id) }
                // When neither overlay nor config overrides `checksAllowed`, inspect the real
                // `background-checks-allowed` file beside `storeURL` (off main thread).
                let checksAllowed = overlay?.checksAllowed
                    ?? configuredChecks
                    ?? ActivityStore.areBackgroundChecksAllowed(in: storeURL)
                let readerAvailable = overlay?.readerAvailable ?? defaultReader
                return SessionReaderContext(
                    checksAllowed: checksAllowed,
                    readerAvailable: readerAvailable
                )
            }

            let beforeDeliveryHook: @Sendable () -> Void = {
                if let overlay = readControl() {
                    if let en = overlay.enabled { service.setEnabled(en) }
                    for id in overlay.revokeBeforeDeliveryGrantIDs ?? [] { policy.revoke(grantID: id) }
                }
            }

            let server = try SessionSearchHTTPServer(
                service: service,
                host: host,
                readerContextProvider: readerContextProvider,
                beforeDeliveryHook: beforeDeliveryHook,
                logSink: { line in fputs("[session-search] \(line)\n", stderr); fflush(stderr) }
            )
            let boundPort = try server.start(port: port)
            let formattedHost = host.contains(":") ? "[\(host)]" : host
            print("LISTENING http://\(formattedHost):\(boundPort)")
            fflush(stdout)
            dispatchMain()
        } catch {
            fputs("fatal: \(error)\n", stderr)
            exit(1)
        }
    }
}
