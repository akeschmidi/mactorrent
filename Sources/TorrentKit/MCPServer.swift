import Foundation
import Network

/// Minimaler MCP-Server (Model Context Protocol, Transport „Streamable HTTP“) für KI-Clients wie Claude Code.
/// Lauscht nur auf 127.0.0.1, verlangt ein Bearer-Token und weist fremde Browser-Origins ab (DNS-Rebinding).
/// Kann initialize, ping, tools/list und tools/call. Antwortet immer mit JSON, ohne SSE-Stream (laut Spezifikation erlaubt).
@MainActor
public final class MCPServer {
    public struct Tool {
        public let name: String
        public let description: String
        /// JSON-Schema der Argumente.
        public let schema: [String: Any]
        /// Rückgabe: Text für das Modell. Werfen = Tool-Fehler (`isError`), das Modell sieht die Meldung.
        public let run: @MainActor ([String: Any]) async throws -> String

        public init(name: String, description: String, schema: [String: Any],
                    run: @escaping @MainActor ([String: Any]) async throws -> String) {
            self.name = name; self.description = description; self.schema = schema; self.run = run
        }
    }

    public struct ToolError: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    public let port: Int
    /// Einmal pro Start: nil = lauscht, sonst Fehler (z. B. Port belegt).
    public var onReady: ((Error?) -> Void)?
    private let token: String
    private let info: [String: Any]
    private let tools: [Tool]
    private var listener: NWListener?

    public init(port: Int, token: String, name: String, version: String, tools: [Tool]) {
        self.port = port
        self.token = token
        self.info = ["name": name, "version": version]
        self.tools = tools
    }

    /// Bewusst ohne `NetworkPolicy`: nur Loopback, darf nie an die VPN-Schnittstelle gebunden werden.
    public func start() {
        guard listener == nil, let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: p)
        params.acceptLocalOnly = true
        guard let l = try? NWListener(using: params) else { onReady?(POSIXError(.EADDRNOTAVAIL)); return }
        l.stateUpdateHandler = { [weak self] st in
            MainActor.assumeIsolated {
                switch st {
                case .ready: self?.onReady?(nil)
                case .failed(let e), .waiting(let e): self?.onReady?(e); self?.stop()
                default: break
                }
            }
        }
        l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
        // ponytail: alles auf der Main-Queue, die Tools brauchen ohnehin den MainActor. Nur lokale, kleine Anfragen.
        l.start(queue: .main)
        listener = l
    }

    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
    }

    // MARK: - HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { c.cancel() } // hängende Verbindungen
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { c.cancel(); return }
                let buf = buffer + (data ?? Data())
                if let req = HTTPRequest(buf) {
                    Task { await self.respond(c, req) }
                } else if done || error != nil || buf.count > 1 << 20 {
                    c.cancel()
                } else {
                    self.receive(c, buffer: buf)
                }
            }
        }
    }

    private func respond(_ c: NWConnection, _ r: HTTPRequest) async {
        let (status, body) = await handle(r)
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if !body.isEmpty { head += "Content-Type: application/json\r\n" }
        if status.hasPrefix("405") { head += "Allow: POST\r\n" }
        c.send(content: Data((head + "\r\n").utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    func handle(_ r: HTTPRequest) async -> (String, Data) {
        if let origin = r.headers["origin"], !Self.isLocal(origin) { return ("403 Forbidden", Data()) }
        guard !token.isEmpty, Self.same(r.headers["authorization"] ?? "", "Bearer " + token) else { return ("401 Unauthorized", Data()) }
        guard r.path.split(separator: "?").first == "/mcp" else { return ("404 Not Found", Data()) }
        // GET (SSE-Stream vom Server) und DELETE (Sitzung beenden) gibt es hier nicht.
        guard r.method == "POST" else { return ("405 Method Not Allowed", Data()) }
        guard let msg = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] else {
            return ("400 Bad Request", Self.json(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]))
        }
        // Ohne id: Notification (z. B. notifications/initialized) – nur bestätigen.
        guard let id = msg["id"] else { return ("202 Accepted", Data()) }
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            // ponytail: Version des Clients übernehmen. Wir nutzen nur Tools, die seit 2024-11-05 gleich sind.
            reply["result"] = ["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                               "capabilities": ["tools": [String: Any]()], "serverInfo": info]
        case "ping":
            reply["result"] = [String: Any]()
        case "tools/list":
            reply["result"] = ["tools": tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let tool = tools.first(where: { $0.name == name }) else {
                reply["error"] = ["code": -32602, "message": "Unknown tool: \(name)"]
                break
            }
            let text: String, failed: Bool
            do { text = try await tool.run(params["arguments"] as? [String: Any] ?? [:]); failed = false }
            catch { text = error.localizedDescription; failed = true }
            reply["result"] = ["content": [["type": "text", "text": text]], "isError": failed]
        default:
            reply["error"] = ["code": -32601, "message": "Method not found: \(method)"]
        }
        return ("200 OK", Self.json(reply))
    }

    private static func json(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private static func isLocal(_ origin: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(URL(string: origin)?.host ?? "")
    }

    /// Vergleich in konstanter Zeit (Token).
    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        return x.count == y.count && zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Eine HTTP/1.1-Anfrage. `init` liefert nil, solange Kopf oder Body (Content-Length) noch unvollständig sind.
struct HTTPRequest {
    let method: String
    let path: String
    /// Namen klein geschrieben.
    let headers: [String: String]
    let body: Data

    init?(_ raw: Data) {
        guard let end = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: raw[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ").map(String.init)
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = max(0, Int(headers["content-length"] ?? "") ?? 0)
        guard raw.distance(from: end.upperBound, to: raw.endIndex) >= length else { return nil }
        let start = end.upperBound
        method = first.first ?? ""
        path = first.count > 1 ? first[1] : ""
        self.headers = headers
        body = Data(raw[start ..< raw.index(start, offsetBy: length)])
    }
}
