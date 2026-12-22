# JARVIS – Autonomes KI-System auf Proxmox

Stand: 15.12.2026 · AI-LXC `llm` (CT 102) auf Proxmox VE 9.2 · 192.168.1.93

JARVIS besteht aus vier Schichten:

1. **Modellversorgung** – die eigene KI-Anwendung (PrivateLM/Flint: llama.cpp + Flint-Failover-Router) und optional Cloud-Anbieter.
2. **Routing** – LiteLLM als einheitlicher OpenAI-kompatibler Endpunkt mit Fallbacks.
3. **Agent** – Hermes Agent (Nous Research) als Gehirn, mit Memory, Skills, MCP und Scheduler.
4. **Bedienung** – JARVIS-Core-API + mobile PWA (`jarvis.web`), die auf dem Pixel 8 Pro installiert ist.

```
                       ┌───────────────────────────── Pixel 8 Pro ─────────────────────────────┐
                       │  PWA (Chrome, installiert)  https://192.168.1.93                       │
                       └───────────────────────────────────┬───────────────────────────────────┘
                                                           │ HTTPS (nginx :443, eigene CA)
 ┌──────────────────────────────── LXC 102 „llm" 192.168.1.93 ────────────────────────────────────┐
 │  jarvis-core :7000  ── Chat-Proxy, Memory, Tasks/Scheduler, Skills, Worker, Geräte             │
 │        │                                                                            │        │
 │        ├── LiteLLM :4000 (127.0.0.1) ── Routing & Fallbacks ──┬─► Cloud (Gemini/OpenRouter/NIM) │
 │        │                                                      └─► Flint-Router :8090           │
 │        │                                                             └─► llama-server :8081   │
 │        ├── Hermes Agent (/home/jarvis/.hermes) ── MCP ──► jarvis_mcp.py (10 Tools)             │
 │        └── APScheduler (Cron: Systemcheck, Worker-Check, Backup 03:30)                         │
 └───────────────────────────────────────────────────────────────────────────────────────────────┘
        │ SSH                                 │ SSH                      │ SSH
   Worker-Rechner                       QNAP 192.168.1.60        Synology 192.168.1.9
   Ryzen 192.168.1.59 (off)              Backup_JARVIS            Backup_JARVIS
   Laptop 192.168.1.109                  (RAID 5)                 (RAID 1)
```

---

## 1. Netzwerkübersicht

| Gerät | Adresse | Zugang |
|---|---|---|
| Proxmox-Host (i5-Mini-PC) | 192.168.1.150 | `ssh pve` (root, Key) – **auch vom JARVIS-LXC aus** |
| AI-LXC „llm" (JARVIS) | 192.168.1.93 | `ssh pve` → `pct exec 102` |
| Worker Ryzen-PC | 192.168.1.59 | `ssh jonaspc` (derzeit aus) |
| Worker Laptop „omarchy" | 192.168.1.109 | `ssh omarchy` |
| QNAP NAS | 192.168.1.60 | `ssh qnap` (admin) |
| Synology NAS | 192.168.1.9 | `ssh synology` (jonas) |
| Pixel 8 Pro | ADB 192.168.1.180:5555 | `adb` vom Laptop **und vom JARVIS-LXC** (autorisiert) |

### Zugriffsmatrix des JARVIS-Agenten

| Ziel | Zugriff | Stand |
|---|---|---|
| Proxmox-Host (root) | SSH-Key `jarvis@llm` | ✅ eingerichtet, getestet |
| LXC 102 (eigener Host) | lokal | ✅ |
| Laptop omarchy | SSH-Key | ✅ getestet |
| QNAP NAS | SSH-Key (admin) | ✅ getestet |
| Synology NAS | SSH-Key (jonas) | ✅ getestet |
| Ryzen-PC | SSH-Key geplant | ⏳ Rechner aus; Key wird bei Inbetriebnahme hinterlegt |
| Pixel 8 Pro | ADB (vom LXC) | ✅ autorisiert (ADB-Key des Laptops übernommen), getestet |
| Alle Proxmox-Gäste | über root-SSH auf dem Host (`pct`/`qm`) | ✅ abgeleitet |

Offene Ports im LXC: `22` (SSH), `443`/`80` (JARVIS-Web, nur LAN), `8443` (Hermes-Webinterface, nur LAN), `9120` (Hermes-Gateway, nur lokal), `8081` (llama-server), `8090` (Flint-Router), `8088` (Flint-Chat), `50052–50055` (PrivateLM/RPC), `4000` und `7000` nur lokal (UFW).

