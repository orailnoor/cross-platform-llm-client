export class Unauthorized extends Error {}

async function request(path: string, opts: RequestInit = {}) {
  const r = await fetch(path, {
    credentials: "include",
    headers: { "Content-Type": "application/json", ...(opts.headers || {}) },
    ...opts,
  });
  if (r.status === 401) throw new Unauthorized("nicht angemeldet");
  if (!r.ok) throw new Error(`${r.status}: ${(await r.text()).slice(0, 300)}`);
  return r.json();
}

export const api = {
  get: (p: string) => request(p),
  post: (p: string, body?: unknown) =>
    request(p, { method: "POST", body: body === undefined ? undefined : JSON.stringify(body) }),
  put: (p: string, body: unknown) => request(p, { method: "PUT", body: JSON.stringify(body) }),
  del: (p: string) => request(p, { method: "DELETE" }),
  login: (password: string) => request("/api/login", { method: "POST", body: JSON.stringify({ password }) }),
  me: () => request("/api/me"),
};

export type StreamEvent = { type: "start" | "delta" | "reasoning" | "tool" | "error" | "done"; text?: string; error?: string; session_id?: number; model?: string; name?: string; args?: Record<string, unknown> };

export async function streamChat(
  message: string,
  sessionId: number | null,
  onEvent: (e: StreamEvent) => void,
  agent = true,
): Promise<void> {
  const r = await fetch("/api/chat", {
    method: "POST",
    credentials: "include",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ message, session_id: sessionId, agent }),
  });
  if (!r.ok || !r.body) throw new Error(await r.text());
  const reader = r.body.getReader();
  const dec = new TextDecoder();
  let buf = "";
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    const parts = buf.split("\n\n");
    buf = parts.pop() || "";
    for (const part of parts) {
      const line = part.trim();
      if (!line.startsWith("data:")) continue;
      try {
        onEvent(JSON.parse(line.slice(5).trim()));
      } catch {
        /* unvollständiges Event */
      }
    }
  }
}
