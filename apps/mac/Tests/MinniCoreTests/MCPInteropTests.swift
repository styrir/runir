import Foundation
import XCTest
@testable import MinniCore

final class MCPInteropTests: XCTestCase {
    private func fixture() throws -> (MCPHandler, String) {
        let directory = try temporary(self)
        let store = try EventStore(directory:directory)
        let registry = try ConsumerRegistry(directory:directory)
        let (_, token) = try registry.add(client:"codex",provider:"openai",tiers:["summaries","raw"],local:false,termsNote:"Synthetic terms reviewed",reviewBy:Clock.iso(Clock.milliseconds()+86_400_000))
        return (MCPHandler(store:store,registry:registry,config:MinniConfig()),token)
    }

    private func post(_ handler: MCPHandler, _ token: String, _ message: Any) throws -> HTTPReply {
        handler.handle(path:"/mcp",method:"POST",headers:[
            "content-type":"application/json",
            "accept":"application/json, text/event-stream",
            "mcp-protocol-version":"2025-06-18",
            "authorization":"Bearer \(token)"
        ],body:try JSONSerialization.data(withJSONObject:message),peer:"127.0.0.1")
    }

    private func object(_ reply: HTTPReply) throws -> [String:Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with:reply.body) as? [String:Any])
    }

    func testInitializedNotificationHasAcceptedEmptyReply() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","method":"notifications/initialized"])
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
        let unknown = try post(handler,token,["jsonrpc":"2.0","method":"notifications/unknown"])
        XCTAssertEqual(unknown.status,202)
        XCTAssertTrue(unknown.body.isEmpty)
    }

    func testClientResponseHasAcceptedEmptyReply() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","id":9,"result":[:]])
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testInitializeEchoesSupportedVersions() throws {
        let (handler,token) = try fixture()
        for version in ["2025-06-18","2025-03-26"] {
            let reply = try post(handler,token,["jsonrpc":"2.0","id":"init","method":"initialize","params":["protocolVersion":version]])
            XCTAssertEqual(reply.status,200)
            let result = try XCTUnwrap(object(reply)["result"] as? [String:Any])
            XCTAssertEqual(result["protocolVersion"] as? String,version)
            XCTAssertNotNil((result["capabilities"] as? [String:Any])?["tools"])
            XCTAssertEqual((result["serverInfo"] as? [String:Any])?["name"] as? String,"minni")
        }
    }

    func testInitializeUnsupportedVersionReturnsLatest() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","id":1,"method":"initialize","params":["protocolVersion":"2099-01-01"]])
        let result = try XCTUnwrap(object(reply)["result"] as? [String:Any])
        XCTAssertEqual(result["protocolVersion"] as? String,"2025-06-18")
    }

    func testGetWithoutContentLengthReturnsMethodNotAllowed() throws {
        let (handler,_) = try fixture()
        let server = MCPHTTPServer(handler:handler)
        let reply = try XCTUnwrap(server.parse(Data("GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n".utf8),peer:"127.0.0.1"))
        XCTAssertEqual(reply.status,405)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testWirePostNotificationReturnsAcceptedEmptyBody() throws {
        let (handler,token) = try fixture()
        let server = MCPHTTPServer(handler:handler)
        let body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
        let request = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nMCP-Protocol-Version: 2025-06-18\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let reply = try XCTUnwrap(server.parse(Data(request.utf8),peer:"127.0.0.1"))
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testUnknownRequestMethodKeepsId() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","id":"missing","method":"does/not/exist"])
        XCTAssertEqual(reply.status,200)
        let message = try object(reply)
        XCTAssertEqual(message["id"] as? String,"missing")
        XCTAssertEqual((message["error"] as? [String:Any])?["code"] as? Int,-32601)
    }

    func testBatchProcessesRequestsAndIgnoresNotifications() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,[
            ["jsonrpc":"2.0","method":"notifications/initialized"],
            ["jsonrpc":"2.0","id":3,"method":"ping"]
        ])
        XCTAssertEqual(reply.status,200)
        let messages = try XCTUnwrap(JSONSerialization.jsonObject(with:reply.body) as? [[String:Any]])
        XCTAssertEqual(messages.count,1)
        XCTAssertEqual(messages[0]["id"] as? Int,3)
        XCTAssertNotNil(messages[0]["result"])
        let notifications = try post(handler,token,[["jsonrpc":"2.0","method":"notifications/initialized"]])
        XCTAssertEqual(notifications.status,202)
        XCTAssertTrue(notifications.body.isEmpty)
        let empty = try post(handler,token,[Any]())
        XCTAssertEqual(empty.status,400)
        XCTAssertEqual((try object(empty)["error"] as? [String:Any])?["code"] as? Int,-32600)
    }
}