## 2. Dienste im LXC 102

| Dienst | Datei | Zweck |
|---|---|---|
| `llama-local.service` | bestehend | llama.cpp Vulkan-Server, 27B Q1 @ 32k, Port 8081 |
| `flint-router.service` | bestehend | Failover-Router über 3 Flint-Knoten, Port 8090 |
| `privatelm-headless.service` | bestehend | PrivateLM headless (LAN-Modellfreigabe) |
| `rpc-worker.service` | bestehend | llama.cpp RPC-Worker (Cluster) |
| `flint-chat.service` | bestehend | Flint-Chat-Weboberfläche, Port 8088 |
| **`jarvis-litellm.service`** | neu | LiteLLM-Router, 127.0.0.1:4000 |
| **`jarvis-core.service`** | neu | JARVIS-API + PWA-Backend, 0.0.0.0:7000 |
| **`hermes-gateway`** (systemd user unit, jarvis) | neu | Hermes-Gateway + originales Webinterface, 0.0.0.0:9120 (Linger aktiv, überlebt Reboots) |
| `nginx` | neu konfiguriert | TLS-Terminierung 443 → 7000 |

Logs: `journalctl -u jarvis-core -f`, `journalctl -u jarvis-litellm -f`, `/opt/jarvis/logs/`.

## 3. Eigene KI-Anwendung als lokale Modellversorgung

Die Anwendung im Projektordner (`free_localai`, Flutter/Dart, Marke PrivateLM/Flint) läuft bereits im LXC:

- `llama-server` (llama.cpp) auf **8081**, Modell `Bonsai-27B-Q1_0.gguf`, OpenAI-kompatibel (`/v1/models`, `/v1/chat/completions`, `/health`).
- `flint_router.dart` auf **8090** – Failover über drei Knoten (`127.0.0.1:8081`, `192.168.1.59:8081`, `192.168.1.109:8081`), Self-Healing, keine eigene Modellverwaltung.
- `flint_server.dart` im Projekt ist der Standalone-Server der App (gleiche API-Form); er wird im LXC über den bestehenden llama-Server abgedeckt.

**Integration:** LiteLLM spricht `http://127.0.0.1:8090/v1` als lokalen Anbieter an (`local-flint`, `jarvis-local`). Es wurden keine Änderungen an der bestehenden Anwendung vorgenommen. Ollama und LM Studio sind nicht installiert und werden nicht verwendet.

### Qwen-4-35B-A3B (geplant, derzeit nicht gehostet)

- Auf dem Laptop liegt das gemergte Modell als HF-Safetensors: `~/qwen4-merge/merged` (106 GB, 33 Shards) – **kein GGUF**.
- Der Projekt-Pipeline-Skript `tool/qwen4_pipeline.sh` konvertiert nach GGUF und quantisiert (Q4_K_M + IQ2_XXS). Dafür ist der **Ryzen-PC (64 GB RAM)** vorgesehen – der ist derzeit ausgeschaltet.
- Im LXC ist kein Platz/RAM für ein 35B-Modell (12 GB, davon ~8 GB durch das 27B-Modell belegt); der Laptop (16 GB) reicht für die Konvertierung nicht.
- Sobald der Ryzen-PC läuft: Pipeline per SSH starten, GGUF nach dem Build als zweiten `llama-server` (eigener Port) hosten und als `qwen4-local` in LiteLLM eintragen. Der JARVIS-Agent kann dann über Hermes/`worker_exec` selbst an dem Framework weiterarbeiten (Schreibzugriff auf das Projekt über SSH zum Laptop).

## 4. LiteLLM (Routing, Fallbacks, Verbrauch)

