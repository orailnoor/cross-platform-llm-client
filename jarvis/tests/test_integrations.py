"""Jarvis API, scheduler, MCP, provider and T3 integration regression tests.

No network calls, real credentials or devices. Run from repository root.
"""
from __future__ import annotations

import asyncio
import hashlib
import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

import yaml
from fastapi.testclient import TestClient

JARVIS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(JARVIS / "scripts"))
from import_t3_chats import export
from sync_t3_memories import apply_memories


class ApiTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        home = Path(self.temp.name)
        web = home / "web"
        web.mkdir()
        (web / "index.html").write_text("<html>Jarvis</html>")
        (home / "private.txt").write_text("never expose")
        (web / "link.txt").symlink_to(home / "private.txt")
        env = {
            "JARVIS_DATA": str(home / "data"),
            "JARVIS_DB": str(home / "data" / "test.db"),
            "JARVIS_WORKSPACE": str(home / "workspace"),
            "JARVIS_WEB_DIST": str(web),
            "JARVIS_WEB_PASSWORD": "fake-unit-test-password",
            "JARVIS_AGENT_ACTIONS": "0",
            "HERMES_BIN": "/bin/false",
        }
        ctx = patch.dict(os.environ, env)
        ctx.start()
        self.addCleanup(ctx.stop)
        spec = importlib.util.spec_from_file_location("test_jarvis_core", JARVIS / "core" / "app.py")
        self.core = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = self.core
        spec.loader.exec_module(self.core)
        self.client = TestClient(self.core.app, base_url="https://testserver")
        self.client.__enter__()
        self.addCleanup(self.client.__exit__, None, None, None)

    def login(self):
        res = self.client.post("/api/login", json={"password": "fake-unit-test-password"})
        self.assertEqual(res.status_code, 200)
        self.assertIn("Secure", res.headers["set-cookie"])
        self.assertIn("HttpOnly", res.headers["set-cookie"])

    def test_auth_fail_closed_and_login(self):
        self.assertEqual(self.client.get("/api/tasks").status_code, 401)
        with patch.object(self.core, "AUTH_TOKEN", ""):
            self.assertEqual(self.client.get("/api/tasks").status_code, 503)
            self.assertEqual(self.client.post("/api/login", json={"password": ""}).status_code, 503)
            self.assertFalse(self.client.get("/api/me").json()["authenticated"])
        self.login()
        self.assertTrue(self.client.get("/api/me").json()["authenticated"])
        self.assertEqual(self.client.get("/api/tasks").status_code, 200)
        self.assertEqual(self.client.get("/api/tasks", headers={"Authorization": "Bearer invalid"}).status_code, 401)

    def test_spa_not_a_private_file_server(self):
        self.assertEqual(self.client.get("/").status_code, 200)
        self.assertEqual(self.client.get("/devices").status_code, 200)
        self.assertEqual(self.client.get("/link.txt").status_code, 404)
        self.assertEqual(self.client.get("/%2e%2e/private.txt").status_code, 404)
        self.assertEqual(self.client.get("/api/missing").status_code, 404)

    def test_invalid_cron_and_session_are_rejected(self):
        self.login()
        bad = self.client.post("/api/tasks", json={"name": "bad", "prompt": "test", "schedule": "* *"})
        self.assertEqual(bad.status_code, 400)
        self.assertEqual(self.client.get("/api/tasks").json()["tasks"], [])
        self.assertEqual(self.client.post("/api/chat", json={"message": "hello", "session_id": 9999}).status_code, 404)

    def wait_for_run(self, run_id=None):
        for _ in range(60):
            runs = self.client.get("/api/tasks").json()["runs"]
            matching = [r for r in runs if run_id is None or r["id"] == run_id]
            if matching and matching[0]["status"] not in ("queued", "running"):
                return matching[0]
            time.sleep(0.05)
        self.fail("task did not finish")

    def test_actual_scheduled_coroutine_runs(self):
        self.login()
        async def fake_check():
            return {"test": True}
        with patch.object(self.core, "check_system", fake_check):
            tid = self.client.post("/api/tasks", json={
                "name": "scheduled", "prompt": "test", "kind": "check", "schedule": "0 1 * * *"
            }).json()["id"]
            self.client.portal.call(lambda: self.core.scheduler.modify_job(
                f"task-{tid}", next_run_time=datetime.now(timezone.utc)))
            run = self.wait_for_run()
        self.assertEqual(run["status"], "done")
        self.assertIn('"test": true', run["output"])

    def test_hermes_failure_is_not_reported_as_done(self):
        self.login()
        tid = self.client.post("/api/tasks", json={
            "name": "hermes exit", "prompt": "fake", "kind": "agent"
        }).json()["id"]
        run_id = self.client.post(f"/api/tasks/{tid}/run").json()["run_id"]
        run = self.wait_for_run(run_id)
        self.assertEqual(run["status"], "failed")
        self.assertIn("Exit 1", run["output"])

    def test_model_cannot_create_shell_or_send_notifications_by_default(self):
        tools = {t["function"]["name"] for t in self.core.agent_tool_schema()}
        self.assertNotIn("task_create", tools)
        self.assertNotIn("ha_service", tools)
        with patch.object(self.core, "AGENT_ACTIONS", True):
            outcome = self.core.execute_tool("task_create", {"name": "unsafe", "kind": "shell", "prompt": "false"})
            self.assertIn("Shell", outcome)
        self.assertIn("deaktiviert", self.core.execute_tool("send_notification", {"body": "fake"}))

    def test_natural_language_memory_fts(self):
        self.login()
        self.client.post("/api/memory", json={"title": "C++ API", "content": "native bridge"})
        self.client.post("/api/memory", json={"title": "Vegetables", "content": "carrots"})
        data = self.client.get("/api/memory", params={"q": "C++ API?"}).json()
        self.assertEqual([r["title"] for r in data], ["C++ API"])
        self.assertNotIn("Vegetables", self.core.memory_context("something completely unrelated"))

    def test_moonraker_filename(self):
        self.login()
        with patch.object(self.core, "MOONRAKER_URL", "http://printer.invalid"), \
             patch.object(self.core, "OCTOPRINT_URL", ""):
            self.assertEqual(self.client.post("/api/printer/start").status_code, 400)
            class FakeClient:
                def __init__(self, **kwargs): pass
                def __enter__(self): return self
                def __exit__(self, *_): pass
                def post(self, url, params=None):
                    self.params = params
                    assert url == "http://printer.invalid/printer/print/start"
                    assert params == {"filename": "folder/test.gcode"}
                    return type("Response", (), {"status_code": 200, "text": "ok"})()
            with patch.object(self.core.httpx, "Client", FakeClient):
                response = self.client.post("/api/printer/start", params={"filename": "folder/test.gcode"})
            self.assertTrue(response.json()["ok"])

    def test_chat_stream(self):
        self.login()
        class Stream:
            status_code = 200
            async def __aenter__(self): return self
            async def __aexit__(self, *_): pass
            async def aiter_lines(self):
                yield 'data: {"choices":[{"delta":{"content":"hello"}}]}'
                yield 'data: {"choices":[],"usage":{"prompt_tokens":4,"completion_tokens":1,"total_tokens":5}}'
                yield "data: [DONE]"
        class Client:
            def __init__(self, **kwargs): pass
            async def __aenter__(self): return self
            async def __aexit__(self, *_): pass
            def stream(self, *args, **kwargs): return Stream()
        with patch.object(self.core.httpx, "AsyncClient", Client):
            response = self.client.post("/api/chat", json={"message": "test", "agent": False})
        packets = [json.loads(line[5:]) for line in response.text.splitlines() if line.startswith("data:")]
        self.assertEqual([p["type"] for p in packets], ["start", "delta", "done"])
        sid = packets[0]["session_id"]
        self.assertEqual(self.client.get(f"/api/sessions/{sid}").json()[-1]["content"], "hello")
        self.assertEqual(self.client.get("/api/usage").json()["today"]["tokens"], 5)


