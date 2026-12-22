import XCTest
@testable import TorrentKit

/// Spricht den MCP-Server so an wie ein Client (Streamable HTTP, JSON-Antworten).
@MainActor
final class MCPServerTests: XCTestCase {
    func testToolsOverHTTP() async throws {
        let port = Int.random(in: 40_000...50_000)
        let server = MCPServer(port: port, token: "secret", name: "Test", version: "1", tools: [
            MCPServer.Tool(name: "echo", description: "Echo", schema: ["type": "object"]) { args in
                guard let text = args["text"] as? String else { throw MCPServer.ToolError("text fehlt") }
                return "echo:\(text)"
            },
        ])
        let ready = expectation(description: "lauscht")
        server.onReady = { XCTAssertNil($0); ready.fulfill() }
        server.start()
        await fulfillment(of: [ready], timeout: 3)
        defer { server.stop() }

        func post(_ body: String, token: String = "secret", origin: String? = nil) async throws -> (Int, [String: Any]) {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let origin { r.setValue(origin, forHTTPHeaderField: "Origin") }
            r.httpBody = Data(body.utf8)
            let (data, resp) = try await URLSession.shared.data(for: r)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }
        func result(_ reply: [String: Any]) -> [String: Any] { reply["result"] as? [String: Any] ?? [:] }
        func text(_ reply: [String: Any]) -> String? {
            (result(reply)["content"] as? [[String: Any]])?.first?["text"] as? String
        }

        let (status, initialize) = try await post(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(result(initialize)["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result(initialize)["capabilities"] as? [String: Any])?["tools"])

        let notified = try await post(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertEqual(notified.0, 202)

        let (_, list) = try await post(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        XCTAssertEqual((result(list)["tools"] as? [[String: Any]])?.first?["name"] as? String, "echo")

        let (_, call) = try await post(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#)
        XCTAssertEqual(text(call), "echo:hi")
        XCTAssertEqual(result(call)["isError"] as? Bool, false)

        let (_, failed) = try await post(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo","arguments":{}}}"#)
        XCTAssertEqual(text(failed), "text fehlt")
        XCTAssertEqual(result(failed)["isError"] as? Bool, true)

        let (_, unknown) = try await post(#"{"jsonrpc":"2.0","id":5,"method":"nope"}"#)
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)

        let wrongToken = try await post("{}", token: "falsch")
        XCTAssertEqual(wrongToken.0, 401)
        let foreignOrigin = try await post("{}", origin: "http://evil.example")
        XCTAssertEqual(foreignOrigin.0, 403)
    }
}
