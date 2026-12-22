#!/usr/bin/env bash
# T3-Chat-Sync: holt neue/geänderte T3-Code-Chats vom Laptop (omarchy) in den
# JARVIS-LXC – Memory-Einträge ergänzen und Markdown-Korpus aktualisieren.
# Läuft als Benutzer jarvis; wird täglich vom JARVIS-Scheduler gestartet.
set -euo pipefail

LAPTOP="${JARVIS_LAPTOP:-jonas@192.168.1.109}"
IMPORT_SCRIPT="${JARVIS_T3_IMPORT:-/home/jonas/free_localai/jarvis/scripts/import_t3_chats.py}"
CORPUS=/opt/jarvis/workspace/t3-chats
TMP="$(mktemp -d /tmp/t3-sync.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

echo "[t3-sync] $(date -Is) – exportiere auf $LAPTOP"
ssh -o BatchMode=yes -o ConnectTimeout=8 "$LAPTOP" \
  "rm -rf /tmp/t3-sync && python3 '$IMPORT_SCRIPT' /tmp/t3-sync >/dev/null && tar czf - -C /tmp t3-sync" \
  > "$TMP/export.tgz"

tar xzf "$TMP/export.tgz" -C "$TMP"
mkdir -p "$CORPUS"
cp -f "$TMP"/t3-sync/*.md "$CORPUS"

/opt/jarvis/core/venv/bin/python - "$TMP/t3-sync/memories.json" <<'PY'
import json, os, sqlite3, sys
from datetime import datetime, timezone

mem = json.load(open(sys.argv[1]))
conn = sqlite3.connect("/opt/jarvis/data/jarvis.db")
now = datetime.now(timezone.utc).isoformat(timespec="seconds")
added = 0
for m in mem:
    if conn.execute("SELECT 1 FROM memories WHERE title=?", (m["title"],)).fetchone():
        continue
    conn.execute(
        "INSERT INTO memories(title,content,tags,created_at,updated_at) VALUES(?,?,?,?,?)",
        (m["title"], m["content"], m["tags"], now, now))
    added += 1
conn.commit()
print(f"[t3-sync] {added} neue Memory-Einträge ({conn.execute('SELECT COUNT(*) FROM memories').fetchone()[0]} gesamt)")
PY

# Secrets im importierten Text bereinigen
/opt/jarvis/core/venv/bin/python - <<'PY'
import os, pathlib, re

patterns = [
    (re.compile(r"sk-[A-Za-z0-9_-]{8,}"), "sk-***"),
    (re.compile(r"ghp_[A-Za-z0-9]{20,}"), "ghp_***"),
    (re.compile(r"AKIA[0-9A-Z]{16}"), "AKIA***"),
]
pw = os.environ.get("JARVIS_WEB_PASSWORD", "")
if pw:
    patterns.append((re.compile(re.escape(pw)), "***"))
changed = 0
for p in pathlib.Path("/opt/jarvis/workspace/t3-chats").glob("*.md"):
    s = original = p.read_text(errors="replace")
    for rx, rep in patterns:
        s = rx.sub(rep, s)
    if s != original:
        p.write_text(s)
        changed += 1
print(f"[t3-sync] {changed} Dateien bereinigt")
PY

chown -R jarvis:jarvis "$CORPUS"
echo "[t3-sync] fertig: $(ls "$CORPUS" | wc -l) Thread-Dateien"