- Konfiguration wird bei jedem Start aus den Secrets erzeugt: `/opt/jarvis/litellm/render_config.py` → `config.yaml`.
- Master-Key: `/opt/jarvis/secrets/jarvis.env` (chmod 600), Master-Key nie im Git/Log.
- Modell-Aliase (Stand 15.12.2026, aktive Anbieter: Gemini, OpenRouter, NVIDIA NIM, Groq, Mistral):
  - `jarvis-local` – eigene Anwendung (lokal)
  - `jarvis-fast` – Gemini 3.5 Flash Lite → Groq gpt-oss-120b → OpenRouter → NVIDIA NIM, Fallback lokal
  - `jarvis-main` – Gemini 3.5 Flash → OpenRouter → NVIDIA NIM → Groq, Fallback `jarvis-fast`/lokal
  - `jarvis-smart` – OpenRouter Nemotron-3-Ultra-550B (:free) → NVIDIA NIM → Gemini, Fallback `jarvis-main`/lokal
  - Weitere Einzel-Aliase: `gemini-flash`, `gemini-pro`, `groq-fast`, `nvidia-nim` (u. a. **Qwen-4-35B-A3B**), `openrouter-auto`, `mistral` (Key vorhanden, aber ohne Chat-Guthaben).
- Modellnamen ändern sich bei den Anbietern häufig – aktuelle IDs mit der jeweiligen `/v1/models`-Liste prüfen und in `providers.env` eintragen.
- Auswahl der Komplexität erfolgt im JARVIS-Core (`pick_model`): kurze Anfragen → `jarvis-fast`, lange/komplexe → `jarvis-smart`, sonst `jarvis-main`.
- Retry/Backoff/Cooldown: `num_retries: 2`, `retry_after: 2`, `allowed_fails: 2`, `cooldown_time: 30`.
- **Failover getestet:** Anfrage an absichtlich kaputtes Modell wurde automatisch auf das Fallback-Backend umgeleitet (`FALLBACK-ERFOLGREICH`).
- Verbrauch wird im Core pro Anfrage in `usage` (SQLite) protokolliert und im Dashboard angezeigt.

### Cloud-Keys hinzufügen

**Empfohlener Weg:** `jarvis/.secrets/providers.local.env` ausfüllen (Felder für Gemini, OpenRouter, NVIDIA, Groq, Mistral, Hugging Face, Together, Cerebras), dann:

```bash
bash jarvis/scripts/apply-providers.sh
```

Das Skript merged die Keys in `/opt/jarvis/secrets/providers.env` (600), startet LiteLLM neu und gibt keine Key-Werte aus. Alternativ Keys direkt per Secret-Funktion von T3 Code oder auf dem Server eintragen:

```bash
# /opt/jarvis/secrets/providers.env
GEMINI_API_KEY=...
OPENROUTER_API_KEY=...
NVIDIA_API_KEY=...
GROQ_API_KEY=...
# optional Modellnamen anpassen (siehe providers.env.example)
```

Danach `systemctl restart jarvis-litellm`. Verfügbare Modellnamen mit
`curl -s http://127.0.0.1:4000/v1/models -H "Authorization: Bearer $KEY"` prüfen.
Es werden ausschließlich reguläre Free-Tier-Kontingente genutzt – keine Account-Rotation.

## 5. Hermes Agent

- Installation: `/home/jarvis/.hermes` (offizieller Installer, Benutzer `jarvis`), Version v1.0.4.
- Provider: `custom` → `http://127.0.0.1:4000/v1`, Modell `jarvis-main`, Key in `model.api_key` (via `.env` `HERMES_MODEL_API_KEY`).
- Persona: `/home/jarvis/.hermes/SOUL.md` (JARVIS, Deutsch, vorsichtig bei riskanten Aktionen).
- MCP: Server `jarvis` mit 10 Tools (`hermes mcp list`, `hermes mcp test jarvis`).
- Einmal-Prompt (headless, vom Scheduler genutzt): `hermes -z "<Prompt>" --in /opt/jarvis/workspace`.
- Gateway (Telegram & Co.) ist bewusst **nicht** installiert – keine Messaging-Plattform konfiguriert (`hermes gateway install` jederzeit möglich).

**Wichtig:** Mit dem lokalen 27B-Q1-Modell ist Hermes wegen der großen System-Prompts praktisch unbrauchbar langsam (~2,6 Tok/s). Hermes ist für Cloud-Modelle gedacht; sobald ein Gemini-/OpenRouter-Key gesetzt ist, läuft es normal.

## 6. Memory, Scheduler, Skills, Selbstverbesserung