class IntegrationTests(unittest.TestCase):
    def test_litellm_provider_aliases_and_fallbacks(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "config.yaml"
            env = {"LITELLM_CONFIG": str(out), "PATH": os.environ["PATH"],
                   "GOOGLE_API_KEY": "fake-google", "MISTRAL_API_KEY": "fake-mistral",
                   "CEREBRAS_API_KEY": "fake-cerebras"}
            subprocess.run([sys.executable, str(JARVIS / "deploy/render_litellm_config.py")],
                           env=env, check=True, capture_output=True)
            data = yaml.safe_load(out.read_text())
            models = {entry["model_name"]: entry["litellm_params"] for entry in data["model_list"]}
            self.assertEqual(models["gemini-flash"]["api_key"], "os.environ/GOOGLE_API_KEY")
            self.assertIn("cerebras", models)
            for chain in data["router_settings"]["fallbacks"]:
                alias, fallbacks = next(iter(chain.items()))
                self.assertEqual(fallbacks[-1], "jarvis-local")
                self.assertNotIn(alias, fallbacks)
                self.assertIn("mistral", fallbacks)
                self.assertEqual(len(fallbacks), len(set(fallbacks)))
            self.assertNotIn("fake-google", out.read_text())
            env.pop("GOOGLE_API_KEY")
            env.pop("MISTRAL_API_KEY")
            env.pop("CEREBRAS_API_KEY")
            subprocess.run([sys.executable, str(JARVIS / "deploy/render_litellm_config.py")],
                           env=env, check=True, capture_output=True)
            data = yaml.safe_load(out.read_text())
            self.assertNotIn("fallbacks", data["router_settings"])
            self.assertTrue(all(m["litellm_params"]["model"] == "openai/bonsai-27b"
                                for m in data["model_list"]))

    def test_t3_redaction_and_idempotent_updates(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            db, memorydb, out = root / "t3.sqlite", root / "memory.sqlite", root / "export"
            with sqlite3.connect(db) as conn:
                conn.executescript("""
                    CREATE TABLE orchestration_v2_projection_threads(
                      thread_id TEXT,title TEXT,project_id TEXT,created_at TEXT,updated_at TEXT,deleted_at TEXT);
                    CREATE TABLE orchestration_v2_projection_messages(
                      thread_id TEXT,role TEXT,payload_json TEXT,created_at TEXT);
                """)
                for tid in ("a", "b"):
                    conn.execute("INSERT INTO orchestration_v2_projection_threads VALUES(?,?,?,?,?,NULL)",
                                 (tid, "same title", "project", "2026-01-01", "2026-01-02"))
                    conn.execute("INSERT INTO orchestration_v2_projection_messages VALUES(?,?,?,?)", (
                        tid, "user", json.dumps({"text": "OPENROUTER_API_KEY=sk-secret123456789"}),
                        "2026-01-02"))
            with sqlite3.connect(memorydb) as conn:
                conn.execute("CREATE TABLE memories(id INTEGER PRIMARY KEY, title TEXT, content TEXT, tags TEXT, created_at TEXT, updated_at TEXT)")
            self.assertEqual(export(db, out), (2, 2, 2))
            manifest = out / "memories.json"
            self.assertNotIn("sk-secret123456789", manifest.read_text())
            self.assertTrue(all("sk-secret123456789" not in p.read_text() for p in out.glob("*.md")))
            self.assertEqual(apply_memories(memorydb, manifest), (2, 0))
            self.assertEqual(apply_memories(memorydb, manifest), (0, 0))
            with sqlite3.connect(db) as conn:
                conn.execute("UPDATE orchestration_v2_projection_threads SET title='renamed' WHERE thread_id='a'")
            export(db, out)
            self.assertEqual(len(list(out.glob("*.md"))), 2)
            self.assertEqual(apply_memories(memorydb, manifest), (0, 1))
            with sqlite3.connect(memorydb) as conn:
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM memories").fetchone()[0], 2)

    def test_real_mcp_stdio_handshake(self):
        from mcp import ClientSession, StdioServerParameters
        from mcp.client.stdio import stdio_client
        async def probe():
            params = StdioServerParameters(command=sys.executable,
                args=[str(JARVIS / "mcp/jarvis_mcp.py")],
                env={"JARVIS_WEB_PASSWORD": "fake-unit-test-password"})
            async with stdio_client(params) as (read, write):
                async with ClientSession(read, write) as session:
                    await session.initialize()
                    tools = await session.list_tools()
                    names = {tool.name for tool in tools.tools}
                    self.assertIn("jarvis_status", names)
                    self.assertIn("jarvis_memory_search", names)
                    self.assertGreaterEqual(len(names), 13)
        asyncio.run(probe())


if __name__ == "__main__":
    unittest.main()
