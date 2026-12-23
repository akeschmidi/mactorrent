import Foundation
import Network

/// Minimaler HTTP(S)-GET über Network.framework. Grund: URLSession sendet einen User-Agent mit App-Name
/// und macOS-Version und lässt sich nicht an eine Schnittstelle binden. Hier gibt es keine Zusatz-Header,
/// und `NetworkPolicy` (VPN-Schutz) gilt auch für Tracker und .torrent-Downloads.
public enum HTTPClient {
    public struct HTTPError: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    private static let maxBytes = 16 * 1024 * 1024

    public static func get(_ url: URL, timeout: TimeInterval = 20) async throws -> Data {
        var current = url
        for _ in 0..<5 {
            let (status, headers, body) = try await fetch(current, timeout: timeout)
            if [301, 302, 303, 307, 308].contains(status), let loc = headers["location"],
               let next = URL(string: loc, relativeTo: current)?.absoluteURL {
                // Weder von https auf http zurückfallen (Inhalt austauschbar) noch ins lokale Netz umleiten lassen.
                if current.scheme?.lowercased() == "https", next.scheme?.lowercased() != "https" {
                    throw HTTPError(message: String(localized: "Weiterleitung von https auf http abgelehnt", bundle: .main))
                }
                if !NetworkPolicy.shared.allowLocalTrackers, NetworkPolicy.isLocalHost(next.host), !NetworkPolicy.isLocalHost(current.host) {
                    throw HTTPError(message: String(localized: "Weiterleitung ins lokale Netz abgelehnt", bundle: .main))
                }
                current = next
                continue
            }
            guard status == 200 else { throw HTTPError(message: "HTTP \(status)") }
            return body
        }
        throw HTTPError(message: String(localized: "Zu viele Weiterleitungen", bundle: .main))
    }

    /// Einmalige Anfrage ohne Weiterleitungen, auch mit Fehlerstatus und Antworttext (für UPnP/SOAP).
    public static func request(_ url: URL, method: String, headers: [String: String] = [:], body: Data? = nil,
                               timeout: TimeInterval = 10) async throws -> (status: Int, body: Data) {
        let r = try await fetch(url, timeout: timeout, method: method, headers: headers, body: body)
        return (r.0, r.2)
    }

    private static func fetch(_ url: URL, timeout: TimeInterval, method: String = "GET",
                              headers: [String: String] = [:], body: Data? = nil) async throws -> (Int, [String: String], Data) {
        guard let host = url.host, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw URLError(.badURL)
        }
        let policy = NetworkPolicy.shared
        let tls = scheme == "https"
        guard let portNum = UInt16(exactly: url.port ?? (tls ? 443 : 80)), portNum > 0,
              let port = NWEndpoint.Port(rawValue: portNum) else { throw URLError(.badURL) }
        let conn = NWConnection(host: .init(host), port: port,
                                using: try policy.parameters(tls ? NWParameters(tls: .init()) : .tcp))
        defer { conn.cancel() }

        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        var target = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        if let q = comps.percentEncodedQuery { target += "?" + q }
        let hostHeader = url.port.map { "\(host):\($0)" } ?? host
        // GET über HTTP/1.0: keine Chunked-Antwort, Server schließt am Ende. Kein User-Agent.
        var head = "\(method) \(target) HTTP/\(body == nil ? "1.0" : "1.1")\r\nHost: \(hostHeader)\r\nConnection: close\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        if let body { head += "Content-Length: \(body.count)\r\n" }
        var request = Data((head + "\r\n").utf8)
        if let body { request.append(body) }

        let payload = request
        let raw: Data = try await withCheckedThrowingContinuation { cont in
            let box = Box(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { err in if let err { box.fail(err) } })
                    receive(conn, box)
                case .failed(let e): box.end(e)
                case .waiting(let e): box.fail(e) // z. B. Schnittstelle weg: nicht ewig warten
                default: break
                }
            }
            let queue = DispatchQueue(label: "HTTPClient") // seriell: Status und Empfang teilen sich box.data
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { box.fail(URLError(.timedOut)) }
        }
        return try parse(raw)
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var cont: CheckedContinuation<Data, Error>?
        var data = Data()
        init(_ c: CheckedContinuation<Data, Error>) { cont = c }
        func fail(_ e: Error) { finish { $0.resume(throwing: e) } }
        /// Reset statt sauberem Ende: eine nachweislich vollständige Antwort trotzdem annehmen.
        /// Der Abbruch kommt mal über den Empfang, mal zuerst über den Verbindungsstatus.
        func end(_ e: Error) { if HTTPClient.isCompleteResponse(data) { done() } else { fail(e) } }
        func done() { let d = data; finish { $0.resume(returning: d) } }
        private func finish(_ f: (CheckedContinuation<Data, Error>) -> Void) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            if let c { f(c) }
        }
    }

    private static func receive(_ conn: NWConnection, _ box: Box) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            if let data { box.data.append(data) }
            if box.data.count > maxBytes { box.fail(HTTPError(message: String(localized: "Antwort zu groß", bundle: .main))); return }
            if let error { box.end(error); return }
            if isComplete { box.done(); return }
            receive(conn, box)
        }
    }

    private static func isCompleteResponse(_ raw: Data) -> Bool {
        guard let (_, headers, body) = try? parse(raw) else { return false }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true { return true } // dechunk hat das Ende geprüft
        return headers["content-length"].flatMap { Int($0) } == body.count
    }

    private static func parse(_ raw: Data) throws -> (Int, [String: String], Data) {
        guard let split = raw.range(of: Data("\r\n\r\n".utf8)) else { throw HTTPError(message: String(localized: "Ungültige Antwort", bundle: .main)) }
        let head = String(decoding: raw[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = head[0].split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { throw HTTPError(message: String(localized: "Ungültige Antwort", bundle: .main)) }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        var body = Data(raw[split.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true { body = try dechunk(body) }
        return (status, headers, body)
    }

    private static func dechunk(_ data: Data) throws -> Data {
        let crlf = Data([13, 10])
        var cursor = data.startIndex
        var out = Data()
        while let line = data.range(of: crlf, in: cursor..<data.endIndex) {
            let digits = data[cursor..<line.lowerBound].prefix { $0 != 59 }
            guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let size = Int(String(decoding: digits, as: UTF8.self), radix: 16) else { break }
            let start = line.upperBound
            if size == 0 {
                // Trailer-Zeilen enden wie der normale HTTP-Kopf mit einer Leerzeile.
                var trailer = start
                while let end = data.range(of: crlf, in: trailer..<data.endIndex) {
                    if end.lowerBound == trailer { return out }
                    trailer = end.upperBound
                }
                break
            }
            guard size <= data.endIndex - start - 2 else { break }
            let end = start + size
            guard data[end] == 13, data[end + 1] == 10 else { break }
            out.append(data[start..<end])
            cursor = end + 2
        }
        throw URLError(.cannotParseResponse)
    }
}