- **Memory:** SQLite `memories` + FTS5 (`/opt/jarvis/data/jarvis.db`). Wird bei jedem Chat als Kontext injiziert. CRUD über API/Webinterface/MCP. Gut für Fakten, Projekte, Präferenzen, Infrastruktur, Ziele. In Hermes' eigene Memory/Trajectory-Verwaltung integriert.
- **Scheduler/Task-Queue:** APScheduler im Core. Tasks (`agent`, `shell`, `check`) mit Cron, sofortigem Lauf, Pause, Historie. Unterbrochene Runs werden beim Start als `interrupted` markiert; wiederkehrende Tasks laufen beim nächsten Zeitpunkt weiter (Wiederaufnahme).
- **Regelmäßige Aufgaben:** Systemcheck (5 min), Worker-Check (10 min), Backup (täglich 03:30).
- **Skills:** Hermes-Skills (`~/.hermes/skills`) + JARVIS-Workspace-Skills (`/opt/jarvis/workspace/skills`), Anzeige im Webinterface.
- **Selbstverbesserung (kontrolliert):** `POST /api/skills` legt den Skill auf einem Git-Branch `skill/<name>-<ts>` an, validiert (Frontmatter, Inhalt, Python-Syntax) und merged nur bei Erfolg nach `main`; bei Fehler automatischer Rollback (`git branch -D`). Workspace-Repo: `/opt/jarvis/workspace`.
- Abgrenzung: Das ist Agenten-/Skill-Verbesserung, kein Modelltraining.

## 7. Worker-Rechner

- Konfiguration: `JARVIS_WORKERS` in `jarvis.env` (Name, Host, User, MAC).
- Funktionen: Erreichbarkeit (TCP 22), SSH-Status, CPU/RAM über SSH, Befehl per SSH ausführen, Wake-on-LAN.
- Ryzen-PC (192.168.1.59) ist derzeit aus – WoL funktioniert erst, wenn die **MAC-Adresse** eingetragen ist (`JARVIS_WORKERS`, danach `systemctl restart jarvis-core`).
- Laptop (192.168.1.109) ist erreichbar und per neuem JARVIS-SSH-Key zugänglich.
- Der Mini-PC/LXC bleibt der zentrale Controller.

## 8. Geräte

- **NAS:** Backups auf QNAP (`/share/CACHEDEV1_DATA/Backup_JARVIS/snapshots`) und Synology (`/volume1/Jonas/Backup_JARVIS/snapshots`), Rotation 30 Tage. Zugriff per SSH-Key `jarvis@llm`.
- **Pixel 8 Pro:** PWA installiert über Chrome nach Installation der lokalen CA. ADB-Zugriff vom Laptop (`adb devices`).
- **3D-Drucker (Ender-3 V3 SE):** hängt per USB an OctoPrint auf dem Laptop (`192.168.1.109:5000`, OctoPrint 2.0.3). JARVIS verbindet sich per API-Key (`OCTOPRINT_URL`, `OCTOPRINT_API_KEY` in `jarvis.env`): Status, Temperaturen, Job-Fortschritt sowie start/pause/resume/cancel. Moonraker wird weiterhin unterstützt, falls der Drucker später darauf umgestellt wird.
- **Home Assistant (192.168.1.40:8123, 2026.11.0):** JARVIS liest Entitäten und ruft Dienste auf (`/api/ha/state`, `/api/ha/service`, MCP-Tools `jarvis_ha_state`, `jarvis_ha_service`). Zugang über einen Long-Lived-Token (`HA_URL`, `HA_TOKEN` in `jarvis.env`), aus dem HA-Datenträger der VM abgeleitet. Die OctoPrint-Integration in HA ist vorbereitet; OctoPrint verlangt eine App-Key-Freigabe per Klick in seiner Web-UI.

## 9. Webinterface (PWA)

- Quelle: `jarvis/web` (React 18 + TypeScript + Vite 6 + Tailwind 4).
- Build: `npm run build` → `jarvis/web/dist`, serviert vom Core unter `/`.
- Chat mit **dynamischen UI-Blöcken**: Der Agent kann ```ui```-JSON senden (card, stats, progress, table, list, chart, actions), die als wiederverwendbare shadcn-Stil-Komponenten gerendert werden (`web/src/ui/registry.tsx`, Parser `web/src/ui/parse.ts`). Actions-Buttons starten Folgeanfragen.
- **Spracheingabe/-ausgabe** im Chat (🎤 Web Speech API, 🔊 Vorlesen).
- Seiten: Chat (Streaming), Dashboard (Agent/Modell/CPU/RAM/Kontingente/Ereignisse), Memory (Suche/CRUD), Tasks (Queue/Zeitpläne/Historie), Geräte (Worker/NAS/Pixel/Drucker), Skills (Liste/Anlegen mit Testzyklus).
- PWA: `manifest.webmanifest`, Service Worker (`sw.js`), Icons 192/512, installiert auf dem Pixel.
- HTTPS: nginx mit eigener CA (`/etc/jarvis/tls/`), CA auf dem Pixel als Nutzerzertifikat installiert.
- API-Endpunkte (alle unter `/api`, Auth per Cookie/Bearer):
  `health, me, login, logout, status, usage, chat, sessions, sessions/{id}, memory, tasks, tasks/{id}/run|toggle, skills, workers, workers/{name}/wake|exec, devices, printer, printer/{action}, ha/state, ha/service, push/key|subscribe|test|send, events`

