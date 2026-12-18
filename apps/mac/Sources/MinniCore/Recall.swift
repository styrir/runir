import Foundation
import CryptoKit

public struct Consumer: Codable, Sendable {
    public let id: String; public let client: String; public let provider: String; public let local: Bool
    public let tiers: [String]; public let approvedAt: String; public let reviewBy: String
    public let termsNote: String; public let policyBasis: String; public let tokenHash: String
    public var canReadRaw: Bool { tiers.contains("raw") }
}
/// A client approved on this Mac only, in addition to the published clients named in `ConsumerRegistry.add`.
/// `local` clients need an on-device provider; other clients are approved for `provider` alone, including the raw tier.
private struct LocalClientApproval: Decodable { let client: String; let provider: String?; let local: Bool }

public final class ConsumerRegistry: @unchecked Sendable {
    private let url: URL
    private let approvedClientsURL: URL
    private let lock = NSLock()
    /// True for a registry from `init(readOnly:)`. `add` and `revoke` throw.
    public let isReadOnly: Bool
    /// Reads the registry without creating a file or changing a permission. With no
    /// registry file there are no registrations.
    public init(readOnly directory: URL) {
        url = directory.appendingPathComponent("consumers.json")
        approvedClientsURL = directory.appendingPathComponent("approved-clients.json")
        isReadOnly = true
    }
    public init(directory: URL) throws {
        isReadOnly = false
        try DataDirectory.prepare(directory)
        url = directory.appendingPathComponent("consumers.json")
        approvedClientsURL = directory.appendingPathComponent("approved-clients.json")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data("[]".utf8).write(to: url, options: .atomic)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public func list() throws -> [Consumer] {
        lock.lock(); defer { lock.unlock() }
        if isReadOnly, !FileManager.default.fileExists(atPath: url.path) { return [] }
        return try JSONDecoder().decode([Consumer].self, from: Data(contentsOf: url))
    }
    public func add(client: String, provider: String, tiers: [String], local: Bool, termsNote: String, reviewBy: String, approvedAt: String = Clock.iso(Clock.milliseconds())) throws -> (Consumer,String) {
        try requireWritable()
        guard !client.isEmpty, !provider.isEmpty, tiers.contains("summaries"), Set(tiers).isSubset(of: ["summaries","raw"]), !termsNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MinniError.invalid("Client, provider, approved tiers and reviewed terms note required") }
        let review = try Clock.parse(reviewBy); let approval = try Clock.parse(approvedAt)
        guard review > approval else { throw MinniError.invalid("Review date must follow approval") }
        let clientKey = client.lowercased(), providerKey = provider.lowercased()
        if local {
            guard ["ollama", "on-device", "local"].contains(providerKey) else { throw MinniError.invalid("Local consumer needs an on-device provider") }
            guard try clientKey == "hermes" || approvedOnThisMac(clientKey, provider: nil) else { throw MinniError.invalid("Local consumer is not approved") }
        } else {
            var allowed = (clientKey == "claude-code" && providerKey == "anthropic") ||
                (clientKey == "codex" && providerKey == "openai") ||
                (clientKey == "grok" && providerKey == "xai") ||
                (clientKey == "cursor" && providerKey == "cursor")
            // pi and hermes keep their own raw-tier rule below; the local file cannot widen it.
            if !allowed, !["pi", "hermes"].contains(clientKey) { allowed = try approvedOnThisMac(clientKey, provider: providerKey) }
            guard allowed || clientKey == "pi" || clientKey == "hermes" else { throw MinniError.invalid("Cloud provider and client are not approved") }
            guard !tiers.contains("raw") || allowed || (clientKey == "pi" && ["openai", "xai", "anthropic"].contains(providerKey)) else { throw MinniError.invalid("Cloud raw tier is not approved for this provider and client") }
        }
        let token = (0..<32).map { _ in UInt8.random(in: .min ... .max) }.map { String(format: "%02x", $0) }.joined()
        let consumer = Consumer(id:UUID().uuidString,client:client,provider:provider,local:local,tiers:tiers,approvedAt:approvedAt,reviewBy:reviewBy,termsNote:termsNote,policyBasis:"minni-consumer-policy/v1",tokenHash:Self.hash(token))
        lock.lock(); defer { lock.unlock() }
        var existing = try JSONDecoder().decode([Consumer].self, from: Data(contentsOf: url))
        existing.append(consumer)
        try save(existing)
        return (consumer,token)
    }
    /// No file approves nothing; an unreadable file throws, so the registration is refused.
    private func approvedOnThisMac(_ client: String, provider: String?) throws -> Bool {
        guard FileManager.default.fileExists(atPath: approvedClientsURL.path) else { return false }
        return try JSONDecoder().decode([LocalClientApproval].self, from: Data(contentsOf: approvedClientsURL)).contains {
            $0.client.lowercased() == client && (provider == nil ? $0.local : !$0.local && $0.provider?.lowercased() == provider)
        }
    }
    private func requireWritable() throws {
        if isReadOnly { throw MinniError.invalid("The registry is open for reading only") }
    }
    public func revoke(_ id: String) throws {
        try requireWritable()
        lock.lock(); defer { lock.unlock() }
        var existing = try JSONDecoder().decode([Consumer].self, from: Data(contentsOf: url))
        let before = existing.count; existing.removeAll { $0.id == id }
        guard existing.count < before else { throw MinniError.invalid("Consumer not found") }
        try save(existing)
    }
    public func authenticate(_ token: String) throws -> Consumer? {
        let digest = Self.hash(token)
        return try list().first { $0.tokenHash == digest && (try? Clock.parse($0.reviewBy)) ?? 0 > Clock.milliseconds() }
    }
    private func save(_ consumers: [Consumer]) throws {
        try JSONEncoder().encode(consumers).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func hash(_ token: String) -> String { SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined() }
}

public struct HTTPReply: Sendable { public let status: Int; public let body: Data
    public init(status: Int, body: Data) { self.status=status; self.body=body }
}
public final class MCPHandler: @unchecked Sendable {
    private let store: EventStore; private let registry: ConsumerRegistry; private let config: MinniConfig
    public init(store: EventStore, registry: ConsumerRegistry, config: MinniConfig) { self.store=store; self.registry=registry; self.config=config }
    private func reply(_ status: Int, _ object: Any) -> HTTPReply {
        HTTPReply(status: status, body: (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data("{}".utf8))
    }
    public func handle(path: String, method: String, headers: [String:String], body: Data, peer: String) -> HTTPReply {
        guard peer == "127.0.0.1" || peer == "::1" else { return reply(403,["error":"non-loopback peer"]) }
        if let origin = headers["origin"] {
            guard let parts = URLComponents(string: origin), ["127.0.0.1","localhost","[::1]","::1"].contains(parts.host ?? ""), ["http","https"].contains(parts.scheme ?? "") else { return reply(403,["error":"non-loopback origin"]) }
        }
        guard path == "/mcp" else { return reply(404,["error":"not found"]) }
        if method == "GET" { return HTTPReply(status:405,body:Data()) }
        guard method == "POST", headers["content-type"]?.lowercased().hasPrefix("application/json") == true else { return reply(404,["error":"not found"]) }
        guard let header = headers["authorization"], header.hasPrefix("Bearer "), let consumer = try? registry.authenticate(String(header.dropFirst(7))) else { return reply(401,["error":"unauthorized"]) }
        guard let input = try? JSONSerialization.jsonObject(with: body) else { return reply(400,Self.rpcError(id:NSNull(),code:-32700,message:"Parse error")) }
        if let batch = input as? [Any] {
            guard !batch.isEmpty else { return reply(400,Self.rpcError(id:NSNull(),code:-32600,message:"Invalid Request")) }
            let responses = batch.compactMap { message in self.process(message, consumer:consumer) }
            return responses.isEmpty ? HTTPReply(status:202,body:Data()) : reply(200,responses)
        }
        guard let request = input as? [String:Any] else { return reply(400,Self.rpcError(id:NSNull(),code:-32600,message:"Invalid Request")) }
        guard let response = process(request,consumer:consumer) else { return HTTPReply(status:202,body:Data()) }
        return reply(200,response)
    }
    private static func rpcError(id: Any, code: Int, message: String) -> [String:Any] {
        ["jsonrpc":"2.0","id":id,"error":["code":code,"message":message]]
    }
    private func process(_ message: Any, consumer: Consumer) -> [String:Any]? {
        guard let request = message as? [String:Any], request["jsonrpc"] as? String == "2.0" else {
            return Self.rpcError(id:NSNull(),code:-32600,message:"Invalid Request")
        }
        guard let method = request["method"] as? String else {
            if request["result"] != nil || request["error"] != nil { return nil } // Client response.
            return Self.rpcError(id:NSNull(),code:-32600,message:"Invalid Request")
        }
        guard let id = request["id"] else { return nil } // Notification, including unknown methods.
        guard id is String || id is NSNumber, !(id is NSNull) else {
            return Self.rpcError(id:NSNull(),code:-32600,message:"Invalid Request")
        }
        func success(_ result: Any) -> [String:Any] { ["jsonrpc":"2.0","id":id,"result":result] }
        func failure(_ code: Int, _ message: String) -> [String:Any] { Self.rpcError(id:id,code:code,message:message) }
        switch method {
        case "initialize":
            let requested = (request["params"] as? [String:Any])?["protocolVersion"] as? String
            let version = requested.flatMap { ["2025-06-18","2025-03-26"].contains($0) ? $0 : nil } ?? "2025-06-18"
            return success(["protocolVersion":version,"capabilities":["tools":[:]],"serverInfo":["name":"minni","version":"0.2.0"]])
        case "ping": return success([:])
        case "tools/list": return success(["tools":consumer.canReadRaw ? Self.tools : Self.tools.filter { ["timeline","search"].contains($0["name"] as? String ?? "") }])
        case "tools/call":
            guard let params = request["params"] as? [String:Any], let tool = params["name"] as? String else { return failure(-32602,"tool name required") }
            let args = params["arguments"] as? [String:Any] ?? [:]
            do {
                let result = try call(tool, args: args, consumer: consumer)
                let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                return success(["content":[["type":"text","text":String(decoding:data,as:UTF8.self)]],"isError":false])
            } catch {
                try? store.log(consumer:consumer.id,tool:tool,start:(args["start"] as? String).flatMap { try? Clock.parse($0) },end:(args["end"] as? String).flatMap { try? Clock.parse($0) },count:0,withheld:0)
                return failure(-32602,String(describing:error))
            }
        default: return failure(-32601,"Method not found")
        }
    }
    public func call(_ tool: String, args: [String:Any], consumer: Consumer) throws -> [String:Any] {
        var start: Int64?; var end: Int64?
        var resultCount = 0; var withheld = 0
        if let value = args["start"] as? String { start = try Clock.parse(value) }
        if let value = args["end"] as? String { end = try Clock.parse(value) }
        let defaultLimit = tool == "timeline" ? 50 : 20
        let limit = max(1,min(args["limit"] as? Int ?? defaultLimit,500))
        let apps = args["apps"] as? [String] ?? []
        var searchOffset = 0
        var conversationCursor: (Int64,String)?
        var items: [RecallItem]
        switch tool {
        case "timeline":
            guard let start, let end else { throw MinniError.invalid("timeline requires start and end") }
            var cursor: (Int64,String)?
            if let encoded = args["cursor"] as? String {
                guard let data = Data(base64Encoded:encoded), let decoded = String(data:data,encoding:.utf8) else { throw MinniError.invalid("Invalid cursor") }
                let parts = decoded.split(separator:"|",maxSplits:1,omittingEmptySubsequences:false)
                guard parts.count == 2, let timestamp = Int64(parts[0]) else { throw MinniError.invalid("Invalid cursor") }
                cursor = (timestamp,String(parts[1]))
            }
            items = try store.timeline(start:start,end:end,includeRaw:consumer.canReadRaw,apps:apps,limit:limit,cursor:cursor,includeWithheld:consumer.local)
            if !consumer.local { withheld = try store.withheldTimeline(start:start,end:end,includeRaw:consumer.canReadRaw,apps:apps) }
        case "search":
            guard let query = args["query"] as? String else { throw MinniError.invalid("query required") }
            if let encoded = args["cursor"] as? String {
                guard let data = Data(base64Encoded:encoded), let raw = String(data:data,encoding:.utf8), raw.hasPrefix("search:"), let offset = Int(raw.dropFirst(7)), offset >= 0 else { throw MinniError.invalid("Invalid cursor") }
                searchOffset = offset
            }
            items = try store.search(query,start:start,end:end,includeRaw:consumer.canReadRaw,apps:apps,limit:limit,offset:searchOffset,includeWithheld:consumer.local)
            // Keep search eligibility ahead of scoring, top-k, counts, snippet selection, and pagination:
            // never count forbidden search matches into cloud delivery metadata or access logs.
        case "get_events":
            guard consumer.canReadRaw else { throw MinniError.invalid("raw tier required") }
            guard let ids = args["ids"] as? [String], ids.count <= 500 else { throw MinniError.invalid("ids required, maximum 500") }
            items = try ids.compactMap { try store.event(id:$0,includeWithheld:consumer.local) }
            if !consumer.local { withheld = try store.withheldEvents(ids:ids) }
        case "get_conversation":
            guard consumer.canReadRaw else { throw MinniError.invalid("raw tier required") }
            guard let id = args["id"] as? String else { throw MinniError.invalid("conversation id required") }
            if let encoded = args["cursor"] as? String {
                guard let data = Data(base64Encoded:encoded), let decoded = String(data:data,encoding:.utf8) else { throw MinniError.invalid("Invalid cursor") }
                let parts = decoded.split(separator:"|",maxSplits:1,omittingEmptySubsequences:false)
                guard parts.count == 2, let timestamp = Int64(parts[0]) else { throw MinniError.invalid("Invalid cursor") }
                conversationCursor = (timestamp,String(parts[1]))
            }
            items = try store.conversation(id:id,limit:limit,cursor:conversationCursor,includeWithheld:consumer.local)
            if !consumer.local { withheld = try store.withheldConversation(id:id) }
        default: throw MinniError.invalid("Unknown tool")
        }
        let lastReturned = items.last
        let rendered: [[String:Any]] = items.map { item in
            func secure(_ value: String) -> String {
                let masked = TextMask.credentials(value)
                return consumer.local || item.type == "summary" ? masked : TextMask.thirdPartyContacts(masked,ownerEmails:config.ownerEmails)
            }
            var payload: [String:Any] = ["id":secure(item.id),"type":secure(item.type),"ts":secure(item.ts),"source":secure(item.source),"flags":item.flags.map(secure)]
            if let end = item.end { payload["end"] = secure(end) }
            if let app = item.app { payload["app"] = secure(app) }
            if let bundle = item.bundleId { payload["bundleId"] = secure(bundle) }
            if let window = item.window { payload["window"] = secure(window) }
            if let url = item.url { payload["url"] = secure(url) }
            if let name = item.name { payload["name"] = secure(name) }
            if let kind = item.kind { payload["kind"] = secure(kind) }
            if let anchorId = item.anchorId { payload["anchorId"] = secure(anchorId) }
            if let conversationID = item.conversationId { payload["conversationId"] = secure(conversationID) }
            let text = secure(item.text)
            let bounded = tool == "get_events" ? text : String(text.prefix(2_000))
            payload[tool == "search" ? "snippet" : "text"] = bounded
            if tool != "get_events" && text.count > bounded.count { payload["truncated"] = true }
            if tool == "get_events", item.type == "event", item.source == "minni", item.kind == "ocr",
               let observation = recallObservationPayload(eventID: item.id) {
                payload["observation"] = observation
            }
            return payload
        }
        resultCount = rendered.count
        try store.log(consumer:consumer.id,tool:tool,start:start,end:end,count:resultCount,withheld:withheld)
        var response: [String:Any] = ["items":rendered,"localOnlyWithheld":withheld]
        if tool == "timeline", let last = lastReturned, TextMask.credentials(last.id) == last.id {
            response["nextCursor"] = Data("\(try Clock.parse(last.ts))|\(last.id)".utf8).base64EncodedString()
        }
        if tool == "search", !items.isEmpty {
            response["nextCursor"] = Data("search:\(searchOffset + items.count)".utf8).base64EncodedString()
        }
        if tool == "get_conversation", let last = lastReturned {
            response["nextCursor"] = Data("\(try Clock.parse(last.ts))|\(last.id)".utf8).base64EncodedString()
        }
        return response
    }
    private func recallObservationPayload(eventID: String) -> [String: Any]? {
        do {
            guard let observation = try store.recallOCRObservation(eventID: eventID) else { return nil }
            return observation.jsonObject()
        } catch {
            // Metadata is optional. A corrupt or unavailable sidecar must not
            // make an otherwise permitted raw event disappear.
            return nil
        }
    }
    private static let timeDescription = "Resolve vague times such as Thursday around 1am into an explicit ISO 8601 range in the operator's local timezone before calling. Widen the range if nothing matches."
    public static var tools: [[String:Any]] { [
        ["name":"timeline","description":"Time ordered recall. Default 50 items, maximum 500. Text is capped at 2,000 characters; truncated=true means use get_events for full event text. Follow nextCursor for more. \(timeDescription)","inputSchema":["type":"object","properties":["start":["type":"string"],"end":["type":"string"],"apps":["type":"array","items":["type":"string"]],"limit":["type":"integer"],"cursor":["type":"string"]],"required":["start","end"]]],
        ["name":"search","description":"Full-text recall. Default 20 items, maximum 500. Text is capped at 2,000 characters; truncated=true means use get_events for full event text. Follow nextCursor for more. \(timeDescription)","inputSchema":["type":"object","properties":["query":["type":"string"],"start":["type":"string"],"end":["type":"string"],"apps":["type":"array","items":["type":"string"]],"limit":["type":"integer"],"cursor":["type":"string"]],"required":["query"]]],
        ["name":"get_events","description":"Drill down into raw masked event text by IDs. \(timeDescription)","inputSchema":["type":"object","properties":["ids":["type":"array","items":["type":"string"]]],"required":["ids"]]],
        ["name":"get_conversation","description":"Read imported conversation messages after finding one by search. Default 20 items, maximum 500. Text is capped at 2,000 characters; follow nextCursor for more. \(timeDescription)","inputSchema":["type":"object","properties":["id":["type":"string"],"limit":["type":"integer"],"cursor":["type":"string"]],"required":["id"]]]
    ] }
}
