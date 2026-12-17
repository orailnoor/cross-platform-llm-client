#!/usr/bin/env python3
"""Simple browser chat UI for the Flint server running on localhost:8081.

Serves an HTML page on :8088 and proxies /v1/* to the Flint server, so the
browser never hits CORS. Start:  python3 /root/flint/chat_ui.py
"""

import http.client
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = ("127.0.0.1", 8090)
PORT = 8088

INDEX = """<!doctype html>
<html lang="de">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Flint Chat</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; font: 15px/1.45 system-ui, sans-serif; background: #111318;
         color: #e6e8ee; display: flex; flex-direction: column; height: 100dvh; }
  header { padding: 10px 16px; background: #171a21; border-bottom: 1px solid #262a34;
           display: flex; align-items: baseline; gap: 10px; }
  header b { font-size: 16px; }
  #status { color: #8b93a7; font-size: 12px; }
  #chat { flex: 1; overflow-y: auto; padding: 16px; display: flex;
          flex-direction: column; gap: 10px; }
  .msg { max-width: 780px; padding: 10px 14px; border-radius: 12px; white-space: pre-wrap;
         word-break: break-word; }
  .user { align-self: flex-end; background: #2b5bd7; }
  .assistant { align-self: flex-start; background: #1c2029; border: 1px solid #262a34; }
  .error { align-self: flex-start; background: #3a1d22; border: 1px solid #7a2c38; color: #ffb3bf; }
  .meta { align-self: flex-start; color: #6d7488; font-size: 11px; margin: -6px 4px 0; }
  form { display: flex; gap: 8px; padding: 12px; background: #171a21;
         border-top: 1px solid #262a34; }
  textarea { flex: 1; resize: none; padding: 10px 12px; border-radius: 10px;
             border: 1px solid #2c3140; background: #111318; color: inherit;
             font: inherit; min-height: 44px; max-height: 160px; }
  button { padding: 0 18px; border: 0; border-radius: 10px; background: #2b5bd7;
           color: #fff; font: inherit; font-weight: 600; cursor: pointer; }
  button:disabled { opacity: .45; cursor: default; }
  .busy:after { content: " …"; animation: blink 1s infinite; }
  @keyframes blink { 50% { opacity: 0; } }
</style>
</head>
<body>
<header><b>Flint Chat</b><span id="status">verbinde …</span></header>
<main id="chat"></main>
<form id="form">
  <textarea id="input" placeholder="Nachricht an Flint … (Enter = senden, Shift+Enter = Zeilenumbruch)" autofocus></textarea>
  <button id="send">Senden</button>
</form>
<script>
const chat = document.getElementById('chat');
const input = document.getElementById('input');
const form = document.getElementById('form');
const sendBtn = document.getElementById('send');
const statusEl = document.getElementById('status');
let modelId = 'flint';
let history = [];

function add(cls, text) {
  const el = document.createElement('div');
  el.className = 'msg ' + cls;
  el.textContent = text;
  chat.appendChild(el);
  chat.scrollTop = chat.scrollHeight;
  return el;
}
function addMeta(text) {
  const el = document.createElement('div');
  el.className = 'meta';
  el.textContent = text;
  chat.appendChild(el);
  chat.scrollTop = chat.scrollHeight;
}

async function refreshStatus() {
  try {
    const r = await fetch('/v1/models');
    const j = await r.json();
    const m = (j.data && j.data[0]) || {};
    if (m.id) modelId = m.id;
    statusEl.textContent = 'Modell: ' + modelId + (m.context_window ? ' · Kontext ' + m.context_window : '');
  } catch (e) {
    statusEl.textContent = 'Server nicht erreichbar';
  }
}
refreshStatus();

async function send() {
  const text = input.value.trim();
  if (!text || sendBtn.disabled) return;
  input.value = '';
  add('user', text);
  history.push({ role: 'user', content: text });
  sendBtn.disabled = true;
  const bubble = add('assistant busy', '');
  bubble.textContent = '';

  let answer = '';
  let usage = null;
  try {
    const res = await fetch('/v1/chat/completions', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ model: modelId, messages: history, stream: true, max_tokens: 1024 }),
    });
    if (!res.ok || !res.body) {
      const t = await res.text();
      throw new Error('HTTP ' + res.status + ': ' + t);
    }
    const reader = res.body.getReader();
    const dec = new TextDecoder();
    let buf = '';
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += dec.decode(value, { stream: true });
      let idx;
      while ((idx = buf.indexOf('\\n\\n')) >= 0) {
        const frame = buf.slice(0, idx);
        buf = buf.slice(idx + 2);
        for (const line of frame.split('\\n')) {
          if (!line.startsWith('data: ')) continue;
          const payload = line.slice(6);
          if (payload === '[DONE]') continue;
          try {
            const j = JSON.parse(payload);
            const delta = j.choices && j.choices[0] && j.choices[0].delta;
            if (delta && delta.content) {
              answer += delta.content;
              bubble.classList.remove('busy');
              bubble.textContent = answer;
              chat.scrollTop = chat.scrollHeight;
            }
            if (j.usage) usage = j.usage;
          } catch (e) {}
        }
      }
    }
  } catch (e) {
    bubble.className = 'msg error';
    bubble.textContent = String(e);
  } finally {
    bubble.classList.remove('busy');
    if (!answer && bubble.className.includes('assistant')) bubble.textContent = '(leer)';
    if (answer) history.push({ role: 'assistant', content: answer });
    if (usage) addMeta('Tokens: ' + usage.prompt_tokens + ' prompt + ' + usage.completion_tokens + ' completion');
    sendBtn.disabled = false;
    input.focus();
  }
}

form.addEventListener('submit', (e) => { e.preventDefault(); send(); });
input.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); send(); }
});
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            body = INDEX.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/v1/"):
            self._proxy("GET")
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path.startswith("/v1/"):
            self._proxy("POST")
        else:
            self.send_error(404)

    def _proxy(self, method):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        headers = {
            k: v
            for k, v in self.headers.items()
            if k.lower() not in ("host", "connection", "accept-encoding")
        }
        conn = http.client.HTTPConnection(*UPSTREAM, timeout=1800)
        try:
            conn.request(method, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() in ("transfer-encoding", "connection", "content-length"):
                    continue
                self.send_header(k, v)
            self.send_header("Connection", "close")
            self.end_headers()
            while True:
                chunk = resp.read(4096)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            conn.close()
            self.close_connection = True

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    print(f"Flint chat UI on http://0.0.0.0:{PORT} (proxy -> {UPSTREAM[0]}:{UPSTREAM[1]})")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