## 10. Benachrichtigungen & Hermes-Webinterface
- **Push-Benachrichtigungen:** Web Push mit VAPID (`/opt/jarvis/secrets/vapid_private.pem`, Public Key in `jarvis.env`). Der Agent hat das Tool `send_notification(title, body)`; die PWA abonniert über den 🔔-Button im Chat. Der Service Worker zeigt die Benachrichtigung auch im Hintergrund. Abos liegen in `push_subscriptions` (SQLite); abgelaufene Abos werden automatisch entfernt.
- **Originales Hermes-Webinterface:** `hermes webapp` (Hermes Desktop Workspace im Browser), Gateway auf `0.0.0.0:9120`, per nginx unter `https://192.168.1.93:8443` erreichbar, Login `jonas` + JARVIS-Web-Passwort. Link „Hermes ↗" im Chat-Header der PWA.
- **Chat ist immer Agent-Modus:** kein Umschalter mehr; jede Nachricht läuft durch die Tool-Schleife.

### T3-Code-Integration (Lernen aus Chats + MCP)

- **Chat-Import:** `jarvis/scripts/import_t3_chats.py` liest `~/.t3/userdata/statev2.sqlite` (Projection-Tabellen, read-only) und exportiert alle Threads als Markdown nach `/opt/jarvis/workspace/t3-chats/` (182 Threads, 3116 Nachrichten) sowie kompakte Memory-Einträge (Titel, Projekt, erste Anfrage, letzte Antwort) in die JARVIS-Memory-Datenbank.
- **Wichtig:** Das ist Gedächtnis/Retrieval (RAG), kein Modelltraining – die Gewichte des Modells ändern sich dadurch nicht.
- **Secret-Bereinigung:** Der Import wird nach dem Einspielen von Keys/Passwörtern bereinigt (`sk-***`, `***`).
- **Täglicher Sync:** Task „T3-Chat-Sync" (`bash /opt/jarvis/scripts/sync_t3_chats.sh`, Cron `30 4 * * *`) holt neue Chats vom Laptop, ergänzt Memory-Einträge und aktualisiert den Korpus. Manuell: Tasks-Seite → Ausführen.
- **MCP-Anbindung:** Der JARVIS-MCP-Server (10 Tools) ist in T3 Code registriert (`ssh pve → LXC → jarvis_mcp.py`), sodass T3-Agenten JARVIS-Tools nutzen können. Umgekehrt erreicht Hermes T3-Daten über SSH zum Laptop.
- **Autostart:** CT 102 hat jetzt `onboot: 1` und übersteht Host-Neustarts automatisch.

## 11. Secrets

| Datei | Inhalt | Rechte |
|---|---|---|
| `/opt/jarvis/secrets/jarvis.env` | Master-Key, Web-Passwort, Worker/NAS-Config | 600, jarvis |
| `/opt/jarvis/secrets/providers.env` | Cloud-API-Keys | 600, jarvis |
| `/opt/jarvis/secrets/WEB_PASSWORD.txt` | Web-Login-Passwort | 600, jarvis |
| `/etc/jarvis/tls/` | CA + Serverzertifikat | root |

Regeln: keine Keys im Git, in Logs, im Webinterface oder in Modell-Prompts. Rotation: Wert in der jeweiligen Datei ändern, Dienst neu starten. Das Web-Passwort kann mit
`sed -i "s/^JARVIS_WEB_PASSWORD=.*/JARVIS_WEB_PASSWORD=<neu>/" /opt/jarvis/secrets/jarvis.env && systemctl restart jarvis-core`
geändert werden.

## 12. SSH-Zugriff

