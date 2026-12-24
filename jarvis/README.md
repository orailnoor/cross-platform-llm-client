# JARVIS – Arbeitsbereich im Projektordner

Dieser Ordner enthält alle JARVIS-Artefakte, die von deinem Laptop aus versioniert werden:

| Pfad | Inhalt |
|---|---|
| `core/` | JARVIS-Core (FastAPI): Chat-Proxy, Memory, Scheduler, Skills, Worker, Geräte |
| `web/` | Mobile PWA (React + TypeScript + Vite + Tailwind) |
| `mcp/` | MCP-Server mit 10 JARVIS-Tools für Hermes |
| `scripts/` | Backup-/Restore-Skript |
| `deploy/` | systemd-Units, nginx/TLS, Env-Vorlagen, Docker-Compose, Altkonfig-Backup |
| `docs/JARVIS.md` | **Vollständige Dokumentation** (Architektur, Betrieb, Fehlerbehebung) |

Produktivsystem: Proxmox AI-LXC `llm` (CT 102), `192.168.1.93`.

Schnellstart Web:
```bash
cd web && npm install && npm run build   # Build nach /opt/jarvis/web/dist kopieren
```

Secrets liegen **nie** in diesem Ordner, sondern nur unter `/opt/jarvis/secrets` (chmod 600) auf dem Server.


## Sichere Standardkonfiguration und Tests

- Setze `JARVIS_WEB_PASSWORD` in der Server-Env auf ein eigenes Passwort und
  verwende die HTTPS-PWA. Ohne gültiges Passwort antworten geschützte APIs
  mit 503, statt Geräte, Chat-Verläufe und Shell-Aufgaben freizugeben.
- Der Core bleibt auf `127.0.0.1:7000`; externe Zugriffe laufen über nginx.
  Nur für lokale HTTP-Entwicklung: `JARVIS_COOKIE_SECURE=0`.
- Modellgenerierte Geräteaktionen, Push und neue Agentenaufgaben sind
  standardmäßig deaktiviert. Wenn gewollt, explizit
  `JARVIS_AGENT_ACTIONS=1` setzen. Manuelle Web/API-Aktionen und bestehende
  Aufgaben bleiben verfügbar. Shell-Aufgaben dürfen nicht vom Chat-Modell
  angelegt werden. MCP richtet sich weiterhin nach der Berechtigung des
  aufrufenden Hermes-Prozesses.
- Der MCP-Server nutzt das offizielle `mcp.server.fastmcp.FastMCP`.
- Die lokale LiteLLM-Route bleibt immer vorhanden; konfigurierte Provider
  erhalten echte Fallback-Ketten. Cloud-Modelle/IDs und Free-Tier-Limits
  des jeweiligen Anbieters prüfen. Hinterlegte API-Keys können je nach
  Kontotarif Kosten verursachen; keine Cloud-Keys für rein lokalen Betrieb.
- Beim T3-Sync zuerst das neue Skript auf dem Laptop und auf dem LXC
  aktualisieren. Es redigiert bekannte Secret-Muster vor dem Transfer,
  aktualisiert Memories nach Thread-ID und verwendet private temporäre
  Ordner. Das ist keine Garantie für beliebige Zugangsdaten: vor dem
  Export sensible Projekte ausschließen, frühere Exporte/-Memories auf
  Klartextdaten prüfen und gegebenenfalls betroffene Schlüssel rotieren.
  Für einen begrenzten Export unterstützt `import_t3_chats.py --project ID`.
  Alte Markdown-Dateien mit dem bisherigen Namensschema werden nicht
  automatisch gelöscht.
- Zeitpläne haben genau fünf Felder; Wochentage in APScheduler-Konvention
  (Mo=0, So=6) oder Namen wie `mon`, `sun`.

Tests ohne Live-Geräte, Cloud-Keys oder SSH:
```bash
python -m pip install -r jarvis/core/requirements.txt pyyaml
python -m unittest discover -s jarvis/tests -v
```
