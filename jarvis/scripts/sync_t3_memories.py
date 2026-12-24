#!/usr/bin/env python3
"""Idempotently update JARVIS memory from a redacted T3 export."""
from __future__ import annotations

import json
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path

from import_t3_chats import redact


def apply_memories(database: Path, manifest: Path) -> tuple[int, int]:
    entries = json.loads(manifest.read_text(encoding="utf-8"))
    added = updated = 0
    timestamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
    conn = sqlite3.connect(database, timeout=30)
    try:
        conn.execute("PRAGMA foreign_keys=ON")
        with conn:
            conn.execute("""CREATE TABLE IF NOT EXISTS t3_memory_sources(
                source_id TEXT PRIMARY KEY, memory_id INTEGER NOT NULL UNIQUE,
                FOREIGN KEY(memory_id) REFERENCES memories(id) ON DELETE CASCADE
            )""")
            for item in entries:
                source_id = str(item.get("source_id") or "")
                if not source_id:
                    raise ValueError("T3 manifest needs source_id; update the laptop's exporter first")
                if len(source_id) != 64 or any(c not in "0123456789abcdef" for c in source_id):
                    raise ValueError("Invalid T3 source_id")
                title = redact(str(item["title"]))[:200]
                content = redact(str(item["content"]))
                tags = redact(str(item["tags"]))
                existing = conn.execute(
                    "SELECT memory_id FROM t3_memory_sources WHERE source_id=?", (source_id,)
                ).fetchone()
                if not existing:
                    thread_id = redact(str(item.get("thread_id") or ""))
                    # Migrate legacy imports by thread identifier rather than title.
                    if thread_id:
                        existing = conn.execute(
                            "SELECT id FROM memories WHERE instr(tags,'t3-chat,import')>0 "
                            "AND instr(content, ?) > 0 AND id NOT IN "
                            "(SELECT memory_id FROM t3_memory_sources) ORDER BY id LIMIT 1",
                            (f"Thread {thread_id},",),
                        ).fetchone()
                    if existing:
                        conn.execute("INSERT INTO t3_memory_sources VALUES(?,?)", (source_id, existing[0]))
                if existing:
                    result = conn.execute(
                        "UPDATE memories SET title=?,content=?,tags=?,updated_at=? WHERE id=? "
                        "AND (title<>? OR content<>? OR tags<>?)",
                        (title, content, tags, timestamp, existing[0], title, content, tags),
                    )
                    updated += result.rowcount
                else:
                    cur = conn.execute(
                        "INSERT INTO memories(title,content,tags,created_at,updated_at) VALUES(?,?,?,?,?)",
                        (title, content, tags, timestamp, timestamp),
                    )
                    conn.execute("INSERT INTO t3_memory_sources VALUES(?,?)", (source_id, cur.lastrowid))
                    added += 1
    finally:
        conn.close()
    return added, updated


if __name__ == "__main__":
    added, updated = apply_memories(Path(sys.argv[1]), Path(sys.argv[2]))
    print(f"[t3-sync] {added} neue / {updated} aktualisierte Memory-Einträge")
