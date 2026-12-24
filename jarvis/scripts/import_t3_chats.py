#!/usr/bin/env python3
"""Read-only export of T3 conversations to a private, redacted corpus."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
from pathlib import Path

DEFAULT_DB = Path.home() / ".t3/userdata/statev2.sqlite"
SECRET_PATTERNS = [
    re.compile(r"sk-[A-Za-z0-9_-]{8,}"),
    re.compile(r"gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}"),
    re.compile(r"AIza[A-Za-z0-9_-]{30,}"),
    re.compile(r"hf_[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}|nvapi-[A-Za-z0-9_-]{12,}"),
    re.compile(r"(?i)(?:bearer\s+)[A-Za-z0-9._~+/-]{8,}={0,2}"),
    re.compile(r"-----BEGIN [^-]+PRIVATE KEY-----.*?-----END [^-]+PRIVATE KEY-----", re.S),
]
ASSIGNMENT = re.compile(
    r'''(?i)(\b[\w.-]*(?:api[_-]?key|password|passwd|secret|access[_-]?token|auth[_-]?token)\b["']?\s*[:=]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;}\]]+)'''
)


def redact(value: str) -> str:
    """Best-effort redaction, not a guarantee against arbitrary secret formats."""
    text = value or ""
    text = ASSIGNMENT.sub(r"\1[REDACTED]", text)
    for pattern in SECRET_PATTERNS:
        text = pattern.sub("[REDACTED]", text)
    secrets = {
        val for key, val in os.environ.items()
        if len(val) >= 8 and re.search(r"(?:PASSWORD|PASSWD|API_KEY|SECRET|TOKEN)", key, re.I)
    }
    for secret in sorted(secrets, key=len, reverse=True):
        text = text.replace(secret, "[REDACTED]")
    return text


def export(database: Path, output: Path, projects: list[str] | None = None) -> tuple[int, int, int]:
    output.mkdir(parents=True, mode=0o700, exist_ok=True)
    output.chmod(0o700)
    memories, files, msg_count = [], 0, 0
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True) as conn:
        conn.row_factory = sqlite3.Row
        query = ("SELECT thread_id,title,project_id,created_at,updated_at "
                 "FROM orchestration_v2_projection_threads WHERE deleted_at IS NULL")
        if projects:
            query += " AND project_id IN (" + ",".join("?" for _ in projects) + ")"
        threads = conn.execute(query + " ORDER BY updated_at", projects or []).fetchall()
        for thread in threads:
            messages = conn.execute(
                "SELECT role,payload_json,created_at FROM orchestration_v2_projection_messages "
                "WHERE thread_id=? ORDER BY created_at", (thread["thread_id"],)
            ).fetchall()
            lines, first_user, last_assistant = [], "", ""
            for message in messages:
                try:
                    payload = json.loads(message["payload_json"])
                except (json.JSONDecodeError, TypeError):
                    continue
                raw = payload.get("text") if isinstance(payload, dict) else None
                if not isinstance(raw, str) or not raw.strip():
                    continue
                text = redact(raw.strip())
                msg_count += 1
                role = redact(str(message["role"] or ""))
                if role == "user" and not first_user:
                    first_user = text
                if role == "assistant":
                    last_assistant = text
                lines.append(f"### {role} · {str(message['created_at'] or '')[:16]}\n\n{text}\n")
            if not lines:
                continue
            thread_id = str(thread["thread_id"])
            project_id = str(thread["project_id"] or "")
            title = redact(str(thread["title"] or "Thread"))
            updated_at = str(thread["updated_at"] or "")
            # Stable regardless of title/date changes; hash avoids path traversal.
            source_id = hashlib.sha256(thread_id.encode()).hexdigest()
            target = output / f"thread-{source_id}.md"
            target.write_text(
                f"# {title}\n\nProjekt: {redact(project_id)} · Thread: {redact(thread_id)} · Stand: {updated_at}\n\n"
                + "\n".join(lines), encoding="utf-8"
            )
            target.chmod(0o600)
            files += 1
            memories.append({
                "source_id": source_id,
                "thread_id": redact(thread_id),
                "title": f"T3-Chat: {title[:120]}",
                "content": (f"Projekt {redact(project_id)}, Thread {redact(thread_id)}, zuletzt {updated_at[:16]}.\n"
                            f"Erste Anfrage: {first_user[:500]}\nLetzte Antwort: {last_assistant[:700]}"),
                "tags": f"t3-chat,import,{redact(project_id)[:8]}",
            })
    manifest = output / "memories.json"
    manifest.write_text(json.dumps(memories, ensure_ascii=False, indent=1), encoding="utf-8")
    manifest.chmod(0o600)
    return len(threads), msg_count, files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", nargs="?", type=Path, default=Path("/tmp/t3-export"))
    parser.add_argument("--db", type=Path, default=DEFAULT_DB)
    parser.add_argument("--project", action="append", help="Optional: only export specified project ID (repeatable)")
    args = parser.parse_args()
    threads, messages, files = export(args.db, args.output, args.project)
    print(f"{threads} Threads, {messages} Nachrichten, {files} Markdown-Dateien -> {args.output}")


if __name__ == "__main__":
    main()
