import Foundation
import Network

public enum SessionHTTPServerError: Error, Equatable {
    case invalidConfiguration(String)
}

private final class ListenerReadiness: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcome: Result<UInt16, Error>?

    func finish(_ result: Result<UInt16, Error>) {
        lock.lock(); defer { lock.unlock() }
        guard outcome == nil else { return }
        outcome = result
        semaphore.signal()
    }

    func result() -> Result<UInt16, Error>? {
        lock.lock(); defer { lock.unlock() }
        return outcome
    }
}

/// Loopback-only HTTP server exposing strictly `POST /session/search` and `POST /session/read` with
/// `Cache-Control: no-store`, proxy-header rejection, port separation from desktop
/// capture (`39410`) and Rúnir service (`7700`), and redacted diagnostics.
public final class SessionSearchHTTPServer: @unchecked Sendable {
    public static let forbiddenPorts: Set<UInt16> = [39410, 7700]
    private static let allowedBodyKeys: Set<String> = ["project", "query", "token_budget", "from_ms", "to_ms", "sources"]
    private static let allowedReadBodyKeys: Set<String> = ["ref", "token_budget"]
    private static let maxRequestBytes = 64 * 1024

    private let service: SessionSearchService
    private let host: String
    private let onBeforeRequest: (@Sendable () -> Void)?
    private let readerContextProvider: @Sendable () -> SessionReaderContext
    private let clockProvider: (@Sendable () -> Int64)?
    private let beforeDeliveryHook: (@Sendable () -> Void)?
    private let logSink: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "runir.session.search.http")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?

    public init(
        service: SessionSearchService,
        host: String = "127.0.0.1",
        onBeforeRequest: (@Sendable () -> Void)? = nil,
        readerContextProvider: @escaping @Sendable () -> SessionReaderContext = { SessionReaderContext() },
        clockProvider: (@Sendable () -> Int64)? = nil,
        beforeDeliveryHook: (@Sendable () -> Void)? = nil,
        logSink: (@Sendable (String) -> Void)? = nil
    ) throws {
        guard host == "127.0.0.1" || host == "::1" else {
            throw SessionHTTPServerError.invalidConfiguration("session search listener must bind to loopback (127.0.0.1 or ::1)")
        }
        self.service = service
        self.host = host
        self.onBeforeRequest = onBeforeRequest
        self.readerContextProvider = readerContextProvider
        self.clockProvider = clockProvider
        self.beforeDeliveryHook = beforeDeliveryHook
        self.logSink = logSink
        queue.setSpecific(key: queueKey, value: true)
    }

    private func onQueue<T>(_ action: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return action() }
        return queue.sync(execute: action)
    }

    @discardableResult
    public func start(port: UInt16 = 0) throws -> UInt16 {
        guard !Self.forbiddenPorts.contains(port) else {
            throw SessionHTTPServerError.invalidConfiguration("port \(port) is reserved for another Rúnir boundary")
        }
        let parameters = NWParameters.tcp
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let newListener = try NWListener(using: parameters)
        onQueue { self.listener = newListener }

        let readiness = ListenerReadiness()
        newListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let bound = newListener.port?.rawValue, bound > 0, !Self.forbiddenPorts.contains(bound) {
                    readiness.finish(.success(bound))
                } else {
                    readiness.finish(.failure(SessionHTTPServerError.invalidConfiguration("invalid bound port")))
                }
            case .failed(let err):
                readiness.finish(.failure(err))
            case .cancelled:
                readiness.finish(.failure(SessionHTTPServerError.invalidConfiguration("listener cancelled")))
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        newListener.start(queue: queue)

        guard readiness.semaphore.wait(timeout: .now() + 5) == .success, let result = readiness.result() else {
            onQueue { newListener.cancel(); self.listener = nil }
            throw SessionHTTPServerError.invalidConfiguration("loopback listener did not become ready")
        }
        do {
            return try result.get()
        } catch {
            onQueue { newListener.cancel(); self.listener = nil }
            throw error
        }
    }

    public func stop() {
        onQueue {
            listener?.cancel()
            listener = nil
        }
    }

    deinit {
        stop()
    }

    private func accept(_ connection: NWConnection) {
        let isLoopbackPeer: Bool
        if case .hostPort(let peerHost, _) = connection.endpoint {
            let desc = peerHost.debugDescription
            isLoopbackPeer = desc == "127.0.0.1"
                || desc == "::1"
                || desc.hasPrefix("::1%")
                || desc == "::ffff:127.0.0.1"
        } else {
            isLoopbackPeer = false
        }
        connection.start(queue: queue)
        receive(connection, isLoopbackPeer: isLoopbackPeer, buffer: Data())
    }

    private func receive(_ connection: NWConnection, isLoopbackPeer: Bool, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var collected = buffer
            if let chunk { collected.append(chunk) }
            if collected.count > Self.maxRequestBytes {
                self.send(connection, status: 400, body: Self.errorJSON(.invalid))
                return
            }
            if let reply = self.tryHandle(collected, isLoopbackPeer: isLoopbackPeer) {
                self.send(connection, status: reply.status, body: reply.body)
                return
            }
            if complete || error != nil {
                connection.cancel()
                return
            }
            self.receive(connection, isLoopbackPeer: isLoopbackPeer, buffer: collected)
        }
    }

    private func tryHandle(_ data: Data, isLoopbackPeer: Bool) -> (status: Int, body: String)? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard sep.lowerBound <= 16 * 1024,
              let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else {
            return (400, Self.errorJSON(.invalid))
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return (400, Self.errorJSON(.invalid)) }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return (400, Self.errorJSON(.invalid)) }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return (400, Self.errorJSON(.invalid)) }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard headers[key] == nil else { return (400, Self.errorJSON(.invalid)) }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let bodySlice = data[sep.upperBound...]
        if let te = headers["transfer-encoding"], !te.isEmpty {
            return (400, Self.errorJSON(.invalid))
        }
        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsedLength = Int(rawLength), parsedLength >= 0, parsedLength <= Self.maxRequestBytes else {
                return (400, Self.errorJSON(.invalid))
            }
            contentLength = parsedLength
        } else {
            contentLength = 0
        }
        guard bodySlice.count >= contentLength else { return nil }
        let bodyData = bodySlice.prefix(contentLength)

        let reply = routeRequest(
            method: method,
            path: path,
            headers: headers,
            bodyData: Data(bodyData),
            isLoopbackPeer: isLoopbackPeer
        )
        // Redacted log only: sanitized method, route, and status; NEVER bearer tokens, refs, queries, snippets, or hidden counts.
        let safeMethod = (method == "POST" || method == "GET" || method == "HEAD" || method == "OPTIONS") ? method : "<other>"
        let safePath = (path == "/session/search" || path == "/session/read") ? path : "<other>"
        logSink?("\(safeMethod) \(safePath) status=\(reply.status)")
        return reply
    }

    private func routeRequest(
        method: String,
        path: String,
        headers: [String: String],
        bodyData: Data,
        isLoopbackPeer: Bool
    ) -> (status: Int, body: String) {
        guard method == "POST", path == "/session/search" || path == "/session/read" else {
            return (404, Self.errorJSON(.unavailable))
        }
        let isRead = path == "/session/read"
        func err(_ status: Int, searchCode: SessionSearchErrorCode, readCode: SessionReadErrorCode) -> (Int, String) {
            (status, isRead ? Self.readErrorJSON(readCode) : Self.errorJSON(searchCode))
        }

        // Refresh control state before checking enable flags so live disable and re-enable take effect immediately
        // without running unneeded background-checks disk lookups on `/session/read`.
        onBeforeRequest?()
        let readerContext: SessionReaderContext?
        if isRead {
            guard service.isReadEnabled else {
                return err(404, searchCode: .unavailable, readCode: .unavailable)
            }
            readerContext = nil
        } else {
            readerContext = readerContextProvider()
            guard service.isEnabled else {
                return err(404, searchCode: .unavailable, readCode: .unavailable)
            }
        }
        guard isLoopbackPeer,
              headers["forwarded"] == nil,
              headers["x-forwarded-for"] == nil else {
            return err(403, searchCode: .denied, readCode: .denied)
        }
        let contentType = headers["content-type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        guard contentType == "application/json" else {
            return err(400, searchCode: .invalid, readCode: .invalid)
        }
        guard let authHeader = headers["authorization"],
              authHeader.hasPrefix("Bearer ") else {
            return err(403, searchCode: .denied, readCode: .denied)
        }
        let bearerToken = String(authHeader.dropFirst("Bearer ".count))

        if isRead {
            guard let readRequest = Self.parseReadBody(bodyData) else {
                return (400, Self.readErrorJSON(.invalid))
            }
            let outcome = service.read(
                bearerToken: bearerToken,
                request: readRequest,
                clock: clockProvider,
                onBeforeDelivery: beforeDeliveryHook
            )
            switch outcome {
            case .ok(let json):
                return (200, json)
            case .error(let status, let code):
                return (status, Self.readErrorJSON(code))
            }
        }

        guard let request = Self.parseBody(bodyData) else {
            return (400, Self.errorJSON(.invalid))
        }

        let outcome = service.search(
            bearerToken: bearerToken,
            request: request,
            clock: clockProvider,
            readerContext: readerContext ?? SessionReaderContext(),
            onBeforeDelivery: beforeDeliveryHook
        )
        switch outcome {
        case .ok(let json):
            return (200, json)
        case .error(let status, let code):
            return (status, Self.errorJSON(code))
        }
    }

    private static func strictInt64(_ raw: Any) -> Int64? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d.rounded() == d, d >= Double(Int64.min), d <= 9_007_199_254_740_991 else { return nil }
        return num.int64Value
    }

    private static func parseStrictObject(_ data: Data, allowedKeys: Set<String>) -> [String: Any]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else {
            return nil
        }
        for key in dict.keys {
            guard allowedKeys.contains(key) else { return nil }
        }
        return dict
    }

    private static func parseBody(_ data: Data) -> SessionSearchRequest? {
        guard let dict = parseStrictObject(data, allowedKeys: allowedBodyKeys),
              let query = dict["query"] as? String,
              let rawBudget = dict["token_budget"],
              let budget64 = strictInt64(rawBudget),
              budget64 >= Int64(Int.min), budget64 <= Int64(Int.max) else {
            return nil
        }
        // `project` may be omitted (a global grant); when present it must be a string.
        var project: String? = nil
        if let rawProject = dict["project"] {
            guard let value = rawProject as? String else { return nil }
            project = value
        }
        var fromMs: Int64? = nil
        if let rawFrom = dict["from_ms"] {
            guard let v = strictInt64(rawFrom) else { return nil }
            fromMs = v
        }
        var toMs: Int64? = nil
        if let rawTo = dict["to_ms"] {
            guard let v = strictInt64(rawTo) else { return nil }
            toMs = v
        }
        var sources: [String]? = nil
        if let rawSources = dict["sources"] {
            guard let arr = rawSources as? [String] else { return nil }
            sources = arr
        }
        return SessionSearchRequest(
            project: project,
            query: query,
            tokenBudget: Int(budget64),
            fromMs: fromMs,
            toMs: toMs,
            sources: sources
        )
    }

    private static func parseReadBody(_ data: Data) -> SessionReadRequest? {
        guard let dict = parseStrictObject(data, allowedKeys: allowedReadBodyKeys),
              dict.count == 2,
              let ref = dict["ref"] as? String,
              let rawBudget = dict["token_budget"],
              let budget64 = strictInt64(rawBudget),
              budget64 >= Int64(Int.min), budget64 <= Int64(Int.max) else {
            return nil
        }
        return SessionReadRequest(ref: ref, tokenBudget: Int(budget64))
    }

    private static func errorJSON(_ code: String) -> String {
        "{\"ok\":false,\"code\":\"\(code)\"}"
    }

    private static func errorJSON(_ code: SessionSearchErrorCode) -> String {
        errorJSON(code.rawValue)
    }

    private static func readErrorJSON(_ code: SessionReadErrorCode) -> String {
        errorJSON(code.rawValue)
    }

    private func send(_ connection: NWConnection, status: Int, body: String) {
        let bodyBytes = Data(body.utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = "Service Unavailable"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(bodyBytes)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
