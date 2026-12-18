import Foundation
import Network

private final class ListenerReadiness: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value:0)
    private let lock = NSLock()
    private var outcome: Result<Void,Error>?
    func finish(_ result: Result<Void,Error>) {
        lock.lock(); defer { lock.unlock() }
        guard outcome == nil else { return }
        outcome = result; semaphore.signal()
    }
    func result() -> Result<Void,Error>? { lock.lock(); defer { lock.unlock() }; return outcome }
}

public final class MCPHTTPServer: @unchecked Sendable {
    private let handler: MCPHandler
    private let queue = DispatchQueue(label: "minni.http")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?
    public init(handler: MCPHandler) {
        self.handler = handler
        queue.setSpecific(key:queueKey,value:true)
    }
    private func onQueue(_ action: () -> Void) {
        if DispatchQueue.getSpecific(key:queueKey) == true { action() }
        else { queue.sync(execute:action) }
    }
    public func start(port: UInt16 = 39410) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw MinniError.invalid("Invalid port") }
        let listener = try NWListener(using: parameters, on: endpointPort)
        onQueue { self.listener = listener }
        let readiness = ListenerReadiness()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: readiness.finish(.success(()))
            case .failed(let error): readiness.finish(.failure(error))
            case .cancelled: readiness.finish(.failure(MinniError.invalid("Listener cancelled")))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard readiness.semaphore.wait(timeout:.now()+5) == .success, let result = readiness.result() else {
            onQueue { listener.cancel(); self.listener = nil }; throw MinniError.invalid("Loopback listener did not become ready")
        }
        do { try result.get() } catch { onQueue { listener.cancel(); self.listener = nil }; throw error }
    }
    public func stop() { onQueue { listener?.cancel(); listener = nil } }
    deinit {
        if DispatchQueue.getSpecific(key:queueKey) == true { listener?.cancel(); listener = nil }
        else { queue.sync { listener?.cancel(); listener = nil } }
    }
    private func accept(_ connection: NWConnection) {
        let peer: String
        if case .hostPort(let host, _) = connection.endpoint { peer = host.debugDescription } else { peer = "unknown" }
        connection.start(queue: queue)
        receive(connection, peer: peer, bytes: Data())
    }
    private func receive(_ connection: NWConnection, peer: String, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var collected = bytes
            if let chunk { collected.append(chunk) }
            if collected.count > 2 * 1024 * 1024 { self.send(connection, HTTPReply(status:413,body:Data("{}".utf8))); return }
            if let parsed = self.parse(collected, peer:peer) { self.send(connection,parsed); return }
            if complete || error != nil { connection.cancel(); return }
            self.receive(connection,peer:peer,bytes:collected)
        }
    }
    func parse(_ data: Data, peer: String) -> HTTPReply? {
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard boundary.lowerBound <= 32 * 1024, let head = String(data:data[..<boundary.lowerBound],encoding:.utf8) else { return HTTPReply(status:400,body:Data("{}".utf8)) }
        let lines = head.components(separatedBy:"\r\n")
        guard let first = lines.first else { return HTTPReply(status:400,body:Data("{}".utf8)) }
        let start = first.split(separator:" ")
        guard start.count >= 2 else { return HTTPReply(status:400,body:Data("{}".utf8)) }
        var headers: [String:String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of:":") else { return HTTPReply(status:400,body:Data("{}".utf8)) }
            let key = line[..<colon].lowercased()
            if headers[key] != nil { return HTTPReply(status:400,body:Data("{}".utf8)) }
            headers[key] = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces)
        }
        if start[0] == "GET" {
            return handler.handle(path:String(start[1]),method:"GET",headers:headers,body:Data(),peer:peer)
        }
        guard let lengthString = headers["content-length"], let length = Int(lengthString), length >= 0, length <= 1024 * 1024 else { return HTTPReply(status:411,body:Data("{}".utf8)) }
        let bodyStart = boundary.upperBound
        guard data.count - bodyStart >= length else { return nil }
        return handler.handle(path:String(start[1]),method:String(start[0]),headers:headers,body:Data(data[bodyStart..<(bodyStart+length)]),peer:peer)
    }
    private func send(_ connection: NWConnection, _ reply: HTTPReply) {
        let reason: String
        switch reply.status { case 200: reason="OK"; case 202: reason="Accepted"; case 401: reason="Unauthorized"; case 403: reason="Forbidden"; case 404: reason="Not Found"; case 405: reason="Method Not Allowed"; case 413: reason="Payload Too Large"; default: reason="Bad Request" }
        var bytes = Data("HTTP/1.1 \(reply.status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n".utf8)
        bytes.append(reply.body)
        connection.send(content:bytes,completion:.contentProcessed { _ in connection.cancel() })
    }
}
