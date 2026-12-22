# MacTorrent

BitTorrent-Client für macOS auf Basis von Swift und SwiftUI — eine Nachbildung der Kern-Funktionen von qBittorrent (Referenz-Analyse via REA/Ghidra).

## Features
- **bencode-Codec** (`BB.swift`): Encoder/Decoder für Torrent-Metadaten
- **Torrent-Parser**: `.torrent`-Dateien, SHA-1-InfoHash, Single- & Multi-File
- **Piece-Verifikation**: SHA-1-Hashing mit CryptoKit (`Insecure.SHA1`)
- **Peer-Protocol**: BitTorrent-Handshake, have/interested/request/piece, Bitfield
- **Tracker-Client**:announce-Roundtrips per HTTP
- **SwiftUI-GUI**: Downloads-Liste mit Fortschritt, Start/Stop/Recheck, Drag&Drop-Import, Persistenz via `manifest.json`

## KI-Steuerung (MCP)
MacTorrent bietet einen lokalen [MCP](https://modelcontextprotocol.io)-Server (Transport „Streamable HTTP“), über den ein KI-Client die App steuert.

1. Einstellungen → **KI-Steuerung** → „KI-Clients die Steuerung erlauben“.
2. „Befehl für Claude Code kopieren“ und im Terminal ausführen:
   ```bash
   claude mcp add --transport http mactorrent http://127.0.0.1:47820/mcp --header "Authorization: Bearer <Token>"
   ```
   Clients ohne HTTP-Transport (z. B. Claude Desktop) über `npx mcp-remote http://127.0.0.1:47820/mcp --header "Authorization: Bearer <Token>"`.

| Tool | Funktion |
|---|---|
| `list_torrents` | Alle Torrents mit ID (Info-Hash), Zustand, Fortschritt, Raten, Peers, Ordner; offene Magnet-Links |
| `add_torrents` | Magnet-Links, `.torrent`-URLs oder Dateipfade (je Zeile) hinzufügen und starten |
| `control_torrents` | `start`, `pause`, `recheck`, `remove` (optional Dateien in den Papierkorb) für eine Liste von IDs |

Sicherheit: nur `127.0.0.1`, Bearer-Token Pflicht, fremde `Origin`-Header werden abgewiesen. Standardmäßig aus.

## Architektur
| Target | Beschreibung |
|---|---|
| `TorrentKit` | Eigenständige Framework-Library: Codec, Parser, Engine, Netzwerk |
| `MacTorrent` | macOS-App (SwiftUI, AppKit-Brücke für Panels/Alerts) |

## Build
```bash
brew install xcodegen
xcodegen generate
xcodebuild -project MacTorrent.xcodeproj -scheme MacTorrent -configuration Release build
```

Anforderungen: macOS 14+, Xcode 27 (Swift 5.9). Code-Signing: ad-hoc.

## Projekt-Layout
```
Sources/
  TorrentKit/   BB.swift, TorrentInfo.swift, TorrentParser.swift,
                PieceStore.swift, TorrentEngine.swift,
                PeerConnection.swift, PeerMessage.swift, TrackerClient.swift
  TorrentKit/   … MCPServer.swift (MCP über HTTP, nur Loopback)
  App/          MacTorrentApp.swift, AppModel.swift, MCPTools.swift,
                DownloadsView.swift, TorrentRowView.swift
Resources/      Info.plist
project.yml     xcodegen-Spec (2 Targets)
```