- Laptop → Proxmox: `~/.ssh/config` Host `pve` (root, ed25519).
- LXC → Worker/NAS: eigener Key `/home/jarvis/.ssh/id_ed25519` (`jarvis@llm`), autorisiert auf Laptop, QNAP, Synology.
- Proxmox-Host wird nur für `pct`-Verwaltung genutzt; keine Änderungen am Host außer dem Pull der Backup-Datei.

## 13. Docker Compose (optional)

Die LXC-Umgebung nutzt bereits systemd-Dienste; Docker ist nicht installiert. Für eine containerisierte Variante liegt `jarvis/deploy/docker-compose.yml` bereit (LiteLLM + Core). Kein `version:`-Feld. Nativ ist der laufende Betrieb (RAM-schonend, passt zur bestehenden Umgebung).

## 14. Start / Stop / Update

```bash
# im LXC (ssh pve → pct exec 102 -- ...)
systemctl status jarvis-core jarvis-litellm nginx
systemctl restart jarvis-core        # nach app.py-Änderung
systemctl stop jarvis-core jarvis-litellm

# Web neu bauen (Laptop):
cd jarvis/web && npm install && npm run build
# Deployment: dist nach /opt/jarvis/web/dist kopieren, Core neu starten

# Hermes-Update:
su - jarvis -c 'export PATH=$HOME/.local/bin:$PATH; hermes update'

# LiteLLM-Update:
/opt/jarvis/litellm/venv/bin/pip install -U 'litellm[proxy]' && systemctl restart jarvis-litellm

# Proxmox-Neustart: Dienste sind enabled (jarvis-core, jarvis-litellm, nginx starten automatisch)
```

## 15. Backup & Wiederherstellung

- Skript: `/opt/jarvis/scripts/backup.sh`, täglich 03:30 (Scheduler) + manuell.
- Inhalt: konsistenter SQLite-Dump, Core-Code, Web-Build, Workspace (Git), Skripte, Deploy-Dateien.
- Ziele: QNAP + Synology, je `snapshots/jarvis-<timestamp>.tar.gz`, 30 Tage Rotation.
- Secrets werden nur mit `JARVIS_BACKUP_PASSPHRASE` verschlüsselt (AES-256) mitgesichert.
- **Restore getestet:** Archiv von QNAP geladen, entpackt, `PRAGMA integrity_check` = `ok`.
- Wiederherstellung:
  ```bash
  ssh admin@192.168.1.60 'cat /share/CACHEDEV1_DATA/Backup_JARVIS/snapshots/<snap>.tar.gz' | tar xz -C /tmp/restore
  # Dienste stoppen, /opt/jarvis/data aus /tmp/restore/data ersetzen, Dienste starten
  ```

## 16. Fehlerbehebung

| Problem | Prüfung / Lösung |
|---|---|
| Webinterface nicht erreichbar | `systemctl status nginx jarvis-core`; UFW: 443 nur von 192.168.1.0/24; `curl -k https://127.0.0.1/` im LXC |
| Zertifikatswarnung auf dem Pixel | CA `/etc/jarvis/tls/ca.crt` erneut installieren (Einstellungen → Sicherheit → Verschlüsselung & Anmeldedaten → Zertifikat installieren → CA) |
| 401 von LiteLLM | Key in `jarvis.env` und Hermes `model.api_key` vergleichen (Hash, nie ausgeben); `systemctl restart jarvis-litellm` |
| Lokales Modell langsam/belegt | `curl http://127.0.0.1:8081/health`, `journalctl -u llama-local`; Generierung läuft nach Client-Abbruch ggf. weiter |
| Hermes antwortet nicht | `hermes status`; Provider `custom`, base_url `http://127.0.0.1:4000/v1`; `hermes doctor` |
| MCP-Tools fehlen | `hermes mcp list`, `hermes mcp test jarvis` |
| Worker nicht erreichbar | `ping`, `ssh -o BatchMode=yes jonas@<ip> hostname`; WoL-MAC in `JARVIS_WORKERS` |
| Drucker fehlt | `MOONRAKER_URL` in `jarvis.env`, Erreichbarkeit `curl http://<ip>:7125/printer/info` |
| Backup fehlgeschlagen | `journalctl -u jarvis-core`; SSH-Key auf NAS prüfen; Platz auf NAS |
| Nach Host-Neustart ist LXC 102 aus | CT 102 hat kein `onboot`: `pct start 102`. Dauerhaft: `pct set 102 --onboot 1` (Host-Konfiguration, bewusst nicht ohne Freigabe geändert) |
| Keine Push-Benachrichtigung | 🔔-Button in der PWA antippen (Berechtigung), `curl -X POST /api/push/test`; Abos: Tabelle `push_subscriptions` |
| Hermes-Webinterface nicht erreichbar | `hermes gateway service-status`, `https://192.168.1.93:8443`, Gateway auf 9120 |

