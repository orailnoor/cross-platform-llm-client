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
