#!/usr/bin/env python3
"""Exportiert alle T3-Code-Chats als Markdown-Korpus + Memory-Einträge.

Liest die T3-Datenbank read-only, schreibt pro Thread eine Markdown-Datei und
erzeugt memories.json für den Import in das JARVIS-Langzeitgedächtnis.
"""
from __future__ import annotations

import json
import re
import sqlite3
import sys
from pathlib import Path

DB = Path.home() / ".t3/userdata/statev2.sqlite"
OUT = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/t3-export")
OUT.mkdir(parents=True, exist_ok=True)

conn = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
conn.row_factory = sqlite3.Row

threads = conn.execute(
    "SELECT thread_id,title,project_id,created_at,updated_at FROM orchestration_v2_projection_threads "
    "WHERE deleted_at IS NULL ORDER BY updated_at"
).fetchall()

memories, files, msg_count = [], 0, 0
for t in threads:
    msgs = conn.execute(
        "SELECT role,payload_json,created_at FROM orchestration_v2_projection_messages "
        "WHERE thread_id=? ORDER BY created_at", (t["thread_id"],)
    ).fetchall()
    lines, first_user, last_assistant = [], "", ""
    for m in msgs:
        try:
            p = json.loads(m["payload_json"])
        except (json.JSONDecodeError, TypeError):
            continue
        text = (p.get("text") or "").strip()
        if not text:
            continue
        msg_count += 1
        role = m["role"]
        if role == "user" and not first_user:
            first_user = text
        if role == "assistant":
            last_assistant = text
        lines.append(f"### {role} · {m['created_at'][:16]}\n\n{text}\n")
    if not lines:
        continue
    slug = re.sub(r"[^a-z0-9]+", "-", (t["title"] or "thread").lower())[:60].strip("-") or "thread"
    fname = f"{t['updated_at'][:10]}-{slug}-{t['thread_id'][:8]}.md"
    (OUT / fname).write_text(
        f"# {t['title']}\n\nProjekt: `{t['project_id']}` · Thread: `{t['thread_id']}` · Stand: {t['updated_at']}\n\n"
        + "\n".join(lines), encoding="utf-8")
    files += 1
    memories.append({
        "title": f"T3-Chat: {t['title'][:120]}",
        "content": (f"Projekt {t['project_id']}, Thread {t['thread_id']}, zuletzt {t['updated_at'][:16]}.\n"
                    f"Erste Anfrage: {first_user[:500]}\nLetzte Antwort: {last_assistant[:700]}"),
        "tags": f"t3-chat,import,{t['project_id'][:8]}",
    })

json.dump(memories, open(OUT / "memories.json", "w", encoding="utf-8"), ensure_ascii=False, indent=1)
print(f"{len(threads)} Threads, {msg_count} Nachrichten, {files} Markdown-Dateien, {len(memories)} Memories -> {OUT}")