## 17. Handy-Zugriff

1. Chrome auf dem Pixel: `https://192.168.1.93`.
2. Login mit dem Web-Passwort aus `/opt/jarvis/secrets/WEB_PASSWORD.txt` (beim Einrichten wurde es dem Benutzer mitgeteilt; jederzeit änderbar).
3. Installiert als PWA (App-Symbol „JARVIS"), öffnet im Standalone-Modus.
4. Fernzugriff: nicht öffentlich freigegeben. Im LAN oder über eine vorhandene VPN-/Proxy-Infrastruktur (Cloudflare Tunnel auf LXC 105 vorhanden, aber bewusst nicht aufgeschaltet).

## 18. Umsetzungsstand

| Punkt | Status |
|---|---|
| Lokale Analyse der eigenen KI-Anwendung | ✅ |
| SSH/Proxmox-Analyse, AI-LXC identifiziert | ✅ (CT 102) |
| Sicherung bestehender Konfigurationen | ✅ (`jarvis/deploy/jarvis-backup-20261215.tar.gz`) |
| Hermes installiert & konfiguriert | ✅ (Betrieb mit lokalem Modell praktisch zu langsam, Cloud-Keys fehlen) |
| LiteLLM mit lokaler Anwendung | ✅ (Chat getestet) |
| Cloud-Modelle | ✅ 5 Anbieter aktiv (Gemini, OpenRouter, NVIDIA NIM, Groq, Mistral); alle Aliase getestet |
| Failover/Retry/Cooldown | ✅ (Failover nachgewiesen) |
| Memory + Scheduler + Task-Queue | ✅ |
| Skills + kontrollierter Selbstverbesserungszyklus | ✅ |
| MCP-Toolserver | ✅ (10 Tools) |
| Worker-Verwaltung/WoL | ✅ vorbereitet; Ryzen-PC aus, MAC fehlt; Laptop per SSH erreichbar; **Proxmox-Host-Zugriff eingerichtet** |
| Qwen-4-Hosting | ⏳ blockiert: nur 106 GB Safetensors vorhanden, Ryzen-PC (64 GB) aus, kein GGUF |
| NAS-Backup + Restore | ✅ getestet |
| Pixel/PWA | ✅ installiert (CA bestätigt, App installiert) |
| 3D-Drucker | ⚠️ Implementiert, Moonraker nicht erreichbar (IP unbekannt) |
| Webinterface | ✅ |
| Push-Benachrichtigungen | ✅ Web Push (VAPID), Agent-Tool `send_notification`; Abo per 🔔 in der PWA |
| Hermes-Webinterface | ✅ `https://192.168.1.93:8443` (Gateway als systemd-User-Dienst mit Linger) |
| T3-Chats importiert | ✅ 182 Threads / 3116 Nachrichten als Memory + Workspace-Korpus |
| T3-MCP-Anbindung | ✅ JARVIS-MCP-Server in T3 registriert |
| Home Assistant | ✅ API-Zugang (Token), MCP-Tools; Drucker-Integration wartet auf App-Key-Klick |
| 3D-Drucker in JARVIS | ✅ OctoPrint API (Status/Temperaturen/Steuerung) |
| Dynamische UI-Blöcke | ✅ 7 wiederverwendbare Komponententypen im Chat |
| Sprachsteuerung im Chat | ✅ Mikrofon + Vorlesen (Web Speech API) |
| LXC-Autostart | ✅ `onboot: 1` |
| Dokumentation | ✅ |

## 19. Lokale Projektstruktur

```
jarvis/
├── core/app.py                 # JARVIS-Core (FastAPI)
├── web/                        # React-PWA-Quellcode + Build
├── mcp/jarvis_mcp.py           # MCP-Server (10 Tools)
├── litellm/                    # (generierte) LiteLLM-Konfiguration
├── scripts/backup.sh           # Backup/Restore-Skript
├── deploy/                     # systemd, nginx, env-Vorlagen, Compose, Backup der Altkonfig
└── docs/JARVIS.md              # diese Dokumentation
```
