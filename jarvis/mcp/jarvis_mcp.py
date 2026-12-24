#!/usr/bin/env python3
"""JARVIS MCP-Server (stdio) – stellt die JARVIS-Core-API als MCP-Tools bereit.

Registrierung in Hermes:
  hermes mcp add jarvis -- /opt/jarvis/core/venv/bin/python /opt/jarvis/mcp/jarvis_mcp.py

Berechtigungen: läuft als Benutzer jarvis, liest das Web-Passwort aus
/opt/jarvis/secrets/jarvis.env und spricht ausschließlich mit 127.0.0.1:7000.
"""
from __future__ import annotations

import hashlib
import json
import os
import shlex
from pathlib import Path
from urllib.parse import quote

import httpx
from mcp.server.fastmcp import FastMCP

BASE = os.environ.get("JARVIS_API", "http://127.0.0.1:7000")
ENV_FILE = Path(os.environ.get("JARVIS_ENV_FILE", "/opt/jarvis/secrets/jarvis.env"))

mcp = FastMCP("jarvis")


def _token() -> str:
    pw = os.environ.get("JARVIS_WEB_PASSWORD", "")
    if not pw and ENV_FILE.is_file():
        for line in ENV_FILE.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() == "JARVIS_WEB_PASSWORD":
                value = value.strip()
                # Handle the quoted form used by systemd EnvironmentFile.
                if value.startswith(("'", '"')):
                    words = shlex.split(value)
                    value = " ".join(words)
                pw = value
                break
    if not pw.strip() or pw == "CHANGE-ME":
        raise RuntimeError("JARVIS_WEB_PASSWORD muss konfiguriert werden")
    return hashlib.sha256(f"jarvis::{pw}".encode()).hexdigest()


def _call(method: str, path: str, body: dict | None = None):
    headers = {"Authorization": f"Bearer {_token()}"}
    with httpx.Client(base_url=BASE, headers=headers, timeout=60) as c:
        r = c.request(method, path, json=body)
        r.raise_for_status()
        return r.json()


@mcp.tool()
def jarvis_status() -> str:
    """Agentenstatus, CPU/RAM/Speicher, lokale Modell-Gesundheit, letzte Ereignisse."""
    return json.dumps(_call("GET", "/api/status"), ensure_ascii=False)[:8000]


@mcp.tool()
def jarvis_memory_search(query: str = "", limit: int = 20) -> str:
    """Durchsucht das Langzeitgedächtnis (Volltext, FTS5). Leere Query = letzte Einträge."""
    return json.dumps(_call("GET", f"/api/memory?q={quote(query, safe='')}&limit={limit}"),
                      ensure_ascii=False)[:8000]


@mcp.tool()
def jarvis_memory_add(title: str, content: str, tags: str = "") -> str:
    """Speichert einen neuen Memory-Eintrag dauerhaft."""
    return json.dumps(_call("POST", "/api/memory", {"title": title, "content": content, "tags": tags}))


@mcp.tool()
def jarvis_tasks() -> str:
    """Listet Aufgaben, Zeitpläne und die letzten Läufe."""
    data = _call("GET", "/api/tasks")
    return json.dumps({"tasks": data["tasks"], "runs": data["runs"][:15]}, ensure_ascii=False)[:10000]


@mcp.tool()
def jarvis_task_run(task_id: int) -> str:
    """Startet eine Aufgabe sofort (Agent, Shell oder Systemcheck)."""
    return json.dumps(_call("POST", f"/api/tasks/{task_id}/run"))


@mcp.tool()
def jarvis_devices() -> str:
    """Status von NAS, Smartphone und 3D-Drucker."""
    return json.dumps(_call("GET", "/api/devices"), ensure_ascii=False)


@mcp.tool()
def jarvis_workers() -> str:
    """Status der Worker-Rechner (Ryzen-PC, Laptop)."""
    return json.dumps(_call("GET", "/api/workers"), ensure_ascii=False)


@mcp.tool()
def jarvis_worker_wake(name: str) -> str:
    """Sendet Wake-on-LAN an einen Worker (nur wenn MAC in JARVIS_WORKERS konfiguriert)."""
    return json.dumps(_call("POST", f"/api/workers/{quote(name, safe='')}/wake"))


@mcp.tool()
def jarvis_worker_exec(name: str, command: str) -> str:
    """Führt einen Befehl per SSH auf einem Worker aus (Berechtigung: bestehender SSH-Key)."""
    return json.dumps(_call("POST", f"/api/workers/{quote(name, safe='')}/exec", {"command": command}), ensure_ascii=False)[:8000]


@mcp.tool()
def jarvis_printer_status() -> str:
    """Status des 3D-Druckers (OctoPrint auf dem Laptop oder Moonraker)."""
    return json.dumps(_call("GET", "/api/printer"), ensure_ascii=False)[:8000]


@mcp.tool()
def jarvis_ha_state(entity_id: str = "") -> str:
    """Home-Assistant-Entitäten lesen (leer = alle, sonst z. B. sensor.temperature)."""
    q = f"?entity_id={quote(entity_id, safe='')}" if entity_id else ""
    return json.dumps(_call("GET", f"/api/ha/state{q}"), ensure_ascii=False)[:10000]


@mcp.tool()
def jarvis_ha_service(domain: str, service: str, data: str = "{}") -> str:
    """Home-Assistant-Dienst aufrufen, z. B. domain=light service=turn_on data={"entity_id":"light.kitchen"}."""
    return json.dumps(_call("POST", "/api/ha/service",
                            {"domain": domain, "service": service, "data": json.loads(data or "{}")}),
                      ensure_ascii=False)[:8000]


@mcp.tool()
def jarvis_send_notification(title: str, body: str) -> str:
    """Push-Benachrichtigung an das Smartphone des Nutzers senden."""
    return json.dumps(_call("POST", "/api/push/send", {"title": title, "body": body}), ensure_ascii=False)


if __name__ == "__main__":
    mcp.run()
