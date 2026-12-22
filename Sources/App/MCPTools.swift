import Foundation
import TorrentKit

/// MCP-Schnittstelle (Issue #4): ein KI-Client (z. B. Claude Code) steuert die App über `http://127.0.0.1:<Port>/mcp`.
/// Die Tools rufen dieselben Funktionen wie die Oberfläche auf; Fehler erscheinen wie gewohnt auch im Fenster.
extension AppModel {
    /// Startet oder stoppt den Server passend zu den Einstellungen. Port oder Token geändert → neu starten.
    func applyMCP() {
        let d = UserDefaults.standard
        let port = d.integer(forKey: Pref.mcpPort), token = d.string(forKey: Pref.mcpToken) ?? ""
        let key = d.bool(forKey: Pref.mcpEnabled) ? "\(port)|\(token)" : ""
        guard key != mcpKey else { return }
        mcpKey = key
        mcpServer?.stop()
        mcpServer = nil
        guard !key.isEmpty else { mcpStatus = String(localized: "Aus"); return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let server = MCPServer(port: port, token: token, name: "MacTorrent", version: version, tools: mcpTools)
        server.onReady = { [weak self] error in
            self?.mcpStatus = error.map { String(localized: "Port \(String(port)) nicht verfügbar: \($0.localizedDescription)") }
                ?? String(localized: "Läuft auf http://127.0.0.1:\(String(port))/mcp")
        }
        mcpStatus = String(localized: "Startet…")
        mcpServer = server
        server.start()
    }

    private var mcpTools: [MCPServer.Tool] {
        [
            MCPServer.Tool(
                name: "list_torrents",
                description: "List all torrents in MacTorrent with id (info hash), state, progress (0–1), sizes in bytes, rates in bytes/s, peers and folder. Also lists magnet links still fetching metadata and the total rates.",
                schema: ["type": "object", "properties": [String: Any]()]
            ) { [unowned self] _ in self.mcpList() },
            MCPServer.Tool(
                name: "add_torrents",
                description: "Add torrents and start them in the default download folder. Accepts magnet links, http(s) URLs of .torrent files and local .torrent file paths, one per line. Magnet links first fetch metadata (see pending_magnets in list_torrents).",
                schema: ["type": "object", "required": ["links"],
                         "properties": ["links": ["type": "string", "description": "Magnet links, URLs or file paths, one per line"]]]
            ) { [unowned self] args in try self.mcpAdd(args) },
            MCPServer.Tool(
                name: "control_torrents",
                description: "Start, pause, recheck or remove torrents by id (from list_torrents). remove takes them out of the list; with delete_files=true the downloaded files are moved to the Trash.",
                schema: ["type": "object", "required": ["ids", "action"],
                         "properties": [
                            "ids": ["type": "array", "items": ["type": "string"], "description": "Torrent ids (info hashes)"],
                            "action": ["type": "string", "enum": ["start", "pause", "recheck", "remove"]],
                            "delete_files": ["type": "boolean", "description": "Only for remove: move downloaded files to the Trash"],
                         ]]
            ) { [unowned self] args in try self.mcpControl(args) },
        ]
    }

    private func mcpList() -> String {
        let torrents: [[String: Any]] = items.map { item in
            let e = item.engine, p = e.progress
            let size = p.wantedBytes > 0 ? p.wantedBytes : item.torrent.totalSize
            var t: [String: Any] = [
                "id": item.torrent.infoHashHex, "name": item.name, "state": mcpState(e),
                "progress": (p.fraction * 1000).rounded() / 1000, "size_bytes": size, "done_bytes": p.verifiedBytes,
                "uploaded_bytes": p.uploadedBytes, "download_rate": p.downSpeed, "upload_rate": p.upSpeed,
                "peers": p.peers, "folder": item.rootURL.path,
            ]
            if let eta = p.eta(totalSize: item.torrent.totalSize) { t["eta_seconds"] = Int(eta) }
            return t
        }
        let waiting = pending.map { ["name": $0.title, "state": $0.error.map { "failed: \($0)" } ?? "fetching metadata"] }
        let all: [String: Any] = ["torrents": torrents, "pending_magnets": waiting, "download_rate": totalDown, "upload_rate": totalUp]
        return (try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private func mcpState(_ e: TorrentEngine) -> String {
        switch e.state {
        case .done: return e.isRunning ? "seeding" : "completed"
        case .failed(let message): return "failed: \(message)"
        default: return e.isRunning ? "\(e.state)" : "paused"
        }
    }

    private func mcpAdd(_ args: [String: Any]) throws -> String {
        guard let links = args["links"] as? String, !links.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPServer.ToolError("links is required")
        }
        let errors = reports { addInput(text: links) }
        guard errors.isEmpty else { throw MCPServer.ToolError(errors) }
        return "Added. Check list_torrents for progress."
    }

    private func mcpControl(_ args: [String: Any]) throws -> String {
        let ids = (args["ids"] as? [String] ?? []).map { $0.lowercased() }
        let action = args["action"] as? String ?? ""
        guard ["start", "pause", "recheck", "remove"].contains(action) else { throw MCPServer.ToolError("Unknown action: \(action)") }
        let list = items.filter { ids.contains($0.torrent.infoHashHex) }
        let unknown = ids.filter { id in !list.contains { $0.torrent.infoHashHex == id } }
        guard !ids.isEmpty, unknown.isEmpty else {
            throw MCPServer.ToolError("Unknown ids: \(unknown.joined(separator: ", ")). Use list_torrents.")
        }
        let errors = reports {
            switch action {
            case "start": list.forEach { start($0) }
            case "pause": list.forEach { stop($0) }
            case "recheck": list.forEach { recheck($0) }
            default: remove(list, deleteFiles: args["delete_files"] as? Bool ?? false)
            }
        }
        guard errors.isEmpty else { throw MCPServer.ToolError(errors) }
        return "\(action): " + list.map(\.name).joined(separator: ", ")
    }

    /// Was `body` per `report` meldet (steht zusätzlich wie gewohnt im Fenster).
    private func reports(during body: () -> Void) -> String {
        let before = errorMessage?.count ?? 0
        body()
        guard let now = errorMessage, now.count > before else { return "" }
        return String(now.dropFirst(before)).trimmingCharacters(in: .newlines)
    }
}
